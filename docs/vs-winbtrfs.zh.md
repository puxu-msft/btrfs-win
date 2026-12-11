[English](vs-winbtrfs.md) · **简体中文** | [概览](../README.zh.md) · [使用与运维指南](user-guide.zh.md) · [架构与验证](architecture.zh.md) · **与 WinBtrfs 对比** · [性能基准](../BENCHMARK.zh.md)

# Windows 上的两种 Btrfs：`btrfs-win` 与 `WinBtrfs`（`maharmstone/btrfs`）客观技术对比报告

> **基准版本与调研口径**：本报告基于 2026-12-11 的双边源码、Release 资产与公开仓库记录整理，对比对象为 [`puxu-msft/btrfs-win`](https://github.com/puxu-msft/btrfs-win)（最新已发布 Release **`v0.3.5`** / `01bbaf0`，叠加当前未发布 **`main`** 分支 **`7f1cb93`**）与 [`maharmstone/btrfs`](https://github.com/maharmstone/btrfs)（WinBtrfs，最新 Release `v1.10`，默认分支 `2eee38d`）。凡 `v0.3.5` 之后（commits `5a77999..7f1cb93`）新增的能力均明确标注 **`main`（未发布）**，不包含在 `v0.3.5` 预编译 Release 产物中；第七节的性能数字仍全部对应已发布的 `v0.3.5` 裸机实测基线。除非特别注明，文中 `btrfs-win` 指基于 WinFsp 2.2 的 Go / C# NativeAOT / Zig 用户态读写引擎；`kernel/btrfskm.sys` 单独标为只读内核原型。本报告不虚构未经实测的跨项目跑分，所有结论均可回溯至具体源码或自动化测试记录。

---

## 一、导语：两条互补的工程路线

在 Windows 上运行 Btrfs，目前存在两条差异鲜明的技术路线：

- **`WinBtrfs`（`maharmstone/btrfs`）** 是拥有十年积累的原生 Windows 内核文件系统驱动（`btrfs.sys`），直接接入 Windows 存储栈、Cache Manager、PnP 设备发现与资源管理器 Shell 属性页，目标是让 Btrfs 物理分区像 NTFS 一样原生融入 Windows 系统。
- **`btrfs-win`（`puxu-msft/btrfs-win`）** 则是面向现代工作流重新设计的用户态多引擎实现（Go 1.27.4、C# .NET 11 NativeAOT、Zig 0.17.1），通过成熟签名的 **WinFsp 2.2** 向上提供读写文件系统，向下原生读写动态/差分 `[MS-VHDX]` 容器、MBR/GPT 原始分区、多盘 RAID 阵列（`main` 含 RAID5/6）以及 Host-Managed SMR / Zoned Btrfs 设备（`main`）。它聚焦于**无自研读写内核驱动的风险隔离、现代 Linux 6.x Btrfs 特性前沿覆盖、受控保句柄在线热升级，以及三语言交叉验证的磁盘格式可靠性**。

两者并非简单的“新旧替代”关系，而是分别瞄准了不同的工程权衡。理解各自的设计边界，是做出正确选型的关键。

```mermaid
flowchart LR
    subgraph BW["btrfs-win（用户态多引擎路线）"]
        direction TB
        App1["Windows 应用 / 资源管理器"] --> WinFsp["WinFsp 2.2 已签名内核驱动"]
        WinFsp <--> Engine["用户态引擎 Go / C# / Zig\n（保句柄热切 + 活卷在线维护）"]
        Web["React + Caddy 本地控制面\nREST API v1 / 指标日志"] -.管理.-> Engine
        Engine --> Store1["原生动态/差分 VHDX（可叠加宿主 BitLocker）\n或 Raw 分区 / RAID0–6 / Zoned HM-SMR"]
    end

    subgraph WB["WinBtrfs（原生内核驱动路线）"]
        direction TB
        App2["Windows 应用 / 资源管理器\n（含 shellbtrfs.dll 属性页）"] --> KDrv["btrfs.sys 原生内核 FSD\n（Cache Manager / Fast I/O / PnP）"]
        KDrv --> Store2["物理磁盘 / Btrfs 分区 / 无分区卷\n（含 RAID5/6，可选 Quibble 实验性引导）"]
    end
```

---

## 二、快速选型：什么场景该选谁？

| 你的首要诉求 | 推荐方案 | 核心原因与注意事项 |
| --- | --- | --- |
| 在 Windows 上创建可移植、可文件级备份的 Btrfs 数据卷，装入动态/差分 VHDX 并复用宿主 BitLocker | **`btrfs-win`** | 原生 `[MS-VHDX]` 1.0 支持（含父链、BAT 写日志、`main` 离线 `vhdx resize` 与 `vhdx compact`），无需重分物理盘；拷贝运行中的镜像不等于一致快照，差分盘需连同父链一起保护。 |
| 希望避免引入第三方自研内核文件系统驱动、降低驱动策略/蓝屏风险，并支持命令行、`WinFsp.Launcher`、API 或 Web 自动化编排 | **`btrfs-win`** | Btrfs 解析、校验、压缩与 COW 全部运行在用户态，读写路径无自研内核代码（挂载仍需安装 WinFsp 2.2）；内置指标快照、事件流、受控保句柄热升级，以及 `main` 新增的活卷在线 `scrub`/`balance`/`discard` 与声明式 `WinFsp.Launcher` 清单。 |
| 需要与 Linux 6.x 前沿卷格式互通（`RAID_STRIPE_TREE`、`squota`、`send/receive v2`、SHA-256 `fs-verity`，以及 `main` 的 Zoned/HM-SMR）或纯 Windows 离线校验修复 | **`btrfs-win`（或 Linux）** | WinBtrfs v1.10 挂载时直接拒绝 `RAID_STRIPE_TREE`、`SIMPLE_QUOTA` 与 `INCOMPAT_ZONED`，仅支持 `send/receive v1`，完整 `fs-verity` 仍在 TODO，`ubtrfs.dll` 的 `ChkdskEx` 为空实现。需注意：`btrfs-win` 的实体 HM-SMR 真机 ZBC I/O 与 Linux 原生内核 Zoned 挂载仍列在路线图待验证项中。 |
| 插入 Linux 物理硬盘后希望 Windows PnP 自动发现分区、在资源管理器属性页管理子卷/快照，或在已挂载卷上直接执行**在线**设备增删与**在线**扩缩容 | **`WinBtrfs`** | 系统级 PnP 物理盘自动发现、成熟的 `shellbtrfs.dll` 图形化集成、已挂载卷在线设备增删与在线扩缩容、原生 `fsutil` 目录大小写敏感、十年社区沉淀与明确的 LGPL-3.0 许可证；部署前建议按目标 Windows 安全策略先行试装。 |
| 访问既有 Btrfs 奇偶校验阵列（RAID5 / RAID6） | **优先 Linux；需 Windows 时可选 `btrfs-win`（`main`）或 `WinBtrfs`** | `btrfs-win`（`main` 未发布，不含于 `v0.3.5` 预编译二进制）与 `WinBtrfs` 均已实现 RAID5/6 读写、降级恢复与 scrub。传统 Btrfs RAID5/6 存在固有的 write-hole / 部分条带 RMW 断电运维注意点——接入生产阵列前务必保留验证过的备份、考虑元数据采用镜像（`raid1`/`raid1c3`）并先做只读验证。 |
| Windows 系统启动盘，或高频创建数万个极小文件的本地编译构建缓存 | **常规留用 NTFS / ReFS Dev Drive** | 若专门研究从 Btrfs 启动 Windows，可关注 WinBtrfs + 实验性 Quibble；`btrfs-win` 不提供系统引导或生产级可写 Dev Drive，高频小文件受用户态跨界开销制约。 |

---

## 三、为什么选择 `btrfs-win`：五大核心差异化价值

### 1. 用户态隔离 + 原生 VHDX 容器与宿主 BitLocker 协同

对于大量 Windows 开发者和跨平台用户而言，为体验 Btrfs 而重新划分物理磁盘、或在受管设备上安装第三方内核文件系统驱动，往往是最大的心理与合规门槛。`btrfs-win` 把整个 Btrfs 引擎（B-tree 解析、校验和、透明压缩、COW 事务）放在用户态进程中运行，仅借助已长期签名发布的 **WinFsp 2.2** 完成与 Windows I/O 管理器的桥接。引擎异常通常局限在当前进程与挂载实例内，不会像自研内核驱动缺陷那样直接波及整机内核（当然，用户态隔离不能承诺绝对零蓝屏或断电时未刷盘数据不丢失）。

更贴合 Windows 日常工作流的是三套引擎对 **`[MS-VHDX]` 1.0** 的原生支持：一条 `mkfs -vhdx` 命令即可在现有 NTFS/BitLocker 卷上生成按需增长的动态 `.vhdx` 或差分 `.avhdx`，无需 Hyper-V 管理工具或磁盘管理介入，还支持 BAT 写日志保护、离线 `vhdx resize`（`main`，可与 Btrfs `resize` 衔接）以及离线 `vhdx compact` 物理收缩。容器文件放置在已开启 BitLocker 的宿主盘上时，可自然继承宿主卷的静态加密保护（注：这属于宿主层静态加密，而非 Btrfs 内建加密，且不保护已解锁主机上的明文访问或拷出到未加密介质后的文件）。

### 2. 紧跟现代 Linux 6.x Btrfs 生态，且自带纯 Windows 离线体检修复

Linux 6.x 近年来陆续引入并普及了多项关键特性，但既有 Windows 方案尚未跟上。`btrfs-win` 在源码层面对现代格式做了系统性覆盖：

- **`RAID_STRIPE_TREE`**：支持 Linux 6.18 无头 `RAID_STRIPE_KEY` 布局（同时对早期实验性 8 字节头布局保持只读兼容并限制写入）；
- **Simple Quota（`squota`）**：支持 `0/<subvolume>` 计数与限额管理；
- **`send` / `receive` v1 与 v2**：支持完整流、增量流、clone 与压缩 `ENCODED_WRITE` 路径（加密 `ENCODED_WRITE` 按规范显式拒绝）；
- **`fs-verity`**：支持常规文件的 SHA-256 + 4 KiB Merkle 树生成、只读锁定、digest 计量与读取校验，并与 Linux 测试交叉核对布局；
- **Host-Managed SMR / Zoned Btrfs（`INCOMPAT_ZONED`，`main`）**：支持双 Zone 环形超级块日志、1:1 `zone_size` 块组、独立双 Zone `METADATA|DUP`、严格 `alloc_offset == wp` 顺序写、空块组 `ResetZone` 回收、严格写指针校验的虚拟 HM-SMR 后端（`mkfs -zoned-emu`、`inspect -zones`）以及 Windows `IOCTL_SCSI_PASS_THROUGH_DIRECT` ZBC 透传层（实体 HM-SMR 真机 ZBC I/O 与原生 Linux 内核 Zoned 挂载仍列在路线图待验证项中）；
- **完整 RAID5/6 + 压缩内联写入 + 应急 `rescue zero-log`（`main`）**：提供独立分层 `raid56` 模块（`GF(2^8)` 多项式 `0x11D`、64-bit SWAR P/Q、单/双盘恢复、Full Stripe 旋转与受控 RMW、在线/离线奇偶 Scrub）、`-compress` 下小型可压缩文件自动写入压缩 inline extents，以及强制二次确认的离线 `rescue zero-log` 救援命令（同时保持正常 `Open`/`mount` 对非空 `log_root` 的只读保护）；
- **纯 Windows 离线深度 `check [-repair] -data`**：无需切回 Linux 即可在 Windows 上对超级块镜像、chunk/设备映射、全 B-tree 结构与副本、extent/块组、free space tree、CSUM 与全量数据扇区（`main` 含 RAID5/6 奇偶与 Zoned 写指针不变量）及各子卷 FS 元数据执行核对与受限原地修复（修复前仍建议先备份并卸载）。

### 3. 受控保句柄在线热升级与跨语言引擎切换

这是用户态架构赋予 `btrfs-win` 的一项独特能力。`btrfs-win` 通过自定义 WinFsp `OVERLAPPED` 分发器，在执行 `upgrade` 命令时先预热新进程，短暂排空进行中的请求，再把内核 `VolumeHandle`、`MountHandle` 及进程内追踪的打开句柄状态经命名管道完整移交给新进程，并在接管异常时自动回滚回旧进程。

这意味着升级引擎二进制、在线切换调优档位（`-profile`）、调整超级块刷盘策略（`-post-sb-sync`）、压缩参数或 SID↔UID 映射（`main` 的 `-uid`/`-gid`/`-uid-map`），甚至在 **Go、C# NativeAOT、Zig 三种语言引擎之间无缝接管同一个已挂载盘符**，都不需要卸载驱动器或关闭应用程序已打开的文件句柄。`v0.3.5` 实测显示：在持有 1 个活跃应用文件句柄并移交 2,007 条引擎追踪句柄记录时，同引擎 I/O 停顿为 **13.12–19.63 ms**；三引擎闭环切换（`csharp -> go -> zig -> csharp`，持有 3 个活跃应用句柄）单跳停顿为 **10.23–21.80 ms**，且附带 `-simulate-fail` 自动回滚验证。

### 4. 三套独立语言引擎互为参照，配合 Linux 6.18 真内核回归

文件系统的最大信任成本在于静默格式缺陷。`btrfs-win` 没有把正确性押注在单一实现自证上，而是维护了 **Go 1.27.4、C# .NET 11 NativeAOT、Zig 0.17.1** 三套共享磁盘格式与 CLI 契约的独立引擎，并按用途提供清晰分工：

| 引擎（`v0.3.5` `windows-amd64`） | 体积 | 突出特点 | 典型适用偏好 |
| --- | ---: | --- | --- |
| **Go** (`btrfs-win-go.exe`) | 10.17 MiB | 零 CGO 构建简单、无缓冲直读最快（895.8–914.8 MiB/s）、4 线程并发写最高（520.2 MiB/s）、内置 REST API 控制面 | 默认通用主力，兼顾直读吞吐与 Web 管理 |
| **C# NativeAOT** (`btrfs-win-csharp.exe`) | 9.33 MiB | Zstd 同步写最快（1,081.3 MiB/s）、小文件与大小写不敏感 Stat 最快、同引擎热切最快（13.12 ms）、空闲专用内存最低（7.2 MiB）、内置 REST API 控制面 | 重度 Zstd 压缩写入、低闲置私有内存或偏爱 .NET 生态 |
| **Zig** (`btrfs-win-zig.exe`) | **4.20 MiB** | 体积最小（`arm64` 仅 3.45 MiB）、空闲/峰值/压测后工作集最低（11.4 / 303.1 / 235.7 MiB）、不可压缩同步写最快（503.0 MiB/s）、并发元数据零慢轮次（P99 19.57 ms） | 追求极致轻量分发、低内存占用与低尾延迟 |

每次验收不仅对三套引擎互做 **3×3 跨引擎 `check -data` 交叉体检**，还会把写入后的镜像交给 **WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum`** 与真实 Linux 内核挂载做外部裁判。需要客观说明的是，共享规格与测试套件能有效暴露单实现误写，但不能完全排除三实现共同误读规范的可能，也不等同于经过多年海量生产环境暴露后的零缺陷承诺。

### 5. 显式耐久性分层、活卷在线维护、可观测性与现代控制面

`btrfs-win` 将持久化策略拆分为清晰可控的两层：Btrfs 层通过 `-post-sb-sync always|on-flush`（默认严格的 `always`）控制超级块提交后的刷盘屏障；VHDX 层通过 `-vhdx-log`（挂载默认关闭、`vhdx compact` 默认开启）控制新块分配时的 BAT 循环日志。配合原子更新的 `metrics.json` 快照、节流 JSONL 事件日志、声明式 `WinFsp.Launcher` 服务清单（`main`）、活卷在线 `scrub`/`balance`/`discard` 自动路由（`main`）以及 Go/C# REST API v1 + React 19 + Caddy 本地 Web 控制面，运维排查和脚本自动化都比传统手工注册表/弹窗路径更透明（注：Caddy 默认仅绑定本地环回，并非公网或多租户服务）。

---

## 四、尊重事实：`WinBtrfs` 的不可替代优势与成熟积淀

任何试图靠贬低 `maharmstone/btrfs` 来抬高自己的对比都缺乏工程诚意。即便在 `btrfs-win` 当前 `main` 补齐多项能力之后，作为 Windows 社区使用最广泛的开源 Btrfs 驱动，`WinBtrfs`（`v1.10`）在以下领域依然拥有非常扎实的领先优势：

1. **十年社区沉淀、明确开源许可与全架构分发**：自 2016 年创立以来积累了约 7,966 stars、316 forks、超过 5,300 次提交，采用清晰的 **LGPL-3.0** 许可证，官方发布覆盖 `x86 / amd64 / arm / aarch64` 四种架构以及调试符号，并已融入 Chocolatey、Scoop 与 ReactOS 生态。
2. **无缝的 Windows 原生 PnP 物理卷发现**：`btrfs.sys` 运行在 Windows 内核文件系统层，可直接自动发现 Windows 原生磁盘管理通常忽略的物理 Btrfs 分区和无分区卷，无缝接入 Windows Cache Manager 与 Fast I/O，无需为每块物理盘手工编写挂载命令或清单。
3. **成熟的桌面图形化集成与实验性系统引导**：自带 `shellbtrfs.dll` 资源管理器扩展，右键属性页即可直观创建子卷/快照、触发 reflink、查看空间分配与管理 scrub/balance；配合 `ubtrfs.dll` 接入 Windows 格式化流程；对有探索意愿的高级用户，作者还维护了实验性 UEFI 引导器 [Quibble](https://github.com/maharmstone/quibble) 以实现从 Btrfs 引导 Windows。
4. **已挂载卷在线增删盘、在线扩缩容与 Linux Balance 续跑**：虽然 `btrfs-win`（`main`）已补齐已挂载卷上的在线 `scrub`/`balance`/`discard`，但 WinBtrfs 还能在卷挂载状态下直接执行**在线成员盘增删与在线卷扩缩容**（并续跑 Linux 发起的 balance），而 `btrfs-win` 的成员盘增删与扩缩容目前仍为离线模式。
5. **更原生的内核 NT 文件语义集成**：内核态原生处理 Windows 10 `FileCaseSensitiveInformation`（因此可直接对盘符调用 `fsutil file queryCaseSensitiveInfo/setCaseSensitiveInfo`，而 WinFsp 2.2 内核尚未分发信息类 71），同时提供 oplocks、`setgid`、LXSS 权限透传与注册表 `Mappings`/`GroupMappings`，且 `src/tests` 拥有覆盖原生 NT API 语义的测试套件。

---

## 五、深度对比矩阵

### 5.1 架构、部署与 Windows 生态集成

| 对比维度 | `btrfs-win`（`v0.3.5` Release + `main` `7f1cb93` 未发布） | `WinBtrfs`（`v1.10` / `2eee38d`） |
| --- | --- | --- |
| **执行架构** | 用户态独立单文件进程（Go / C# NativeAOT / Zig）+ **WinFsp 2.2** 桥接；三引擎可按需互换。 | Windows 原生内核 FSD（`btrfs.sys`），直连卷设备、Cache Manager、Fast I/O 与 PnP。 |
| **驱动安装与安全策略** | 正常读写**无自研内核驱动**，但**依赖安装 WinFsp 2.2**（含 WinFsp 自身已签名内核驱动）；单文件引擎与镜像本身便携，不等于“零管理员安装”。 | 官方发行包为签名 INF 内核驱动；能否顺利加载仍取决于目标主机的 Secure Boot、Windows Driver Policy、HVCI/内存完整性与企业应用管控（已有 `v1.10` 在部分 Win11 策略下被 Code Integrity 阻断的报告，如 [#833](https://github.com/maharmstone/btrfs/issues/833)，不代表所有 Win11 均失败）。 |
| **故障隔离** | 引擎崩溃通常仅影响对应用户态进程与该挂载点（未持久化数据仍可能丢失，不承诺绝对零蓝屏）。 | 内核态缺陷可能直接导致整机蓝屏或挂起（社区近期亦有相关缺陷报告，详见第八节）。 |
| **物理盘与系统引导** | 支持 Raw 设备/镜像、MBR/GPT 分区切片（`-part`）、Windows SCSI ZBC 透传（`main`）与按 FSID 扫描多盘成员（`-scan-dir`）；**无原生 PnP 自动枚举，不支持 Windows 系统引导**。 | 原生通过 PnP 发现物理 Btrfs 分区及无分区卷（v1.10 起不再对可移动设备提供 RAID；Linux MD RAID 底层需配合 WinMD）；可搭配实验性 Quibble 尝试系统引导。 |
| **VHDX 镜像容器** | **原生 `[MS-VHDX]` 1.0 支持**：直接创建/挂载动态 `.vhdx` 与差分 `.avhdx`、父链解析、BAT 日志回放/写日志、离线 `vhdx resize`（`main`）与离线 `compact`。 | 可配合 Windows 外部虚拟磁盘挂载呈现块设备后再由驱动识别，但**本身不内置** VHDX 容器创建、父链管理、BAT 日志、扩容或收缩工具。 |
| **管理界面、服务拉起与桌面集成** | 统一 CLI + Go/C# REST API v1 + React 19 + Caddy 本地 Web 控制面 + 原子 JSON 指标/JSONL 事件流 +（`main`）`WinFsp.Launcher` 声明式 v1 JSON 清单（`launcher validate\|export-reg\|register\|unregister\|status\|run`）。**不含 Explorer 右键菜单与 `.vhdx` 桌面关联。** | Explorer Shell 扩展（`shellbtrfs.dll` 属性页与右键菜单）+ 注册表全局/按卷配置；部分操作可用 `rundll32` 触发（但 README 注明无法返回错误码）。 |
| **在线热升级 / 切引擎** | **支持**：受控保句柄同引擎热升级与三语言跨引擎接管（`v0.3.5` 实测 10–22 ms 停顿，失败自动回滚）。 | 无等效保句柄驱动热切换机制，更新驱动需按内核驱动升级流程处理。 |
| **ACL / SID / POSIX 权限** | `-acl` 显式开启后读写 `security.NTACL`（默认关闭）；（`main`）默认关闭的**零注册表**配置文件驱动 `-uid`/`-gid`/`-uid-map`（JSON/TOML v1）双向 Windows SID ↔ Linux UID/GID 映射（保持 `-acl` 优先级与损坏 NTACL fail-closed）。 | 原生支持 `security.NTACL`、Windows 注册表 `Mappings`/`GroupMappings` 的 SID↔UID/GID 映射、`setgid` 与 LXSS 权限透传。 |
| **ADS / 大小写 / 重解析点** | 默认启用 ADS 存储于 `user.ads.<stream>`，（`main`）新增 WinBtrfs 兼容 `-ads-layout winbtrfs`（`user.<stream>`，严格保护保留键，NT EA 存于 `user.EA`）与离线 `ads inspect\|migrate`；支持整卷 `-case-sensitive` 与（`main`）WinBtrfs 兼容目录级 `user.casesensitive="1"`（通过 `case-sensitive` CLI / 控制管道 / 自定义 IOCTL 操作，WinFsp 2.2 尚未分发 NT 信息类 71 故 `fsutil` 返回 Error 144）；支持符号链接、junction、EA、`user.DOSATTRIB`。 | ADS 底层存储为 `user.<stream>`（如 `user.Zone.Identifier`）；原生内核 Windows 10 **目录级** `FileCaseSensitiveInformation`（直接兼容 `fsutil`）、oplocks、符号链接及其他重解析点与 NT EA。 |

### 5.2 Btrfs 磁盘格式、Linux 6.x 特性与维护能力

> 说明：“支持”表示经源码核验存在明确实现与入口，不代表覆盖该特性在 Linux 上的一切极端布局或未发布扩展。标注 **`（main）`** 的能力已在当前 `main`（`7f1cb93`，未发布）落地，不包含在 `v0.3.5` 预编译 Release 产物中。

| Btrfs 特性 / 维护能力 | `btrfs-win`（用户态三引擎） | `WinBtrfs`（`v1.10`） |
| --- | --- | --- |
| **校验和算法** | CRC32C / XXHASH64 / SHA-256 / BLAKE2b-256（`NODATASUM` 文件除外） | 同 4 种算法 |
| **透明压缩** | zlib / LZO / Zstd，内置 4 KiB 熵微探测（高熵不可压缩块 100% 跳过）+ **`（main）` 压缩内联 extent 写入**（`zstd`/`zlib`/`lzo`，满足 `sectorsize`/`maxInlineSize` 且严格缩小） | zlib / LZO / Zstd（`v1.10` 新增压缩 inline extents 写入） |
| **子卷、快照与 Reflink** | 读写/只读快照、默认子卷管理、共享 extents 克隆与 Windows 重复 extents ioctl 路径 | 完整支持子卷/快照/Reflink 与 Explorer 操作流（`v1.10` 修复写入快照及 32 位 duplicate extents 问题） |
| **基础与镜像 RAID + 多盘运维闭环** | 支持格式化、读写、镜像自愈与 balance 转换；**`（main）`** 新增 `-degraded`（默认强制只读）/ `-degraded-rw`（全 chunk 满足冗余才允许）、**离线** `resize`、`vhdx resize`、`device add` 与 `device remove`（含 `device remove missing`）。**在线增删盘与在线扩缩容留待后续演进。** | 支持上述布局，并支持降级挂载、已挂载卷**在线**设备增删与**在线**卷扩缩容 |
| **奇偶校验 RAID5 / RAID6** | **`（main）` 完整支持读写、降级恢复、balance、device add/remove、resize、discard、`check -data` 与在线/离线 `scrub -repair`**（`GF(2^8)` `0x11D`、64-bit SWAR P/Q、Full Stripe 旋转 + 受控 RMW；与 `RAID_STRIPE_TREE` 和 `zoned` fail-closed 互斥；需注意传统 Btrfs RAID5/6 的 write-hole 运维注意点）。*`v0.3.5` Release 二进制尚不支持。* | **支持读写与 scrub**（接入前仍应注意传统 Btrfs parity RAID write-hole 运维风险） |
| **`RAID_STRIPE_TREE`** | **支持**（Linux 6.18 无头 `RAID_STRIPE_KEY`；早期 8 字节头布局读兼容并限写；适用于符合条件的纯数据条带；与 RAID5/6 互斥） | **挂载拒绝**（`btrfs.h` 有常量但未加入 `INCOMPAT_SUPPORTED`） |
| **`free-space-tree v2`、`block-group-tree`、`no-holes`、`skinny-metadata`、`metadata_uuid`** | 全部支持读写并纳入测试覆盖（兼顾经典布局） | 全部支持（`v1.9` 起支持 `block-group-tree`，`v1.10` 新增 free-space bitmap 写入） |
| **配额（qgroup / `squota`）** | 支持 **Simple Quota（`squota`）** `0/<subvolume>` 计量与限额；**不支持**传统层级 qgroup（Go 显式拒绝 `QuotaEnable(false)`） | **不支持**（README 列为 TODO；`SIMPLE_QUOTA` 未在允许列表中，带该标志的卷直接拒绝挂载） |
| **`send` / `receive`** | **v1 与 v2**（完整/增量/clone/压缩 `ENCODED_WRITE`，显式拒绝加密 `ENCODED_WRITE`） | **仅 v1**（`send.cpp` 写死 version 1，`recv.cpp` 拒绝大于 1 的流） |
| **`fs-verity`** | **支持常规文件 SHA-256 + 4 KiB Merkle 树**启用、只读锁定、measure 与读校验 | 接受 `COMPAT_RO_VERITY` 位不直接拒载，但 README 仍将完整 `fs-verity` 列为 TODO，未见完整 hash tree 启用/验证能力 |
| **已挂载卷在线 `scrub` / `balance` / `discard`** | **`（main）` 支持对已挂载卷在线执行**：Go/C#/Zig 控制管道 RPC（`MAINT_START`/`MAINT_STATUS`/`MAINT_CANCEL`）、CLI（`-mount`/`-control-pipe`/`-status`/`-cancel`/`-async`）、WinFsp `cbControl`（`FSCTL_BTRFS_*`、`FSCTL_FILE_LEVEL_TRIM` 与 WinFsp 可转发 `IOCTL_BTRFS_*`，对只读挂载/句柄 fail-closed）以及 Web 控制面自动路由（实时进度与取消，不再返 `409 VOLUME_MOUNTED`；同时兼容离线 CLI）。*`v0.3.5` 二进制仅支持 `mount -discard` 在线，其余需先卸载。* | **支持对已挂载卷在线执行** `scrub`、`balance`（可续跑 Linux 发起的 balance）与 TRIM/discard，并具备 Shell / FSCTL 管理入口 |
| **格式化与离线检查修复** | 原生 `mkfs` + **纯 Windows 离线深度 `check [-repair] -data`**（结构、引用、数据/奇偶校验和与 Zoned 写指针核对及受限修复，非 `btrfs-progs` 全部取证工具的替代品） | `mkbtrfs.exe` / `ubtrfs.dll`；但 `ubtrfs.dll` 的 **`ChkdskEx` 为空桩（stub）**，即使返回成功也不执行磁盘修复，离线体检需回 Linux |
| **非空 Linux tree log 处理** | **正常挂载默认保守**：`Open`/`mount` 保留日志并强制只读保护。**`（main）`** 新增高风险离线救援命令 `rescue zero-log`，强制同时传入 `-confirm` 与 `-i-understand-data-loss` 二次确认（支持 `-dry-run`、单/多盘与损坏 `log_root` 恢复）。 | `mount_vol` 存在清零非空内存 `log_root` 的分支，README 将完整事务日志回放列为 TODO |
| **Host-Managed SMR / Zoned Btrfs（`INCOMPAT_ZONED`）** | **`（main）` 已落地**：双 Zone 环形超级块日志、1:1 `zone_size` 块组、独立双 Zone `METADATA|DUP`、严格 `alloc_offset == wp`、空块组 `ResetZone` 回收、严格虚拟 HM-SMR（`mkfs -zoned-emu`、`inspect -zones`）与 Windows SCSI ZBC 透传（`IOCTL_SCSI_PASS_THROUGH_DIRECT`）。已通过三引擎单测、WinFsp 3×3 `check -data`（9/9）与 WSL2 Linux 6.18 混合拓扑 `btrfs --param zone-size=16M check`（3/3 0 错误）；**实体 HM-SMR 真机 ZBC I/O 与 Linux 原生内核 Zoned 挂载列为路线图待验证项**。*不含于 `v0.3.5`。* | **不支持**（`INCOMPAT_ZONED` 不在 `v1.10` `INCOMPAT_SUPPORTED` 中） |
| **`extent-tree-v2`** | 均未实现；遇到未知 `incompat` 拒载，未知 `compat_ro` 通常转只读 | 不在 `v1.10` `INCOMPAT_SUPPORTED`；同样对未知 `incompat` 拒载、未知 `compat_ro` 转只读 |

---

## 六、双驱动互操作与迁移注意事项

如果同一份 Btrfs 卷或备份流需要在 `btrfs-win`、`WinBtrfs` 与 Linux 之间流转，请提前留意以下 4 条边界：

1. **NTFS 备用数据流（ADS）编码与兼容布局**：`btrfs-win` 默认将 ADS 写入 `user.ads.<stream>`（与常规 Linux `user.*` xattr 隔离），而 WinBtrfs 写入 `user.<stream>`（例如 `user.Zone.Identifier`）。在 `main` 上与 WinBtrfs 共享卷时，可启用 `-ads-layout winbtrfs`（以 `user.<stream>` 存取 ADS、将 NT EA 独立打包至 `user.EA` 并严格保护 `user.DOSATTRIB`/`user.EA`/`user.reparse`/`user.casesensitive` 四个保留键）；已有卷可通过离线 `ads inspect` 与 `ads migrate -to winbtrfs|default [-dry-run] [-conflict error|skip|overwrite]` 安全盘点与迁移（自动跳过只读快照）。若仍使用 `v0.3.5` Release 产物，双端 ADS 编码不直接互通。
2. **新旧格式特性位兼容边界**：若共享卷需要继续被 WinBtrfs v1.10 打开，格式化或运维时**不要启用 `RAID_STRIPE_TREE`、`squota` 或 `INCOMPAT_ZONED`**；反之，`btrfs-win` `main` 现已支持 **RAID5/6**（与 `RAID_STRIPE_TREE` 和 `zoned` 互斥），但 `v0.3.5` Release 二进制仍拒载 `RAID56`。
3. **`send` / `receive` 互通需指定 v1**：与 WinBtrfs 交换增量或全量快照流时，请在 `btrfs-win` 端使用 `-proto 1`，不要发送 v2 压缩流。
4. **Windows 扩展元数据与权限映射差异**：`btrfs-win` 兼容 `user.DOSATTRIB`、可选持久化 `security.NTACL`（`-acl`），并在 `main` 支持 WinBtrfs 兼容的 `user.casesensitive="1"` 以及零注册表配置文件 `-uid-map`。由于 WinBtrfs 将 SID↔UID/GID 映射存在 Windows 注册表（`Mappings`/`GroupMappings`）而非独立配置文件，切换驱动时需按需同步对应映射表，且不应假定所有 NT ACL 继承位或冷门重解析点在三端间完全无损互通。

---

## 七、性能特征、可核验实测与诚实边界

### 1. 先声明边界：`main` 已提供同机对跑套件，但尚无已发表的实测胜负数据

截至 2026-12-11，**仍无已发表的 `btrfs-win` 与 `WinBtrfs` 同硬件、同存储、同校验和与同刷盘口径的同机实测胜负数据**（`main` 新增的自动化对跑套件有待在已安装 `WinBtrfs` 的管理员环境执行后回填）。因此本报告**不宣称 `btrfs-win` 比 WinBtrfs 更快，也不宣称 WinBtrfs 必然全面领先**。从架构机理看：

- `WinBtrfs` 身处内核态，理论上省去 WinFsp 的跨进程/内核-用户态往返，可直接借助 Windows Cache Manager 与 Fast I/O；但实际表现仍受校验和计算、压缩、锁竞争、驱动实现、存储介质与安全过滤驱动影响。
- `btrfs-win` 虽经过 WinFsp 用户态边界，但在顺序大块 I/O、多核 SIMD 校验（BLAKE2b/CRC32C）与 Zstd 透明压缩场景下能保持可观吞吐；其主要架构短板集中在**高频极小文件元数据密集型负载**。

### 2. `btrfs-win` `v0.3.5` 可复现裸机基准摘要

以下数据直接取自 `btrfs-win` 仓库 [`BENCHMARK.zh.md`](../BENCHMARK.zh.md)（测试环境：Windows Server 2025 Build 26100 物理机、Intel Core i9-10900X + KIOXIA 1 TB NVMe、2 GiB 动态 VHDX、BLAKE2b 校验、SSD 档位、Zstd 压缩、Windows Defender 实时保护开启且未新增临时排除；主跑为 `-post-sb-sync on-flush`，与产品默认 `always` 另做同轮 A/B 对比）：

| 工作负载 | Go 1.27.4 | C# NativeAOT | Zig 0.17.1 | 参考语境与说明 |
| --- | ---: | ---: | ---: | --- |
| 256 MiB 不可压缩：同步写 / 无缓冲直读（MiB/s） | 500.5 / **895.8** | 432.2 / 889.6 | **503.0** / 787.2 | 同机裸盘 NTFS 探测：同步写 987.3 / 直读 1,827.6 MiB/s；带全扇区 BLAKE2b + COW + 动态 VHDX 屏障达到裸盘约 44%–51% 写吞吐 |
| 256 MiB 可压缩文本：Zstd 同步写 / 无缓冲直读（MiB/s） | 1,015.7 / **914.8** | **1,081.3** / 899.0 | 984.4 / 769.8 | 结构化 JSON 日志样本实测 32× 压缩比（不可推及任意文件），写吞吐追平甚至超过裸盘未压缩 NTFS |
| 8 线程混合并发：4 写线程总吞吐（MiB/s）/ 4 元数据线程 P99（ms） | **520.2** / 28.81 | 510.4 / 187.91* | 509.0 / **19.57** | *C# 400 轮中有 4 次慢样本出现在线程局部第 10 轮；Zig 全程 0 次超过 40 ms 慢轮次 |
| 2,000 × 2 KiB 小文件创建（文件/秒）/ 1,000 次大小写不敏感 Stat（ms） | 543.4 / 106.7 | **595.5** / **93.2** | 543.3 / 194.9 | 应用总耗时减去 13 个引擎回调累计耗时后的算术残差占 76.4%–88.0%（包含 Windows I/O、Defender、WinFsp IPC、未计回调与延迟关闭等，不能笼统归因为单一上下文切换） |
| 同引擎保句柄热升级 I/O 停顿（ms） | 19.63 | **13.12** | 15.42 | 1 个活跃应用句柄 + 2,007 条引擎追踪句柄移交；三引擎闭环切换（3 活跃应用句柄）为 10.23–21.80 ms |
| 离线全数据校验 `check -data`（ms，392 MiB BLAKE2b） | 422.4–641.2 | **393.4–489.8** | 403.6–474.0 | 覆盖 3×3 跨引擎互检，全部 0 错误 |
| 空闲工作集 / 专用内存（MiB） | 18.2 / 54.2 | 15.4 / **7.2** | **11.4** / 42.4 | 对比内存时，内核驱动还需计入 kernel pool 与系统页缓存，不能只看用户进程私有字节 |

关于耐久性成本：同轮 A/B 实测表明，在本地 NVMe 上，默认的严格逐事务刷盘（`-post-sb-sync always`）在整个 256 MiB 写入中仅增加约 **4.1–4.3 ms** 累计 `post_sb_sync` 耗时，几乎零代价；而在开启 `-vhdx-log` 时，仅**首次分配新动态块**会触发额外 BAT 日志刷盘开销（微基准约 2.06×–6.10×，差分盘可达 11.3×），对已分配块的稳态覆写几乎无额外开销。

### 3. 跨文件系统参照与 `kernel/btrfskm.sys` 原型边界

- **对比原生 Windows 文件系统与 WinFsp 天花板**：在单独的 Hyper-V Windows Server 2025 VM（2 vCPU / 4 GiB）跨文件系统对照中，`btrfs-win` 在 32 MiB 可压缩写入上比 NTFS `compact /c` 快 **2.4–2.7×** 且物理占盘减少 **65%**（2.09 MiB vs 6.00 MiB）；而在 500×1 KiB 小文件创建上，三套引擎（617–762 ops/s）已经与 WinFsp 官方零磁盘零校验纯内存 `memfs`（671.5 ops/s）处于同一水平，明显慢于内核态 ReFS Dev Drive（11,815 ops/s）。这清晰说明：**用户态引擎已逼近 WinFsp 边界，重度小文件本地编译缓存仍应交给 ReFS Dev Drive**。
- **只读内核原型 `kernel/btrfskm.sys` 的准确位置**：`btrfs-win` 仓库包含一套独立的 Windows x64 只读内核 FSD 原型，在 4 vCPU / 8 GiB VM 实验环境下验证了原生内核缓存热读可达同 VM NTFS 的 **104%–105%**（顺序热读 4,832 MiB/s、4 线程并发热读 12,441 MiB/s、4K FastIo 随机读 285.6k IOPS），并实证 Windows Server 2025 `FltMgr` 与 `fsutil devdrv` 可将 `FileSystemName="Btrfs"` 识别为 `Trusted DevDrive`（默认关闭、严格 opt-in）。**必须明确**：该原型仅支持单设备 CRC32C 只读（写入直接返回 `STATUS_MEDIA_WRITE_PROTECTED`），未随 Release 发布，**既不参与正式读写路径，也不能被宣传为微软支持的生产级可写 Btrfs Dev Drive**。

### 4. 可复现的同机对跑基准套件（`tests/benchmarks/Run-WinBtrfsComparison.ps1`，`main`）

当前 `main` 分支已内置一套完整的 PowerShell 同机对跑套件（`tests/benchmarks/Run-WinBtrfsComparison.ps1`，由 `WinBtrfsComparison.psm1` 提供模块逻辑、`Test-WinBtrfsComparison.ps1` 提供单元测试），用于在同一 Windows 宿主机上公平对比 `btrfs-win`（Go、C# NativeAOT、Zig）与 `WinBtrfs`（`btrfs.sys`）。**目前尚无已发表的同机实测胜负数据**，待在已安装 `WinBtrfs` 的管理员环境完成实跑后再将结果回填至本节。

套件内置的关键公平性与安全护栏包括：
- **严格分离两种对比模式（绝不混算平均）**：`raw-partition`（同一宿主虚拟磁盘上的原生 GPT 分区对照：WinBtrfs 原生分区挂载 vs `btrfs-win -part` 原始分区挂载）与 `best-fit`（各自最佳 Windows 部署形态对照：`btrfs-win` 原生动态 VHDX 容器 vs WinBtrfs 原生分区挂载）。
- **只读预检、演练与离线渲染**：支持 `-PreflightOnly`（只读环境就绪检查）、`-DryRun`（打印完整测试矩阵而不改磁盘）、`-RenderOnly -JsonIn ... -MarkdownOut ... -Language zh|en|both`（从既有 JSON 重新生成中英文 Markdown 表格）以及可选 `-IncludeLinuxSafetyCheck`（WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum`）。
- **严守默认安全策略红线**：绝不自动下载或安装任何第三方内核驱动，**默认绝不修改 Windows Defender 排除策略**（可选 `-ExcludeBenchmarkDriveFromDefender` 必须显式传入且要求管理员权限，完整保留既有排除并在 `finally` 中核验清理结果）。
- **统一计时与持久性口径**：统一采用二进制 `MiB/s`（`2^20 B/s`）、计时外预计算期望 SHA-256、Win32 `ReadFile` 隔离缓存/直读计时器、显式 `FlushFileBuffers` 落盘边界（`-PostSbSync always|on-flush`）、多轮重复（`-Iterations` 默认 `3`），以及可选 `-Checksum crc32c|blake2` 与 `-CompressModes none,zstd`。

```powershell
# 只读环境就绪检查（不修改任何磁盘或安全策略）
.\tests\benchmarks\Run-WinBtrfsComparison.ps1 -PreflightOnly

# 演练输出完整测试矩阵（不写入磁盘）
.\tests\benchmarks\Run-WinBtrfsComparison.ps1 -DryRun -Checksum blake2 -CompressModes none,zstd -Iterations 3

# 在已安装 WinBtrfs 的管理员环境运行完整同机对跑并导出双语 Markdown
.\tests\benchmarks\Run-WinBtrfsComparison.ps1 -Modes raw-partition,best-fit -Targets winbtrfs,go,csharp,zig `
    -Checksum blake2 -CompressModes none,zstd -Iterations 3 -IncludeLinuxSafetyCheck `
    -JsonOut .\winbtrfs_cmp.json -MarkdownOut .\winbtrfs_cmp.md -Language both
```

---

## 八、验证体系、成熟度与社区信号

| 观察维度 | `btrfs-win` | `WinBtrfs` |
| --- | --- | --- |
| **项目年龄与社区规模** | 2026-12-05 创建，最新已发布 Release `v0.3.5`（2026-12-10，54 个基线提交）+ 当前未发布 `main`（`7f1cb93`，后续 9 个功能/文档提交），0 stars / 0 forks；早期高速迭代阶段，尚无与 WinBtrfs 同量级的长期野外生产暴露。 | 2016-02-21 创建，最新 `v1.10`（2026-09-01），约 5,384 次提交，7,966 stars / 316 forks；发版周期通常按年计（`v1.8.2` 2023-01 → `v1.9` 2024-03 → `v1.10` 2026-09）。 |
| **开源许可证** | 截至 `7f1cb93` 仓库顶层**尚未添加 `LICENSE` 文件**（GitHub API 未识别许可证）。 | **LGPL-3.0**（仓库元数据与许可证声明明确）。 |
| **测试与交叉验证体系** | GitHub Actions CI（含 Go race 与最低测试数防线）+ 黑盒契约套件（3×3 `check -data` 与三引擎热切环）+ WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum` 与真实内核挂载回归（覆盖 `send/receive v1/v2`、`squota`、`fs-verity`、多盘 RAID0–6/RST、ADS/分区、压缩内联写、`rescue zero-log` 及混合 Zoned `btrfs --param zone-size=16M check`）。实体 HM-SMR 真机 ZBC I/O 与原生 Linux 内核 Zoned 挂载仍列于路线图待验证项。 | 仓库 [`src/tests`](https://github.com/maharmstone/btrfs/tree/v1.10/src/tests) 内含原生 Windows 文件语义测试（create/rename/delete、mmap、oplocks、ADS、EA、security、reparse、目录大小写）及 GitHub Actions `build.yml`；未见公开的同口径 Linux 6.18 持续差分报告。 |
| **社区问题信号的客观看法** | 历史短、外部用户基数极小，因此 issue 少**不能**直接解读为“比 WinBtrfs 更稳定”。 | 拥有庞大真实装机基数，近期可见少量典型问题报告（如长时写入挂起 [#822](https://github.com/maharmstone/btrfs/issues/822)、驱动策略阻断加载 [#833](https://github.com/maharmstone/btrfs/issues/833)、分区不可见 [#836](https://github.com/maharmstone/btrfs/issues/836)、蓝屏报告 [#835](https://github.com/maharmstone/btrfs/issues/835)、含 `Zone.Identifier` 时删除挂起/崩溃 [#841](https://github.com/maharmstone/btrfs/issues/841)）；抽样 issue 体现的是广泛真实环境下的边界挑战，并非全量故障率指标。 |

---

## 九、总结

- **选择 `btrfs-win`**，如果你看重的是 **Windows 上的现代用户态 Btrfs 数据容器与自动化体验**：无需重分物理盘、无需安装自研内核读写驱动，直接以动态/差分 VHDX 配合宿主 BitLocker 运行 Linux 6.18 兼容的现代 Btrfs（`RAID_STRIPE_TREE`、`squota`、`send/receive v2`、`fs-verity`、纯 Windows 离线 `check -repair`，以及 `main` 新增的完整 RAID5/6、Zoned/HM-SMR、活卷在线 `scrub`/`balance`/`discard`、WinBtrfs 兼容 ADS 布局、零注册表 `-uid-map` 与 `WinFsp.Launcher`），并获得三语言交叉验证、可脚本化可观测性与毫秒级保句柄热升级。
- **选择 `WinBtrfs`**，如果你看重的是 **Windows 系统级原生卷集成与十年 LGPL-3.0 社区生态**：即插即用 PnP 物理 Btrfs 分区发现、资源管理器 `shellbtrfs.dll` 属性页与右键菜单、已挂载卷**在线**设备增删与**在线**扩缩容、原生 `fsutil` 目录大小写敏感与 oplocks，或通过 Quibble 探索实验性 Btrfs 系统引导。
- **两者共同的边界**：在高频创建海量极小文件的本地编译缓存场景，**ReFS Dev Drive** 依然是最直接的原生选择；跨工具共享 Btrfs 卷时，务必提前核对特性位、ADS 布局（`main` 可用 `-ads-layout winbtrfs`）、SID↔UID 映射与 `send` 协议版本（`-proto 1`）。

---

## 参考证据索引

- **`btrfs-win`**：[v0.3.5 Release](https://github.com/puxu-msft/btrfs-win/releases/tag/v0.3.5) · [README](../README.zh.md) · [BENCHMARK.zh.md](../BENCHMARK.zh.md) · 特性位掩码 [`go/pkg/btrfs/constants.go`](../go/pkg/btrfs/constants.go) · 在线维护 [`go/pkg/btrfs/maintenance.go`](../go/pkg/btrfs/maintenance.go)、[`go/pkg/winfsp/winbtrfs_ioctl.go`](../go/pkg/winfsp/winbtrfs_ioctl.go)、[`go/pkg/webui/handlers.go`](../go/pkg/webui/handlers.go) · 多盘运维闭环 [`go/pkg/btrfs/lifecycle.go`](../go/pkg/btrfs/lifecycle.go)、[`go/pkg/vhdx/resize.go`](../go/pkg/vhdx/resize.go) · ADS 与 Launcher [`go/pkg/btrfs/ads.go`](../go/pkg/btrfs/ads.go)、[`go/pkg/launcher/manifest.go`](../go/pkg/launcher/manifest.go) · SID/UID 映射与目录大小写 [`go/pkg/winfsp/uid_map.go`](../go/pkg/winfsp/uid_map.go)、[`go/pkg/btrfs/case_sensitive.go`](../go/pkg/btrfs/case_sensitive.go) · 压缩内联与救援 [`go/pkg/btrfs/write.go`](../go/pkg/btrfs/write.go)、[`go/pkg/btrfs/rescue.go`](../go/pkg/btrfs/rescue.go) · RAID5/6 [`go/pkg/btrfs/raid56.go`](../go/pkg/btrfs/raid56.go) · Zoned 与 SCSI ZBC [`go/pkg/btrfs/zoned.go`](../go/pkg/btrfs/zoned.go)、[`go/pkg/blockdev/zbc_codec.go`](../go/pkg/blockdev/zbc_codec.go) · 同机对跑套件 [`tests/benchmarks/Run-WinBtrfsComparison.ps1`](../tests/benchmarks/Run-WinBtrfsComparison.ps1) · 只读内核原型 [`kernel/btrfs_engine.c`](../kernel/btrfs_engine.c) · 契约测试套件 [`tests/contract/Run-ContractSuite.ps1`](../tests/contract/Run-ContractSuite.ps1)
- **`WinBtrfs`（`maharmstone/btrfs`）**：[v1.10 Release](https://github.com/maharmstone/btrfs/releases/tag/v1.10) · [README (v1.10)](https://github.com/maharmstone/btrfs/blob/v1.10/README.md) · [默认分支差异 `v1.10...2eee38d`](https://github.com/maharmstone/btrfs/compare/v1.10...2eee38d5dd656daf19c64f04461edbadcae51d7d) · [特性掩码与挂载拒绝逻辑 `btrfs.c`](https://github.com/maharmstone/btrfs/blob/v1.10/src/btrfs.c#L4633-L4665) · [send v1 `send.cpp`](https://github.com/maharmstone/btrfs/blob/v1.10/src/shellext/send.cpp#L125-L135) · [recv v1 `recv.cpp`](https://github.com/maharmstone/btrfs/blob/v1.10/src/shellext/recv.cpp#L1160-L1174) · [`ChkdskEx` 空实现 `ubtrfs.c`](https://github.com/maharmstone/btrfs/blob/v1.10/src/ubtrfs/ubtrfs.c#L233-L245) · [原生测试目录 `src/tests`](https://github.com/maharmstone/btrfs/tree/v1.10/src/tests) · [WinFsp 2.2](https://github.com/winfsp/winfsp/releases/tag/v2.2)
