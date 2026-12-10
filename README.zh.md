[English](README.md) | 简体中文 | [性能基准](BENCHMARK.zh.md)

# btrfs-win

[![CI](https://github.com/puxu-msft/btrfs-win/actions/workflows/ci.yml/badge.svg)](https://github.com/puxu-msft/btrfs-win/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/puxu-msft/btrfs-win)](https://github.com/puxu-msft/btrfs-win/releases)

**在 Windows 上以纯用户态运行标准、Linux 兼容的 Btrfs 文件系统——免内核驱动签名、无蓝屏风险。**

`btrfs-win` 提供 **Go 1.27.4**、**C# (.NET 11.0.100 NativeAOT)**、**Zig 0.17.1 (`ReleaseFast`)** 三套功能对齐的 WinFsp 2.2 用户态读写引擎，附带共享 React 19 + Caddy 独立 Web 控制面板，以及一套原生 Windows 内核态只读 FSD 原型（`kernel/btrfskm.sys`）。卷可装入 Windows 原生动态或差分 VHDX（天然兼容宿主 NTFS 与 BitLocker 加密），也可直接挂载 MBR/GPT 原始分区与多盘 RAID 阵列。三套引擎的格式化与读写产物均通过 WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum`（0 错误）、真实 Linux 内核挂载及 3×3 跨引擎 `check -data` 交叉验证。

## 为什么选择 `btrfs-win`？

- **纯用户态安全 + 原生 VHDX / BitLocker 协同**：基于 WinFsp 2.2 实现，读写路径零自定义内核代码。将 Btrfs 封装在动态 `.vhdx` 或差分 `.avhdx` 中，既保留宿主 NTFS 与 BitLocker 保护，又完整获得 Btrfs 特性。
- **活句柄零停盘热升级（方案 D）**：升级二进制或在线调整运行期参数（`-profile`、`-post-sb-sync`、`-compress`、缓存容量等）无需卸载盘符，也不会中断应用已打开的文件句柄。实测 2,007 个活句柄同引擎切换停顿仅 **13.6–50.6 ms**（三语言跨引擎闭环 `csharp -> go -> zig -> csharp` 仅 **6.4–23.8 ms**），且接管失败自动回滚。
- **开箱即用的 Windows 生态集成**：默认启用 NTFS 备用数据流 ADS（`user.ads.*` xattr 支撑，可用 `-no-streams` 关闭），与资源管理器及 SmartScreen 无缝兼容；同时提供目录大小写缓存（`WinFspDirCaseCache`）、UNC 共享挂载（`-unc`）、符号链接/联接点与可选 NTFS ACL 映射（`-acl`）。
- **端到端校验和、透明压缩与 Reflink**：默认全扇区 `blake2b`/`crc32c`/`xxhash`/`sha256` 校验，透明 `zstd`/`zlib`/`lzo` 压缩配合 4 KiB 熵探针（不可压缩数据 100% 跳过零浪费，可压缩 W2 实测 32× 压缩比），以及 O(1) 子卷快照与元数据级 Reflink 块克隆。
- **显式 COW 崩溃一致性与 7 维离线修复**：支持 `-post-sb-sync always`（默认，逐事务超级块持久化）与 `on-flush`（减少高延迟介质额外刷盘屏障），支持 `[MS-VHDX]` 元数据 BAT 日志化（`-vhdx-log`，`vhdx compact` 默认开启，可用 `-no-vhdx-log` 关闭），并自带纯 Windows 离线 7 维 `check [-repair] -data`。
- **零开销可观测性**：提供原子落盘的 `metrics.json`（`-metrics-file`）与带节流的 JSONL 运行事件流（`-event-log`）。
- **三语言全功能互通 + 独立 Web UI**：同一份卷可在 Go、C#、Zig 之间自由切换挂载与体检，也可通过 React 19 + Caddy Web 面板统一编排管理。

## 该选哪套引擎？

三套引擎磁盘格式完全一致、CLI 参数对齐，且通过 3×3 跨引擎 `check -data` 零错误验证。基于 `v0.3.4` 官方成品物理机实测（[`BENCHMARK.zh.md`](BENCHMARK.zh.md)）：

- **Zig（`btrfs-win-zig.exe`，`4.19 MiB`）——最小体积、最低工作集与直读/校验/低延迟冠军**：单文件体积最小（`amd64` `4.19 MiB` / `arm64` `3.44 MiB`），空闲/峰值/压测后工作集最低（`11.3 / 336.8 / 266.4 MiB`），不可压缩同步写（`546.7 MiB/s`）、W1/W2 双项直读（`1,029.4 / 1,044.9 MiB/s`）、并发元数据尾延迟（P99 `17.44 ms` / Max `19.40 ms`）、2,000 小文件（`719.6 f/s`）、1,000 次大小写不敏感 `Stat`（`78.7 ms`）、离线 `check -data`（`310.5–324.1 ms`）与跨引擎接管（`go -> zig` `6.44 ms`）全面领跑。
- **C# NativeAOT（`btrfs-win-csharp.exe`，`9.33 MiB`）——`zstd` 同步写、4T 混合写与最低私有内存冠军**：`zstd` 同步写（`1,211.0 MiB/s`）、4 线程混合写（`576.5 MiB/s`）与空闲私有内存（`7.1 MiB`）第一，W1 直读 `969.0 MiB/s`，默认对照轮 W3 P99 低至 `7.82 ms`，离线 `check -data` `358.9–372.1 ms`，2,007 句柄热切 `24.43 ms`，同时内置完整 REST API 控制面（`ui`）。
- **Go（`btrfs-win-go.exe`，`10.17 MiB`）——最快同引擎热切、零 CGO 构建与内置 Web 控制面**：2,007 活句柄同引擎热升级停顿最短（`13.62 ms`）、自动回滚最快（`95.5 ms`）、`zstd` 压缩 CPU 耗时最短（`13.1 ms`），W3 元数据尾延迟稳健（P99 `29.66 ms`），W2 写读双破 1 GiB/s（`1,084.7 / 1,034.3 MiB/s`），并内置完整 REST API 控制面（`ui`）。

完整三语言基准（吞吐、尾延迟、`-post-sb-sync` 与 `-vhdx-log` 开销、方案 D 同/跨引擎活句柄热升级、内存、3×3 交叉体检）以及与 NTFS、ReFS、ReFS DevDrive、`kernel/btrfskm.sys` 的跨文件系统参照，统一收录于 [**`BENCHMARK.zh.md`**](BENCHMARK.zh.md)。

## 核心特性对比

| 特性 | `btrfs-win` (Go / C# / Zig) | NTFS | ReFS | ReFS DevDrive |
| --- | :---: | :---: | :---: | :---: |
| 默认全数据+元数据校验和 | ✅（4 种算法） | ❌ | 需手动开启 | 需手动开启 |
| 透明 `zstd` / `zlib` / `lzo` 压缩 | ✅（含 4 KiB 熵探针） | 仅 LZNT1 / WOF | ❌ | ❌ |
| 子卷与 O(1) RW/RO 快照 | ✅ | ❌ | ❌ | ❌ |
| 元数据级 Reflink 块克隆 | ✅ | ❌ | ✅ | ✅ |
| 内置多盘 RAID0/1/10/1C3/1C4 + `RAID_STRIPE_TREE` | ✅ | 外部方案 | 外部方案 | 外部方案 |
| 在线 `scrub` / `balance` / `discard` | ✅ | 部分 | 部分 | 部分 |
| Linux 6.18 `send`/`receive`、`squota`、`fs-verity` | ✅ | ❌ | ❌ | ❌ |
| 活句柄零停盘热升级（不断开已打开文件） | ✅（方案 D） | ❌ | ❌ | ❌ |
| Windows/Linux 原生双向无损互通 | ✅ | 仅基础读写 | ❌ | ❌ |

## 快速上手

### 1. 直接使用 GitHub Releases 预编译单文件（`amd64` / `arm64`，3 条命令跑起来）

1. 安装 [WinFsp 2.2+](https://winfsp.dev/rel/)。
2. 从 [GitHub Releases](https://github.com/puxu-msft/btrfs-win/releases) 下载单文件可执行程序（`btrfs-win-{go,csharp,zig}-windows-{amd64,arm64}.exe`，可对照 `SHA256SUMS.txt` 校验）。
3. 创建、挂载并体验活句柄热升级：

```powershell
# 1) 创建 2 GiB Windows 原生动态 VHDX 并格式化为 Btrfs（启用 BLAKE2b 校验）
.\btrfs-win-go-windows-amd64.exe mkfs -vhdx -size 2G -csum blake2 -label data -force .\data.vhdx

# 2) 挂载到 Z:（SSD 调优档位、zstd 压缩、默认严格持久性、默认启用方案 D 活句柄热升级）
.\btrfs-win-go-windows-amd64.exe mount -profile ssd -compress zstd .\data.vhdx Z:

# 3) （另开终端）不卸载盘符、不中断已打开句柄，在线升级或动态切换运行参数
.\btrfs-win-go-windows-amd64.exe upgrade -mount Z: -profile hdd -post-sb-sync always
```

### 2. 常用 CLI 命令（Go / C# / Zig 参数对齐）

```powershell
# 调优档位（-profile default|hdd|ssd|low-mem）、超级块后刷盘策略（-post-sb-sync always|on-flush，默认 always）与可观测性输出
.\btrfs-win-go.exe mount -profile ssd -compress zstd -post-sb-sync always -metrics-file .\metrics.json -event-log .\events.jsonl .\data.vhdx Z:

# 关闭 NTFS ADS 流（默认开启），或挂载为 UNC 共享 / 指定子卷 / 指定分区
.\btrfs-win-go.exe mount -no-streams .\data.vhdx Z:
.\btrfs-win-go.exe mount -unc \btrfs\data .\data.vhdx
.\btrfs-win-go.exe mount -subvol @work -part 2 .\disk.img Z:

# 指定新版本可执行文件热升级，或演练接管失败自动回滚（-simulate-fail）
.\btrfs-win-go.exe upgrade -mount Z: -exe .\btrfs-win-go-new.exe
.\btrfs-win-go.exe upgrade -mount Z: -simulate-fail

# 创建差分盘 .avhdx 与物理收缩 VHDX（compact 默认启用日志化 BAT 保护，可用 -no-vhdx-log 关闭）
.\btrfs-win-go.exe vhdx diff .\data.vhdx .\child.avhdx
.\btrfs-win-go.exe vhdx compact .\data.vhdx
.\btrfs-win-go.exe vhdx compact -no-vhdx-log .\data.vhdx

# 查看分区表、激活的编解码/哈希后端与 CPU SIMD 指令集、卷元数据
.\btrfs-win-go.exe inspect -partitions .\disk.img
.\btrfs-win-go.exe inspect -backends
.\btrfs-win-go.exe inspect .\data.vhdx

# 纯 Windows 离线 7 维深度体检与安全原地修复
.\btrfs-win-go.exe check -data .\data.vhdx
.\btrfs-win-go.exe check -repair -data .\data.vhdx

# 子卷、快照与 Linux 6.x 维护生态
.\btrfs-win-go.exe subvol create .\data.vhdx /work
.\btrfs-win-go.exe subvol snapshot -r .\data.vhdx /work /work-snap1
.\btrfs-win-go.exe subvol set-default .\data.vhdx /work
.\btrfs-win-go.exe scrub -repair .\data.vhdx
.\btrfs-win-go.exe balance -dusage 50 .\data.vhdx
.\btrfs-win-go.exe quota enable -simple .\data.vhdx
.\btrfs-win-go.exe verity enable .\data.vhdx /work/release.bin
.\btrfs-win-go.exe send -proto 2 -compressed .\data.vhdx /work-snap1 .\snap1.btrfs

# 可选：按需管理 Windows Defender 性能排除（绝不自动修改，需管理员权限与显式 -confirm）
.\btrfs-win-go.exe defender status
.\btrfs-win-go.exe defender add -confirm Z:\
.\btrfs-win-go.exe defender remove Z:\
```

### 3. 从源码构建（默认 `oss` 后端，均支持编译期切换 `builtin` 自研后端）

```powershell
# 在仓库根目录执行
$repo = (Get-Location).Path

# Go 1.27.4（零 CGO 静态构建；加 -tags builtin_codecs 切至纯自研后端）
Push-Location (Join-Path $repo "go")
New-Item -ItemType Directory -Force .\bin | Out-Null
go build -trimpath -ldflags="-s -w" -o .\bin\btrfs-win-go.exe .\cmd\btrfs-win-go
Pop-Location

# C# .NET 11.0.100 NativeAOT（需安装 MSVC BuildTools；加 -p:CodecBackend=builtin -p:HashBackend=builtin 切至自研后端）
Push-Location (Join-Path $repo "csharp")
dotnet publish .\src\BtrfsWin.Cli\BtrfsWin.Cli.csproj -c Release -r win-x64 -o .\bin
Pop-Location

# Zig 0.17.1（加 -Dcodec_backend=builtin 切至纯 Zig 自研后端）
Push-Location (Join-Path $repo "zig")
zig build -Doptimize=ReleaseFast
New-Item -ItemType Directory -Force .\bin | Out-Null
Copy-Item .\zig-out\bin\btrfs-win-zig.exe .\bin\btrfs-win-zig.exe -Force
Pop-Location
```

### 4. 启动独立部署的 Web UI（Caddy + Go 或 C# 控制面）

前端采用独立静态资产分发（Releases 中提供 `btrfs-win-web-dist.zip`，也可从 `web/` 构建）。任选 Go 或 C# 启动本地 REST API 控制面（默认监听 `127.0.0.1:8787`），即可在浏览器中统一调度三套引擎：

```powershell
# 1) 构建 web/dist（或直接解压 Releases 中的 btrfs-win-web-dist.zip）
Push-Location .\web
bun install
bun run build
Pop-Location

# 2) 终端 1（仓库根目录）：启动控制面 API（Go 或 C# 二选一）
.\go\bin\btrfs-win-go.exe ui -listen 127.0.0.1:8787
# 或：.\csharp\bin\btrfs-win-csharp.exe ui -listen 127.0.0.1:8787

# 3) 终端 2（web/ 目录）：通过 Caddy 托管静态页面并将 /api/* 反代至控制面（默认 http://127.0.0.1:8080）
Push-Location .\web
caddy run --config .\Caddyfile
Pop-Location
```

## 目录结构

| 路径 | 说明 |
| --- | --- |
| `go/` | Go 1.27.4 零 CGO Btrfs 引擎、原生 `mkfs`/完整 `[MS-VHDX]`、WinFsp 2.2 前端（含方案 D 热升级）与 REST API v1 控制面 |
| `csharp/` | C# .NET 11.0.100 NativeAOT（`avx` 基线）Btrfs 引擎、原生 `mkfs`/完整 `[MS-VHDX]`、WinFsp 2.2 前端（含方案 D 热升级）与 REST API v1 控制面 |
| `zig/` | Zig 0.17.1 `ReleaseFast` Btrfs 引擎、原生 `mkfs`/完整 `[MS-VHDX]` 与 WinFsp 2.2 前端（含方案 D 热升级） |
| `web/` | React 19 + TypeScript + Vite 独立 Web 管理界面与 `Caddyfile` |
| `kernel/` | Windows x64 原生内核态只读 Btrfs FSD 原型（`btrfskm.sys`，用于内核态性能上限参照与原生 DevDrive 验证） |
| `tests/` | 场景化黑盒契约套件（`tests/contract/`）、统一基准入口（`tests/benchmarks/`）与共享验收/互通套件 |
| `BENCHMARK.md` / `BENCHMARK.zh.md` | 统一权威的 `v0.3.4` 三语言性能基准、Defender A/B 与外部瓶颈拆账证据、持久性/热升级实测，以及与 NTFS / ReFS / DevDrive / `kernel/btrfskm.sys` 的跨文件系统参照 |
