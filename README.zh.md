[English](README.md) · **简体中文** | **概览** · [使用与运维指南](docs/user-guide.zh.md) · [架构与验证](docs/architecture.zh.md) · [与 WinBtrfs 对比](docs/vs-winbtrfs.zh.md) · [性能基准](BENCHMARK.zh.md)

# btrfs-win

[![CI](https://github.com/puxu-msft/btrfs-win/actions/workflows/ci.yml/badge.svg)](https://github.com/puxu-msft/btrfs-win/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/puxu-msft/btrfs-win)](https://github.com/puxu-msft/btrfs-win/releases)

**在 Windows 用户态运行标准、Linux 兼容的 Btrfs 数据卷——读写路径零自研内核代码，通过已签名的 WinFsp 2.2 接入 Windows。**

`btrfs-win` 提供 **Go 1.27.4**、**C#（.NET 11.0.100 NativeAOT）**、**Zig 0.17.1（`ReleaseFast`）**三套磁盘格式完全对齐的用户态读写引擎，并附带独立的 React 19 + Caddy 本地 Web 控制面板。数据卷可直接装入 Windows 原生动态或差分 `[MS-VHDX]` 容器（自动继承宿主 NTFS 与 BitLocker 静态加密），也可直接挂载 MBR/GPT 原始分区与多盘 RAID 阵列。三套引擎的产物均经过 3×3 跨引擎 `check -data` 交叉校验、WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum` 及真实 Linux 内核挂载回归验证。

> **版本与边界说明**：GitHub Releases 当前最新预编译二进制基线为 **`v0.3.5`**（亦为 [`BENCHMARK.zh.md`](BENCHMARK.zh.md) 的实测基线）；下文标注 **`main`（未发布）** 的新增能力——包括已挂载卷在线 `scrub`/`balance`/`discard`、多盘降级挂载与离线扩缩容/增删盘、WinBtrfs 兼容 ADS 与 `WinFsp.Launcher`、配置驱动 SID↔UID/GID 映射与目录级大小写敏感、压缩内联写入与离线 `rescue zero-log`、完整 RAID5/6 以及 Host-Managed SMR / Zoned Btrfs——已在当前 `main` 分支落地，在下一版本发布前需从源码构建。挂载卷仍需先安装已签名的 [WinFsp 2.2+](https://winfsp.dev/rel/) 驱动（`btrfs-win` 本身在读写路径不安装任何自研内核驱动）。仓库中独立的 `kernel/btrfskm.sys` 仅为 x64 单盘 CRC32C **只读**研究原型，不随正式读写 Release 发布，也不等同于微软官方支持的生产级可写 Dev Drive。

## 为什么选择 `btrfs-win`？

- **用户态隔离 + 原生 VHDX / BitLocker 协同**：Btrfs 解析、校验、压缩与 COW 事务全部运行在用户态，引擎故障通常局限于对应进程与挂载点。原生 `[MS-VHDX]` 1.0 支持让你无需重分物理硬盘，即可在已开启 BitLocker 的 NTFS 分区上创建动态 `.vhdx` 与差分 `.avhdx`（支持 BAT 写日志、离线 `vhdx resize`（`main`）与离线 `vhdx compact`）。
- **紧跟现代 Linux 6.x 格式 + 纯 Windows 离线体检修复**：支持 `RAID_STRIPE_TREE`（Linux 6.18 无头布局）、Simple Quota（`squota`）、`send`/`receive` v1 与 v2（含压缩 `ENCODED_WRITE`）、SHA-256 `fs-verity` 与离线 `check [-repair] -data`；当前 `main`（未发布）进一步补齐完整 **RAID5/6** 奇偶校验读写/降级恢复/Scrub、**Zoned Btrfs（`INCOMPAT_ZONED`）**（严格虚拟 HM-SMR + Windows SCSI ZBC 透传）、压缩内联写入与强制二次确认的离线 `rescue zero-log`。
- **保句柄在线热升级与跨引擎切换**：无需卸载盘符或关闭应用已打开的文件句柄，即可升级引擎二进制、在线调整参数（`-profile`、`-post-sb-sync`、`-compress`、`-uid`/`-uid-map`、缓存等），甚至在同一活盘符上跨 Go / C# / Zig 无缝接管（`v0.3.5` 实测同引擎停顿 `13.1–19.6 ms`、三引擎闭环单跳 `10.2–21.8 ms`，接管失败自动回滚）。
- **已挂载卷在线维护与多盘运维闭环（`main`，未发布）**：支持通过 CLI（`-mount`/`-control-pipe`）、WinFsp `cbControl` FSCTL/IOCTL 入口或 Web 面板自动路由对活卷在线执行 `scrub`、`balance` 与 `discard`（带实时进度与取消控制）；多盘运维支持 `-degraded`/`-degraded-rw` 降级挂载及离线 `resize`、`device add`、`device remove`（含 `device remove missing` 故障盘重建）。
- **端到端校验和、透明压缩与快照**：支持 4 种全扇区校验算法（`crc32c`、`xxhash`、`sha256`、`blake2b`），透明 `zstd`/`zlib`/`lzo` 压缩配合 4 KiB 熵探针与压缩内联写入（`main`），以及 O(1) 子卷快照与元数据级 Reflink 克隆。
- **显式双层持久性、可观测性与本地 Web 控制面**：Btrfs 超级块刷盘（`-post-sb-sync always|on-flush`，默认严格 `always`）与 VHDX 元数据日志（`-vhdx-log`）解耦可控；内置原子 `metrics.json`、JSONL `-event-log` 与仅绑定本机环回的 React 19 + Caddy 管理界面。
- **开箱即用的 Windows 语义**：默认启用 NTFS 备用数据流（`user.ads.<name>`，可在 `main` 通过 `-ads-layout winbtrfs` 切至 WinBtrfs v1.10 兼容 `user.<stream>` 布局并配合离线 `ads inspect|migrate` 迁移），内置有界大小写不敏感目录缓存与目录级 `user.casesensitive`（`main`）、零注册表配置驱动 SID↔UID/GID 双向映射（`-uid`/`-gid`/`-uid-map`，`main`）、UNC 挂载（`-unc`）、符号链接/联接点、按需开启的 NT ACL 持久化（`-acl`）以及 `WinFsp.Launcher` 声明式服务挂载（`launcher`，`main`）。

## 什么时候该选 `btrfs-win`？

| 你的首要诉求 | 推荐方案 | 核心原因 |
| --- | --- | --- |
| 在 Windows 上以动态/差分 VHDX 承载可移植 Btrfs 数据卷（复用宿主 BitLocker），使用 Linux 6.x 新特性（`RAID_STRIPE_TREE`、`squota`、`send v2`、`fs-verity`，以及 `main` 的 Zoned/HM-SMR），避免自研内核驱动或需要保句柄热升级 | **`btrfs-win`** | 通过已签名 WinFsp 2.2 实现用户态隔离，原生 `[MS-VHDX]` 生命周期，三语言交叉验证，纯 Windows 离线 `check -repair`，`main` 已支持活卷在线 `scrub`/`balance`/`discard`，并具备脚本与 Web 编排能力。 |
| 插入 Linux 物理硬盘后希望 Windows PnP 自动发现分区、在资源管理器属性页（`shellbtrfs.dll`）操作、对活卷直接在线增删盘/扩缩容、看重十年社区沉淀与 LGPL-3.0 明确许可，或探索实验性系统引导 | [**`WinBtrfs`**](docs/vs-winbtrfs.zh.md) | 成熟的 Windows 原生内核驱动（`btrfs.sys`），具备 PnP 物理盘自动发现、`shellbtrfs.dll` 桌面集成、活卷在线扩缩容/设备增删以及实验性 Quibble 引导。 |
| Windows 系统启动盘，或高频创建数万个极小文件的本地编译构建缓存 | **NTFS / ReFS Dev Drive** | `btrfs-win` 不支持引导 Windows，且高频极小文件受 WinFsp 用户态跨界开销制约。 |

完整的源码核验对比、双驱动互操作注意事项以及同机对跑基准套件（`tests/benchmarks/Run-WinBtrfsComparison.ps1`）请见 [**`docs/vs-winbtrfs.zh.md`**](docs/vs-winbtrfs.zh.md)。

## 该选哪套引擎？

三套引擎共享同一磁盘格式与 CLI 契约，可随时在同一卷上互换挂载、互相校验或在线热切接管。下表摘要来自 `v0.3.5` 物理机 NVMe 实测（Windows Defender 实时防护默认开启，详见 [`BENCHMARK.zh.md`](BENCHMARK.zh.md)）：

| 引擎（`windows-amd64`） | 体积 | 内置 Web API（`ui`） | 突出优势 |
| --- | ---: | :---: | --- |
| **Go**（`btrfs-win-go.exe`） | 10.17 MiB | ✅ | 均衡通用主力；无缓冲直读最快（`895.8–914.8 MiB/s`）、4 线程并发写最高（`520.2 MiB/s`）、零 CGO 构建简单。 |
| **C# NativeAOT**（`btrfs-win-csharp.exe`） | 9.33 MiB | ✅ | Zstd 同步写最快（`1,081.3 MiB/s`）、小文件创建（`595.5 文件/秒`）与大小写不敏感 `Stat`（`93.2 ms`）最快、同引擎热升级停顿最短（`13.12 ms`）、空闲私有内存最低（`7.2 MiB`）。 |
| **Zig**（`btrfs-win-zig.exe`） | **4.20 MiB** | ❌（可由 Go/C# `ui` 编排） | 体积最小（`arm64` 仅 `3.45 MiB`）、空闲/峰值/压测后工作集最低（`11.4 / 303.1 / 235.7 MiB`）、不可压缩同步写最快（`503.0 MiB/s`）、并发元数据尾延迟最稳（P99 `19.57 ms`，全程 0 慢轮）、跨引擎接管最快（`10.23 ms`）。 |

## 快速上手（3 条命令）

1. 安装 [**WinFsp 2.2+**](https://winfsp.dev/rel/)。
2. 从 [**GitHub Releases**](https://github.com/puxu-msft/btrfs-win/releases) 下载单文件可执行程序（`btrfs-win-{go,csharp,zig}-windows-{amd64,arm64}.exe`，可对照 `SHA256SUMS.txt` 核验）。
3. 格式化、挂载并体验保句柄在线调优或热升级：

```powershell
# 1) 创建 2 GiB Windows 原生动态 VHDX 并格式化为 Btrfs（启用 BLAKE2b 校验）
.\btrfs-win-go-windows-amd64.exe mkfs -vhdx -size 2G -csum blake2 -label data -force .\data.vhdx

# 2) 挂载到 Z:（SSD 调优档位、透明 Zstd 压缩、默认严格超级块刷盘策略）
.\btrfs-win-go-windows-amd64.exe mount -profile ssd -compress zstd .\data.vhdx Z:

# 3) （另开终端）不卸载盘符、不中断已打开文件句柄，在线调优、升级或切换引擎
.\btrfs-win-go-windows-amd64.exe upgrade -mount Z: -profile hdd -post-sb-sync always
```

关于差分 `.avhdx`、`vhdx compact` / `vhdx resize`、原始 MBR/GPT 分区（`-part`）、多盘 RAID（含 `main` 新增的 RAID5/6、降级挂载与离线 `resize`/`device add|remove`）、Zoned/HM-SMR 卷、活卷在线 `scrub`/`balance`/`discard`、ADS 布局迁移与 `WinFsp.Launcher`、配置驱动 SID↔UID/GID 映射与目录级大小写敏感、子卷/快照、`squota`、`fs-verity`、`send`/`receive`、离线 `check -repair` / `rescue zero-log`、本地 Web UI 部署、按需 Defender 排除及源码构建步骤，请阅读 [**使用与运维指南**](docs/user-guide.zh.md)。

## 核心能力速览

> 标注 **`（main）`** 的能力已在当前 `main` 分支（`7f1cb93`，未发布）落地，不包含在已发布的 `v0.3.5` Release 二进制中。

| 能力 | `btrfs-win`（Go / C# / Zig） | NTFS | ReFS / ReFS Dev Drive |
| --- | :---: | :---: | :---: |
| 默认全数据 + 元数据校验和 | ✅（4 种算法） | ❌ | 需手动开启（Dev Drive 默认关闭） |
| 透明 `zstd` / `zlib` / `lzo` 压缩 | ✅（4 KiB 熵探针 + `main` 压缩内联写） | 仅 LZNT1 / WOF | ❌ |
| 子卷与 O(1) RW/RO 快照 | ✅ | ❌ | ❌ |
| 元数据级 Reflink 块克隆 | ✅ | ❌ | ✅ |
| 内置多盘 RAID0/1/10/1C3/1C4 + `RAID_STRIPE_TREE` + RAID5/6 | ✅（RAID5/6、`-degraded`、离线 `resize`/`device add\|remove` 见 `main`） | 外部方案 | 外部方案 |
| 在线 `scrub` / `balance` / `discard` 与离线 `check -repair` | ✅（`v0.3.5` 含 `mount -discard`；`main` 新增管道/FSCTL/Web 在线 `scrub`/`balance`/`discard`） | 部分 | 部分 |
| Linux 6.18 `send`/`receive` v1 & v2、`squota`、`fs-verity`、Zoned/HM-SMR | ✅（`main` 含 `INCOMPAT_ZONED` + 虚拟 HM-SMR + SCSI ZBC；实体 HM-SMR 与 Linux 原生 Zoned 挂载待验） | ❌ | ❌ |
| 保句柄在线热升级与跨引擎接管 | ✅ | ❌ | ❌ |
| Windows / Linux 原生双向卷互通 | ✅（`main` 新增 `-ads-layout winbtrfs`、`-uid-map`、目录级 `user.casesensitive`） | 仅基础读写 | ❌ |

## 文档体系与目录结构

### 四层文档导航

| 层级 | 文档 | 内容定位 |
| --- | --- | --- |
| **L1 入口概览** | [`README.md`](README.md) / `README.zh.md` | 3 分钟了解项目定位、引擎选型与快速上手 |
| **L2 选型对比** | [`docs/vs-winbtrfs.md`](docs/vs-winbtrfs.md) / [**`docs/vs-winbtrfs.zh.md`**](docs/vs-winbtrfs.zh.md) | 与 `maharmstone/btrfs`（WinBtrfs）的源码级客观对比、场景选型表与双驱动互操作避坑指南 |
| **L3 使用与运维** | [`docs/user-guide.md`](docs/user-guide.md) / [**`docs/user-guide.zh.md`**](docs/user-guide.zh.md) | 全量已核验 CLI 用法、VHDX/Raw/RAID 运维、调优档位、热升级、持久性、离线 `check`、Web 控制面与已知限制 |
| **L4 原理与证据** | [`docs/architecture.md`](docs/architecture.md) / [**`docs/architecture.zh.md`**](docs/architecture.zh.md) · [`BENCHMARK.md`](BENCHMARK.md) / [**`BENCHMARK.zh.md`**](BENCHMARK.zh.md) | 分层架构、保句柄热升级协议、编解码/哈希后端、CI/契约/Linux 6.18 验证体系、`kernel/btrfskm.sys` 原型边界与全量实测基准 |

### 仓库目录

| 路径 | 说明 |
| --- | --- |
| `go/` | Go 1.27.4 零 CGO Btrfs 引擎、原生 `mkfs`/`[MS-VHDX]`、WinFsp 2.2 前端（含保句柄热升级）与 REST API v1 控制面 |
| `csharp/` | C# .NET 11.0.100 NativeAOT Btrfs 引擎、原生 `mkfs`/`[MS-VHDX]`、WinFsp 2.2 前端（含保句柄热升级）与 REST API v1 控制面 |
| `zig/` | Zig 0.17.1 `ReleaseFast` Btrfs 引擎、原生 `mkfs`/`[MS-VHDX]` 与 WinFsp 2.2 前端（含保句柄热升级）；后端与分发条款见 [`zig/README.md`](zig/README.md) |
| `web/` | React 19 + TypeScript + Vite 独立 Web 管理前端与本机环回 `Caddyfile` |
| `kernel/` | 独立 Windows x64 单盘 CRC32C **只读**内核 FSD 原型（`btrfskm.sys`，不随正式读写 Release 发布） |
| `tests/` | 黑盒契约套件（`tests/contract/`）、统一基准脚本（`tests/benchmarks/`）与 Linux 6.18 互通验收套件 |
| `docs/` | 中英双语专题文档（`vs-winbtrfs`、`user-guide`、`architecture`） |
