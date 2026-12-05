# btrfs-win

面向 Windows 的多语言 Btrfs 文件系统实现与跨平台验证仓库，提供 **Go 1.27.4**、**C# (.NET 11.0.100 NativeAOT)**、**Zig 0.17.1 (ReleaseFast)** 三套功能对齐的 WinFsp 2.2 用户态读写引擎（附带 Windows 原生 `mkfs` 与免提权 VHDX 1.0 支持）、共享 React + Caddy 独立部署 Web 控制面板，以及一套原生 Windows 内核态只读 FSD 原型（`kernel/btrfskm.sys`）。所有三套用户态引擎的格式化与读写产物均通过 WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum`（0 错误）与真实 Linux 内核挂载双向核验。

## 目录结构

| 目录 | 说明 |
| --- | --- |
| `go/` | Go 1.27.4 零 CGO Btrfs 引擎、原生 `mkfs`/完整 `[MS-VHDX]`、WinFsp 2.2 前端与 REST API v1 控制面（`go/bin/btrfs-win-go.exe`，9.16 MiB） |
| `csharp/` | C# .NET 11.0.100 NativeAOT（`avx` 基线）Btrfs 引擎、原生 `mkfs`/完整 `[MS-VHDX]`、WinFsp 2.2 前端与 REST API v1 控制面（`csharp/bin/btrfs-win-csharp.exe`，7.28 MiB） |
| `zig/` | Zig 0.17.1 `ReleaseFast` Btrfs 引擎、原生 `mkfs`/完整 `[MS-VHDX]` 与 WinFsp 2.2 前端（`zig/bin/btrfs-win-zig.exe`，2.81 MiB） |
| `web/` | React 19 + TypeScript + Vite 共享 Web 管理界面与独立部署 `Caddyfile`（可自由切换 Go / C# 控制面并调度三套引擎） |
| `kernel/` | Windows x64 原生内核态只读 Btrfs FSD 驱动原型（`btrfskm.sys`，用于衡量内核态性能上限并实机验证原生 Btrfs DevDrive 协议） |
| `tests/` | 语言无关的共享测试与基准套件（现代 Btrfs 特性、多盘 RAID/`RAID_STRIPE_TREE`、Linux 6.x 生态互通、WinFsp E2E 与跨文件系统 VHDX 基准） |
| `docs/` | 详细基准与功能对比报告（见 [`docs/benchmark-report.md`](docs/benchmark-report.md)） |

## 性能与功能简报

以下数据均在同台 Hyper-V Windows Server 2025（Build 26100，2 vCPU / 4 GiB RAM，Intel Core i9-10900X，Defender 实时防护默认开启，WinFsp 2.2.26323）上使用全新动态 VHDX 实测采集，完整 10 目标原始数据、缓存测量边界说明、SIMD/后端剖析与内核态 FSD 参照详见 [**完整基准报告 `docs/benchmark-report.md`**](docs/benchmark-report.md)。

### 核心性能对比（同机动态 VHDX）

| 文件系统 / 引擎 | 32 MiB 顺序写 (MB/s) | 32 MiB 冷读 / 热读 (MB/s) | 4K 随机写 (IOPS) | 500×1K 创建 / 读回 (ops/s) | 32 MiB 克隆耗时 / 额外占用 | 32 MiB 可压缩写速 / 压缩比 |
| --- | ---: | ---: | ---: | ---: | --- | --- |
| NTFS（默认） | **659.37** | 467.37 / **4,623.88** | 19,380.6 | 4,914 / 1,349 | 45.42 ms / +32.00 MiB (`File.Copy`) | 863.77 MB/s / 1.00× |
| NTFS（`compact /c`） | — | — | — | — | — | 92.69 MB/s / 5.33× |
| ReFS（默认） | 619.21 | 446.93 / 4,499.82 | 19,008.3 | 8,096 / 1,313 | **2.96 ms** / 零拷贝* | 534.58 MB/s / 1.00× |
| ReFS Integrity（全数据校验） | 460.53 | 370.01 / 4,593.61 | 12,969.8 | 8,996 / 1,318 | 4.96 ms / 零拷贝* | 505.04 MB/s / 1.00× |
| ReFS DevDrive（50 GiB） | 548.90 | 528.85 / 2,213.11 | 22,125.4 | **11,815 / 13,651** | 7.11 ms / 零拷贝* | 557.82 MB/s / 1.00× |
| Btrfs — Go（默认 / `zstd`） | 231.85 / 187.72 | 463.21 / 3,918.11 | **30,534.6** | 762 / 5,117 | 11.29–13.13 ms / **0 B** | 220.09 MB/s / **15.28×** |
| Btrfs — C#（默认 / `zstd`） | 244.64 / 210.43 | 535.88 / 4,373.08 | 19,222.6 | 737 / 5,473 | 12.53–13.41 ms / **0 B** | 245.78 MB/s / **15.28×** |
| Btrfs — Zig（默认 / `zstd`） | 221.53 / 189.19 | **559.74** / 4,280.13 | 22,219.1 | 624 / 5,940 | 41.84–43.73 ms / **0 B** | **252.10 MB/s** / **15.28×** |

*\* ReFS 使用 `FSCTL_DUPLICATE_EXTENTS_TO_FILE` 零拷贝块克隆（空间计账延迟见报告 1.3 节）；Btrfs 使用 `IOCTL_BTRFS_CLONE_RANGE` 且经超级块 `BytesUsed` 确认物理数据增量为 0 B。作为架构天花板参照，原生内核态只读原型 `kernel/btrfskm.sys` 在 4C/8G 同类 VM 上可达同机 NTFS 的 104% 顺序热读（4,832 MB/s）、105% 4T 并发读（12,441 MB/s）与 96.7% 4K FastIo 读（285.6k IOPS），并已实机证实 Windows `FltMgr` 与 `fsutil devdrv` 原生接纳内核态 `FileSystemName="Btrfs"` 为 `Trusted DevDrive`（自动剥离 `FileInfo`，冷挂载 500 小文件 Stat 提速 +58.9%–73.5%、读回提速 +18.3%–41.4%，默认严格关闭）。*

### 核心特性对比

| 特性 | `btrfs-win` (Go/C#/Zig) | NTFS | ReFS | ReFS DevDrive |
| --- | :---: | :---: | :---: | :---: |
| 默认全数据+元数据校验和 | ✅（4 种算法） | ❌ | 需手动开启 | 需手动开启 |
| 透明 `zstd` / `zlib` / `lzo` 压缩 | ✅（15.28× 实测） | 仅 LZNT1 / WOF | ❌ | ❌ |
| 子卷与 O(1) RW/RO 快照 | ✅ | ❌ | ❌ | ❌ |
| O(1) Reflink 块克隆 | ✅ | ❌ | ✅ | ✅ |
| 内置多盘 RAID0/1/10/1C3/1C4 + `RAID_STRIPE_TREE` | ✅ | 外部方案 | 外部方案 | 外部方案 |
| 在线 `scrub` / `balance` / `discard` | ✅ | 部分 | 部分 | 部分 |
| Linux 6.18 `send`/`receive`、`squota`、`fs-verity` | ✅ | ❌ | ❌ | ❌ |
| Windows/Linux 原生双向无损互通 | ✅ | 仅基础读写 | ❌ | ❌ |

**客观选型结论**：若需求是与 Linux 6.x 双向原生互通、默认端到端数据防静默损坏、高压缩比低开销透明压缩（写速比 NTFS `compact /c` 快 2.4–2.7× 且空间再省 65%）、O(1) 子卷快照/Reflink、`send`/`receive` 增量备份或免驱动签名即装即用的 VHDX/移动卷，**`btrfs-win` 在功能完备性与冷热读/压缩写效率上优势明显**（三语言中 Zig 体积最小且压缩与冷读最强，C# 顺序写与多核直读最快，Go 随机写领先且构建最简洁）；若核心诉求是 Windows 本地高频小文件构建缓存（如编译期创建数万个小文件），受 WinFsp 用户态切换开销所限，**ReFS DevDrive** 仍是原生内核态最优解。

## 快速上手

### 1. 构建三套引擎（默认启用 `oss` 后端，均支持编译期切换 `builtin` 后端）

```powershell
# Go 1.27.4（纯静态零 CGO；加 -tags builtin_codecs 切到纯自研后端）
cd F:\src\btrfs-win\go
go build -o .\bin\btrfs-win-go.exe .\cmd\btrfs-win-go

# C# .NET 11.0.100 NativeAOT（加 -p:CodecBackend=builtin -p:HashBackend=builtin 切到自研后端）
cd F:\src\btrfs-win\csharp
dotnet publish .\src\BtrfsWin.Cli\BtrfsWin.Cli.csproj -c Release -r win-x64 -o .\bin

# Zig 0.17.1（加 -Dcodec_backend=builtin 切到纯 Zig 自研后端）
cd F:\src\btrfs-win\zig
zig build -Doptimize=ReleaseFast
Copy-Item .\zig-out\bin\btrfs-win-zig.exe .\bin\btrfs-win-zig.exe -Force
```

### 2. 统一 CLI 高频命令（Go / C# / Zig 参数完全对齐）

```powershell
# 格式化 2 GiB Windows 原生动态 VHDX（支持 -csum crc32c|xxhash|sha256|blake2、多盘逗号分隔、-data/-metadata RAID；按需加 -vhdx-log 开启 BAT 日志）
.\go\bin\btrfs-win-go.exe mkfs -vhdx -size 2G -label data -force .\data.vhdx

# 创建差分盘 .avhdx 与物理收缩 VHDX（三语言互通且原生兼容 Windows Mount-DiskImage）
.\go\bin\btrfs-win-go.exe vhdx diff .\data.vhdx .\child.avhdx
.\go\bin\btrfs-win-go.exe vhdx compact .\data.vhdx

# 挂载到 Windows 盘符 Z:（可选 -compress zstd|zlib|lzo、-ro、-discard、-vhdx-log、-subvol <path>）
.\go\bin\btrfs-win-go.exe mount -compress zstd .\data.vhdx Z:

# 查看卷结构、后端库与激活的 CPU 硬件指令集
.\go\bin\btrfs-win-go.exe inspect -backends
.\go\bin\btrfs-win-go.exe inspect .\data.vhdx

# 子卷、快照与默认子卷切换
.\go\bin\btrfs-win-go.exe subvol create .\data.vhdx /work
.\go\bin\btrfs-win-go.exe subvol snapshot -r .\data.vhdx /work /work-snap1
.\go\bin\btrfs-win-go.exe subvol set-default .\data.vhdx /work

# 维护与 Linux 6.x 高级生态（scrub / balance / discard / quota / verity / send-receive）
.\go\bin\btrfs-win-go.exe scrub -repair .\data.vhdx
.\go\bin\btrfs-win-go.exe balance -dusage 50 .\data.vhdx
.\go\bin\btrfs-win-go.exe quota enable -simple .\data.vhdx
.\go\bin\btrfs-win-go.exe verity enable .\data.vhdx /work/release.bin
.\go\bin\btrfs-win-go.exe send -proto 2 -compressed .\data.vhdx /work-snap1 .\snap1.btrfs

# 可选：按需管理 Windows Defender 性能排除（默认绝不自动修改，启用需管理员与 -confirm，可随时 remove 恢复）
.\go\bin\btrfs-win-go.exe defender status
.\go\bin\btrfs-win-go.exe defender add -confirm Z:\
.\go\bin\btrfs-win-go.exe defender remove Z:\
```

### 3. 启动独立部署的 Web UI（Caddy + Go 或 C# REST API 控制面）

前端采用独立静态托管架构，后端 exe 不嵌入前端资源；你可以任选 Go 或 C# 作为 REST API 控制面（默认监听 `127.0.0.1:8787`，支持 `-listen 0.0.0.0:8787` 按需对外暴露），并在页面中自由切换 Go / C# / Zig 引擎执行格式化、挂载与维护：

```powershell
# 构建前端静态产物 web/dist
cd F:\src\btrfs-win\web
bun install
bun run build

# 终端 1：启动控制面 API（Go 或 C# 二选一）
.\go\bin\btrfs-win-go.exe ui -listen 127.0.0.1:8787
# 或：.\csharp\bin\btrfs-win-csharp.exe ui -listen 127.0.0.1:8787

# 终端 2：由 Caddy 托管 web/dist 并将 /api/* 反代至控制面（默认监听 http://127.0.0.1:8080）
cd F:\src\btrfs-win\web
caddy run --config .\Caddyfile
```
