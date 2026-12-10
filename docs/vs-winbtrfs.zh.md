[English](vs-winbtrfs.md) · **简体中文** | [概览](../README.zh.md) · [使用与运维指南](user-guide.zh.md) · [架构与验证](architecture.zh.md) · **与 WinBtrfs 对比** · [性能基准](../BENCHMARK.zh.md)

# Windows 上的两种 Btrfs：`btrfs-win` 与 `WinBtrfs`（`maharmstone/btrfs`）客观技术对比报告

> **基准版本与调研口径**：本报告基于 2026-12-11 的双边源码、Release 资产与公开仓库记录整理，对比对象为 [`puxu-msft/btrfs-win`](https://github.com/puxu-msft/btrfs-win)（最新 Release `v0.3.5`，本地工作树 `01bbaf0`）与 [`maharmstone/btrfs`](https://github.com/maharmstone/btrfs)（WinBtrfs，最新 Release `v1.10`，默认分支 `2eee38d`）。除非特别注明，文中 `btrfs-win` 指基于 WinFsp 2.2 的 Go / C# NativeAOT / Zig 用户态读写引擎；`kernel/btrfskm.sys` 单独标为只读内核原型。本报告不虚构未经实测的跨项目跑分，所有结论均可回溯至具体源码或自动化测试记录。

---

## 一、导语：两条互补的工程路线

在 Windows 上运行 Btrfs，目前存在两条差异鲜明的技术路线：

- **`WinBtrfs`（`maharmstone/btrfs`）** 是拥有十年积累的原生 Windows 内核文件系统驱动（`btrfs.sys`），直接接入 Windows 存储栈、Cache Manager、PnP 设备发现与资源管理器 Shell 属性页，目标是让 Btrfs 物理分区像 NTFS 一样原生融入 Windows 系统。
- **`btrfs-win`（`puxu-msft/btrfs-win`）** 则是面向现代工作流重新设计的用户态多引擎实现（Go 1.27.4、C# .NET 11 NativeAOT、Zig 0.17.1），通过成熟签名的 **WinFsp 2.2** 向上提供读写文件系统，向下原生读写动态/差分 `[MS-VHDX]` 容器与 MBR/GPT 原始分区。它聚焦于**无自研读写内核驱动的风险隔离、现代 Linux 6.x Btrfs 特性前沿覆盖、受控保句柄在线热升级，以及三语言交叉验证的磁盘格式可靠性**。

两者并非简单的“新旧替代”关系，而是分别瞄准了不同的工程权衡。理解各自的设计边界，是做出正确选型的关键。

```mermaid
flowchart LR
    subgraph BW["btrfs-win（用户态多引擎路线）"]
        direction TB
        App1["Windows 应用 / 资源管理器"] --> WinFsp["WinFsp 2.2 已签名内核驱动"]
        WinFsp <--> Engine["用户态引擎 Go / C# / Zig\n（支持保句柄热切与跨引擎接管）"]
        Web["React + Caddy 本地控制面\nREST API v1 / 指标日志"] -.管理.-> Engine
        Engine --> Store1["原生动态/差分 VHDX（可叠加宿主 BitLocker）\n或 Raw 分区 / 多盘 RAID"]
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
| 在 Windows 上创建可移植、可文件级备份的 Btrfs 数据卷，装入动态/差分 VHDX 并复用宿主 BitLocker | **`btrfs-win`** | 原生 `[MS-VHDX]` 1.0 支持（含父链、BAT 写日志与 `vhdx compact`），无需重分物理盘；拷贝运行中的镜像不等于一致快照，差分盘需连同父链一起保护。 |
| 希望避免引入第三方自研内核文件系统驱动、降低驱动策略/蓝屏风险，并支持命令行/API/Web 自动化编排 | **`btrfs-win`** | Btrfs 解析、校验、压缩与 COW 全部运行在用户态，读写路径无自研内核代码（挂载仍需安装 WinFsp 2.2）；内置指标快照、事件流与受控保句柄热升级。 |
| 需要与 Linux 6.x 前沿卷格式互通（`RAID_STRIPE_TREE`、`squota`、`send/receive v2`、SHA-256 `fs-verity`）或纯 Windows 离线校验修复 | **`btrfs-win`（或 Linux）** | WinBtrfs v1.10 挂载时直接拒绝 `RAID_STRIPE_TREE` 和 `SIMPLE_QUOTA`，仅支持 `send/receive v1`，完整 `fs-verity` 仍在 TODO，`ubtrfs.dll` 的 `ChkdskEx` 为空实现。 |
| 插入 Linux 物理硬盘后希望 Windows 自动识别分区、通过资源管理器属性页管理子卷/快照，或在已挂载卷上直接执行在线维护 | **`WinBtrfs`** | 系统级 PnP 设备发现、成熟的 `shellbtrfs.dll` 图形化集成，以及已挂载卷在线 `scrub` / `balance` / 设备增删 / 扩缩容路径更完整；部署前建议按目标 Windows 安全策略先行试装。 |
| 访问既有 Btrfs 奇偶校验阵列（RAID5 / RAID6） | **优先 Linux；需 Windows 时评估 `WinBtrfs`** | `btrfs-win` 明确不支持 `RAID56`（含只读兜底）；WinBtrfs 提供 parity RAID 读写与 scrub 实现，接入生产阵列前仍应保留备份并先做只读验证。 |
| Windows 系统启动盘，或高频创建数万个极小文件的本地编译构建缓存 | **常规留用 NTFS / ReFS Dev Drive** | 若专门研究从 Btrfs 启动 Windows，可关注 WinBtrfs + 实验性 Quibble；`btrfs-win` 不提供系统引导或生产级可写 Dev Drive，高频小文件受用户态跨界开销制约。 |

---

## 三、为什么选择 `btrfs-win`：五大核心差异化价值

### 1. 用户态隔离 + 原生 VHDX 容器与宿主 BitLocker 协同

对于大量 Windows 开发者和跨平台用户而言，为体验 Btrfs 而重新划分物理磁盘、或在受管设备上安装第三方内核文件系统驱动，往往是最大的心理与合规门槛。`btrfs-win` 把整个 Btrfs 引擎（B-tree 解析、校验和、透明压缩、COW 事务）放在用户态进程中运行，仅借助已长期签名发布的 **WinFsp 2.2** 完成与 Windows I/O 管理器的桥接。引擎异常通常局限在当前进程与挂载实例内，不会像自研内核驱动缺陷那样直接波及整机内核（当然，用户态隔离不能承诺绝对零蓝屏或断电时未刷盘数据不丢失）。

更贴合 Windows 日常工作流的是三套引擎对 **`[MS-VHDX]` 1.0** 的原生支持：一条 `mkfs -vhdx` 命令即可在现有 NTFS/BitLocker 卷上生成按需增长的动态 `.vhdx` 或差分 `.avhdx`，无需 Hyper-V 管理工具或磁盘管理介入，还支持 BAT 写日志保护与离线 `vhdx compact` 物理收缩。容器文件放置在已开启 BitLocker 的宿主盘上时，可自然继承宿主卷的静态加密保护（注：这属于宿主层静态加密，而非 Btrfs 内建加密，且不保护已解锁主机上的明文访问或拷出到未加密介质后的文件）。

### 2. 紧跟现代 Linux 6.x Btrfs 生态，且自带纯 Windows 离线体检修复

Linux 6.x 近年来陆续引入并普及了多项关键特性，但既有 Windows 方案尚未跟上。`btrfs-win` 在源码层面对现代格式做了系统性覆盖：

- **`RAID_STRIPE_TREE`**：支持 Linux 6.18 无头 `RAID_STRIPE_KEY` 布局（同时对早期实验性 8 字节头布局保持只读兼容并限制写入）；
- **Simple Quota（`squota`）**：支持 `0/<subvolume>` 计数与限额管理；
- **`send` / `receive` v1 与 v2**：支持完整流、增量流、clone 与压缩 `ENCODED_WRITE` 路径（加密 `ENCODED_WRITE` 按规范显式拒绝）；
- **`fs-verity`**：支持常规文件的 SHA-256 + 4 KiB Merkle 树生成、只读锁定、digest 计量与读取校验，并与 Linux 测试交叉核对布局；
- **纯 Windows 离线深度 `check [-repair] -data`**：无需切回 Linux 即可在 Windows 上对超级块镜像、chunk/设备映射、全 B-tree 结构与副本、extent/块组、free space tree、CSUM 与全量数据扇区及各子卷 FS 元数据执行核对与受限原地修复（修复前仍建议先备份并卸载）。

### 3. 受控保句柄在线热升级与跨语言引擎切换

这是用户态架构赋予 `btrfs-win` 的一项独特能力。`btrfs-win` 通过自定义 WinFsp `OVERLAPPED` 分发器，在执行 `upgrade` 命令时先预热新进程，短暂排空进行中的请求，再把内核 `VolumeHandle`、`MountHandle` 及进程内追踪的打开句柄状态经命名管道完整移交给新进程，并在接管异常时自动回滚回旧进程。

这意味着升级引擎二进制、在线切换调优档位（`-profile`）、调整超级块刷盘策略（`-post-sb-sync`）或压缩参数，甚至在 **Go、C# NativeAOT、Zig 三种语言引擎之间无缝接管同一个已挂载盘符**，都不需要卸载驱动器或关闭应用程序已打开的文件句柄。`v0.3.5` 实测显示：在持有 1 个活跃应用文件句柄并移交 2,007 条引擎追踪句柄记录时，同引擎 I/O 停顿为 **13.12–19.63 ms**；三引擎闭环切换（`csharp -> go -> zig -> csharp`，持有 3 个活跃应用句柄）单跳停顿为 **10.23–21.80 ms**，且附带 `-simulate-fail` 自动回滚验证。

### 4. 三套独立语言引擎互为参照，配合 Linux 6.18 真内核回归

文件系统的最大信任成本在于静默格式缺陷。`btrfs-win` 没有把正确性押注在单一实现自证上，而是维护了 **Go 1.27.4、C# .NET 11 NativeAOT、Zig 0.17.1** 三套共享磁盘格式与 CLI 契约的独立引擎，并按用途提供清晰分工：

| 引擎（`v0.3.5` `windows-amd64`） | 体积 | 突出特点 | 典型适用偏好 |
| --- | ---: | --- | --- |
| **Go** (`btrfs-win-go.exe`) | 10.17 MiB | 零 CGO 构建简单、无缓冲直读最快（895.8–914.8 MiB/s）、4 线程并发写最高（520.2 MiB/s）、内置 REST API 控制面 | 默认通用主力，兼顾直读吞吐与 Web 管理 |
| **C# NativeAOT** (`btrfs-win-csharp.exe`) | 9.33 MiB | Zstd 同步写最快（1,081.3 MiB/s）、小文件与大小写不敏感 Stat 最快、同引擎热切最快（13.12 ms）、空闲专用内存最低（7.2 MiB）、内置 REST API 控制面 | 重度 Zstd 压缩写入、低闲置私有内存或偏爱 .NET 生态 |
| **Zig** (`btrfs-win-zig.exe`) | **4.20 MiB** | 体积最小（`arm64` 仅 3.45 MiB）、空闲/峰值/压测后工作集最低（11.4 / 303.1 / 235.7 MiB）、不可压缩同步写最快（503.0 MiB/s）、并发元数据零慢轮次（P99 19.57 ms） | 追求极致轻量分发、低内存占用与低尾延迟 |

每次验收不仅对三套引擎互做 **3×3 跨引擎 `check -data` 交叉体检**，还会把写入后的镜像交给 **WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum`** 与真实 Linux 内核挂载做外部裁判。需要客观说明的是，共享规格与测试套件能有效暴露单实现误写，但不能完全排除三实现共同误读规范的可能，也不等同于经过多年海量生产环境暴露后的零缺陷承诺。

### 5. 显式耐久性分层、可观测性与现代控制面

`btrfs-win` 将持久化策略拆分为清晰可控的两层：Btrfs 层通过 `-post-sb-sync always|on-flush`（默认严格的 `always`）控制超级块提交后的刷盘屏障；VHDX 层通过 `-vhdx-log`（挂载默认关闭、`vhdx compact` 默认开启）控制新块分配时的 BAT 循环日志。配合原子更新的 `metrics.json` 快照、节流 JSONL 事件日志以及 Go/C# REST API v1 + React 19 + Caddy 本地 Web 控制面，运维排查和脚本自动化都比传统手工注册表/弹窗路径更透明（注：Caddy 默认仅绑定本地环回，并非公网或多租户服务）。

---

## 四、尊重事实：`WinBtrfs` 的不可替代优势与成熟积淀

任何试图靠贬低 `maharmstone/btrfs` 来抬高自己的对比都缺乏工程诚意。作为 Windows 社区使用最广泛的开源 Btrfs 驱动，WinBtrfs（`v1.10`）在以下领域拥有非常扎实的领先优势：

1. **十年社区沉淀与全架构分发**：自 2016 年创立以来积累了约 7,966 stars、316 forks、超过 5,300 次提交，采用清晰的 **LGPL-3.0** 许可证，官方发布覆盖 `x86 / amd64 / arm / aarch64` 四种架构以及调试符号，并已融入 Chocolatey、Scoop 与 ReactOS 生态。
2. **无缝的 Windows 原生卷体验**：`btrfs.sys` 运行在 Windows 内核文件系统层，可直接自动发现 Windows 原生磁盘管理通常忽略的物理 Btrfs 分区和无分区卷，无缝接入 Windows Cache Manager 与 Fast I/O，无需手工为每块物理盘编写挂载命令。
3. **成熟的桌面图形化集成与实验性系统引导**：自带 `shellbtrfs.dll` 资源管理器扩展，右键属性页即可直观创建子卷/快照、触发 reflink、查看空间分配与管理 scrub/balance；配合 `ubtrfs.dll` 接入 Windows 格式化流程；对有探索意愿的高级用户，作者还维护了实验性 UEFI 引导器 [Quibble](https://github.com/maharmstone/quibble) 以实现从 Btrfs 引导 Windows。
4. **已挂载卷在线维护与传统 RAID5/6**：WinBtrfs 支持对正在挂载中的卷直接执行在线 `scrub`、`balance`（包括续跑 Linux 发起的 balance）与 TRIM/discard，支持设备增删、卷扩缩容、降级挂载，并且实现了 **RAID5/6 奇偶校验读写与 scrub**。
5. **更深入的 Windows 安全与 POSIX 权限桥接**：内置基于注册表 `Mappings` / `GroupMappings` 的 Windows SID 与 Linux UID/GID 映射、setgid、LXSS 权限透传、Windows 10 目录级大小写敏感标志及 oplocks，且 `src/tests` 拥有覆盖 NT 文件语义（mmap、oplocks、ADS、EA、安全描述符、重解析点等）的原生 API 测试套件。

---

## 五、深度对比矩阵

### 5.1 架构、部署与 Windows 生态集成

| 对比维度 | `btrfs-win`（`v0.3.5` / `01bbaf0`） | `WinBtrfs`（`v1.10` / `2eee38d`） |
| --- | --- | --- |
| **执行架构** | 用户态独立单文件进程（Go / C# NativeAOT / Zig）+ **WinFsp 2.2** 桥接；三引擎可按需互换。 | Windows 原生内核 FSD（`btrfs.sys`），直连卷设备、Cache Manager、Fast I/O 与 PnP。 |
| **驱动安装与安全策略** | 正常读写**无自研内核驱动**，但**依赖安装 WinFsp 2.2**（含 WinFsp 自身已签名内核驱动）；单文件引擎与镜像本身便携，不等于“零管理员安装”。 | 官方发行包为签名 INF 内核驱动；能否顺利加载仍取决于目标主机的 Secure Boot、Windows Driver Policy、HVCI/内存完整性与企业应用管控（已有 `v1.10` 在部分 Win11 策略下被 Code Integrity 阻断的报告，如 [#833](https://github.com/maharmstone/btrfs/issues/833)，不代表所有 Win11 均失败）。 |
| **故障隔离** | 引擎崩溃通常仅影响对应用户态进程与该挂载点（未持久化数据仍可能丢失，不承诺绝对零蓝屏）。 | 内核态缺陷可能直接导致整机蓝屏或挂起（社区近期亦有相关缺陷报告，详见第八节）。 |
| **物理盘与系统引导** | 支持 Raw 设备/镜像、MBR/GPT 分区切片（`-part`）与按 FSID 扫描多盘成员；**无原生 PnP 自动枚举，不支持 Windows 系统引导**。 | 原生发现物理 Btrfs 分区及无分区卷（v1.10 起不再对可移动设备提供 RAID；Linux MD RAID 底层需配合 WinMD）；可搭配实验性 Quibble 尝试系统引导。 |
| **VHDX 镜像容器** | **原生 `[MS-VHDX]` 1.0 支持**：直接创建/挂载动态 `.vhdx` 与差分 `.avhdx`、父链解析、BAT 日志回放/写日志与离线 `compact`。 | 可配合 Windows 外部虚拟磁盘挂载呈现块设备后再由驱动识别，但**本身不内置** VHDX 容器创建、父链管理、BAT 日志或收缩工具。 |
| **管理界面与自动化** | 统一 CLI + Go/C# REST API v1 + React 19 + Caddy 本地 Web 控制面 + 原子 JSON 指标与 JSONL 事件流。 | Explorer Shell 扩展（`shellbtrfs.dll`）+ 注册表全局/按卷配置；部分操作可用 `rundll32` 触发（但 README 注明无法返回错误码）。 |
| **在线热升级 / 切引擎** | **支持**：受控保句柄同引擎热升级与三语言跨引擎接管（10–22 ms 停顿，失败自动回滚）。 | 无等效保句柄驱动热切换机制，更新驱动需按内核驱动升级流程处理。 |
| **ACL / SID / POSIX 权限** | `-acl` 显式开启后读写 `security.NTACL`（默认关闭），EA 映射 `user.*`；尚无与 WinBtrfs 注册表 `Mappings`/`GroupMappings` 同等级的管理员 SID↔UID 映射机制。 | 原生支持 `security.NTACL`、注册表 `Mappings`/`GroupMappings` 的 SID↔UID/GID 映射、setgid 与 LXSS 权限透传。 |
| **ADS / 大小写 / 重解析点** | 默认启用 ADS，底层存储为 **`user.ads.<name>`**；`-case-sensitive` 为挂载级策略，默认大小写不敏感带目录缓存；支持符号链接、junction、EA、`user.DOSATTRIB`。 | ADS 底层存储为 **`user.<stream>`**（如 `user.Zone.Identifier`）；支持 Windows 10 **目录级**大小写敏感标志、oplocks、符号链接及其他重解析点与 NT EA。 |

### 5.2 Btrfs 磁盘格式、Linux 6.x 特性与维护能力

> 说明：“支持”表示经源码核验存在明确实现与入口，不代表覆盖该特性在 Linux 上的一切极端布局或未发布扩展。

| Btrfs 特性 / 维护能力 | `btrfs-win`（用户态三引擎） | `WinBtrfs`（`v1.10`） |
| --- | --- | --- |
| **校验和算法** | CRC32C / XXHASH64 / SHA-256 / BLAKE2b-256（`NODATASUM` 文件除外） | 同 4 种算法 |
| **透明压缩** | zlib / LZO / Zstd，内置 4 KiB 熵微探测（高熵不可压缩块 100% 跳过） | zlib / LZO / Zstd（`v1.10` 新增压缩 inline extents 写入） |
| **子卷、快照与 Reflink** | 读写/只读快照、默认子卷管理、共享 extents 克隆与 Windows 重复 extents ioctl 路径 | 完整支持子卷/快照/Reflink 与 Explorer 操作流（`v1.10` 修复写入快照及 32 位 duplicate extents 问题） |
| **基础与镜像 RAID（SINGLE / DUP / 0 / 1 / 10 / 1C3 / 1C4）** | 支持格式化、读写、镜像自愈与支持范围内的 balance 转换 | 支持上述布局，并支持降级挂载、设备增删与卷扩缩容 |
| **奇偶校验 RAID5 / RAID6** | **不支持**（`RAID56` 不在受支持 incompat 集合内，无只读兜底） | **支持读写与 scrub**（接入前仍应注意 Btrfs parity RAID 固有运维风险） |
| **`RAID_STRIPE_TREE`** | **支持**（Linux 6.18 无头 `RAID_STRIPE_KEY`；早期 8 字节头布局读兼容并限写；适用于符合条件的纯数据条带） | **挂载拒绝**（`btrfs.h` 有常量但未加入 `INCOMPAT_SUPPORTED`） |
| **`free-space-tree v2`、`block-group-tree`、`no-holes`、`skinny-metadata`、`metadata_uuid`** | 全部支持读写并纳入测试覆盖（兼顾经典布局） | 全部支持（`v1.9` 起支持 `block-group-tree`，`v1.10` 新增 free-space bitmap 写入） |
| **配额（qgroup / `squota`）** | 支持 **Simple Quota（`squota`）** `0/<subvolume>` 计量与限额；**不支持**传统层级 qgroup（Go 显式拒绝 `QuotaEnable(false)`） | **不支持**（README 列为 TODO；`SIMPLE_QUOTA` 未在允许列表中，带该标志的卷直接拒绝挂载） |
| **`send` / `receive`** | **v1 与 v2**（完整/增量/clone/压缩 `ENCODED_WRITE`，显式拒绝加密 `ENCODED_WRITE`） | **仅 v1**（`send.cpp` 写死 version 1，`recv.cpp` 拒绝大于 1 的流） |
| **`fs-verity`** | **支持常规文件 SHA-256 + 4 KiB Merkle 树**启用、只读锁定、measure 与读校验 | 接受 `COMPAT_RO_VERITY` 位不直接拒载，但 README 仍将完整 `fs-verity` 列为 TODO，未见完整 hash tree 启用/验证能力 |
| **`scrub` / `balance` / `discard`** | 核心均已实现（含镜像修复、profile/利用率过滤与 `mount -discard`）；**但并非全部对活卷在线可用**——Web 控制面明确要求 `balance`、显式 `discard` 与 `scrub -repair` **先卸载**，CLI 亦直接打开设备路径 | **支持对已挂载卷在线执行** `scrub`、`balance`（可续跑 Linux 发起的 balance）与 TRIM/discard，并具备 Shell / FSCTL 管理入口 |
| **格式化与离线检查修复** | 原生 `mkfs` + **纯 Windows 离线深度 `check [-repair] -data`**（结构、引用与数据校验和核对及受限修复，非 `btrfs-progs` 全部取证工具的替代品） | `mkbtrfs.exe` / `ubtrfs.dll`；但 `ubtrfs.dll` 的 **`ChkdskEx` 为空桩（stub）**，即使返回成功也不执行磁盘修复，离线体检需回 Linux |
| **非空 Linux tree log 处理** | **保守策略**：不强行丢弃，保留日志并强制只读，提示回 Linux 干净挂载卸载后再读写 | `mount_vol` 存在清零非空内存 `log_root` 的分支，README 将完整事务日志回放列为 TODO |
| **Zoned / `extent-tree-v2`** | 均未实现；遇到未知 `incompat` 拒载，未知 `compat_ro` 通常转只读 | 均不在 `v1.10` `INCOMPAT_SUPPORTED`；同样对未知 `incompat` 拒载、未知 `compat_ro` 转只读 |

---

## 六、双驱动互操作与迁移注意事项

如果同一份 Btrfs 卷或备份流需要在 `btrfs-win`、`WinBtrfs` 与 Linux 之间流转，请务必提前留意以下 4 条硬性边界：

1. **NTFS 备用数据流（ADS）编码不同**：`btrfs-win` 将 ADS 写入 `user.ads.<stream>`，而 WinBtrfs 写入 `user.<stream>`（例如 `user.Zone.Identifier`）。两套工具之间直接切换同一卷时，Mark-of-the-Web 或自定义流不会以相同 ADS 自动呈现，迁移前应针对目标数据单独验证。
2. **新旧格式特性位互斥**：若共享卷需要继续被 WinBtrfs v1.10 打开，格式化或运维时**不要启用 `RAID_STRIPE_TREE` 或 `squota`**；反之，若卷计划由 `btrfs-win` 打开，则**不能使用 RAID5/6**。
3. **`send` / `receive` 互通需指定 v1**：与 WinBtrfs 交换增量或全量快照流时，请在 `btrfs-win` 端使用 `-proto 1`，不要发送 v2 压缩流。
4. **Windows 扩展元数据并非全量无损互通**：尽管 `btrfs-win` 兼容 `user.DOSATTRIB` 并可选持久化 `security.NTACL`，但这不等同于整套 Windows ACL 继承、SID/UID 映射与全部重解析点在三端（Windows/`btrfs-win`/WinBtrfs/Linux）完全无损互通。

---

## 七、性能特征、可核验实测与诚实边界

### 1. 先声明边界：目前没有同机直接对跑的胜负证据

截至 2026-12-11，**尚无 `btrfs-win` 与 `WinBtrfs` 在同一硬件、同一存储介质、同一校验和与持久化刷盘口径下的直接对跑数据**。因此本报告**不宣称 `btrfs-win` 比 WinBtrfs 更快，也不宣称 WinBtrfs 必然全面领先**。从架构机理看：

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

### 4. 若需开展公平的同机对跑

如未来计划发布 `btrfs-win` 与 `WinBtrfs` 的同机性能评测，建议严格控制以下变量：统一硬件与存储介质（分别测“裸分区对裸分区”以及“各自最佳部署形态”）、统一校验和算法与压缩样本（高熵不可压缩 vs 结构化可压缩）、统一 `FlushFileBuffers` 落盘边界与冷/热缓存状态、保持 Windows Defender 与过滤驱动配置一致、多次重复并报告 P50/P99 与 CPU/内存（含 kernel pool），并把多设备故障恢复及与 Linux 交替读写纳入验证，不以单纯吞吐代表数据安全性。

---

## 八、验证体系、成熟度与社区信号

| 观察维度 | `btrfs-win` | `WinBtrfs` |
| --- | --- | --- |
| **项目年龄与社区规模** | 2026-12-05 创建，最新 `v0.3.5`（2026-12-10），54 个基线提交，0 stars / 0 forks；早期高速迭代阶段，尚无与 WinBtrfs 同量级的长期野外生产暴露。 | 2016-02-21 创建，最新 `v1.10`（2026-09-01），约 5,384 次提交，7,966 stars / 316 forks；发版周期通常按年计（`v1.8.2` 2023-01 → `v1.9` 2024-03 → `v1.10` 2026-09）。 |
| **开源许可证** | 截至 `01bbaf0` 仓库顶层**尚未添加 `LICENSE` 文件**（GitHub API 未识别许可证）。 | **LGPL-3.0**（仓库元数据与许可证声明明确）。 |
| **测试与交叉验证体系** | GitHub Actions CI（含 Go race 与最低测试数防线）+ 黑盒契约套件（3×3 `check -data` 与三引擎热切环）+ WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum` 与真实内核挂载回归（含 `send/receive v1/v2`、`squota`、`fs-verity`、多盘 RAID/RST、ADS/分区）。 | 仓库 [`src/tests`](https://github.com/maharmstone/btrfs/tree/v1.10/src/tests) 内含原生 Windows 文件语义测试（create/rename/delete、mmap、oplocks、ADS、EA、security、reparse、目录大小写）及 GitHub Actions `build.yml`；未见公开的同口径 Linux 6.18 持续差分报告。 |
| **社区问题信号的客观看法** | 历史短、外部用户基数极小，因此 issue 少**不能**直接解读为“比 WinBtrfs 更稳定”。 | 拥有庞大真实装机基数，近期可见少量典型问题报告（如长时写入挂起 [#822](https://github.com/maharmstone/btrfs/issues/822)、驱动策略阻断加载 [#833](https://github.com/maharmstone/btrfs/issues/833)、分区不可见 [#836](https://github.com/maharmstone/btrfs/issues/836)、蓝屏报告 [#835](https://github.com/maharmstone/btrfs/issues/835)、含 `Zone.Identifier` 时删除挂起/崩溃 [#841](https://github.com/maharmstone/btrfs/issues/841)）；抽样 issue 体现的是广泛真实环境下的边界挑战，并非全量故障率指标。 |

---

## 九、总结

- **选择 `btrfs-win`**，如果你看重的是 **Windows 上的现代 Btrfs 数据容器体验**：无需重分物理盘、无需安装自研内核读写驱动，直接以动态/差分 VHDX 配合宿主 BitLocker 运行 Linux 6.18 兼容的现代 Btrfs（`RAID_STRIPE_TREE`、`squota`、`send/receive v2`、`fs-verity`、纯 Windows 离线 `check -repair`），并获得三语言交叉验证、可脚本化可观测性与毫秒级保句柄热升级。
- **选择 `WinBtrfs`**，如果你看重的是 **Windows 系统级原生卷集成与长期社区生态**：即插即用发现物理 Btrfs 分区、在资源管理器属性页内直接管理子卷与在线 `scrub`/`balance`、完整的 SID↔UID 映射、既有 RAID5/6 阵列访问，或探索实验性 Btrfs 系统引导。
- **两者共同的边界**：在高频创建海量极小文件的本地编译缓存场景，**ReFS Dev Drive** 依然是最直接的原生选择；跨工具共享 Btrfs 卷时，务必核对特性位、ADS 流差异与 `send` 协议版本。

---

## 参考证据索引

- **`btrfs-win`**：[v0.3.5 Release](https://github.com/puxu-msft/btrfs-win/releases/tag/v0.3.5) · [README](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/README.md) · [BENCHMARK.md](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/BENCHMARK.md) · [特性策略 `features.go`](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/go/pkg/btrfs/features.go) · [RST `rst.go`](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/go/pkg/btrfs/rst.go) · [配额 `quota.go`](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/go/pkg/btrfs/quota.go#L218-L225) · [send/receive `sendrecv.go`](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/go/pkg/btrfs/sendrecv.go) · [fs-verity `BtrfsFileSystem.Verity.cs`](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/csharp/src/BtrfsWin.Core/Btrfs/BtrfsFileSystem.Verity.cs) · [Web 卸载约束 `server.go`](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/go/pkg/webui/server.go#L233-L285) · [只读内核原型 `kernel/btrfs_engine.c`](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/kernel/btrfs_engine.c#L303-L334) · [契约测试套件](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/tests/contract/Run-ContractSuite.ps1)
- **`WinBtrfs`（`maharmstone/btrfs`）**：[v1.10 Release](https://github.com/maharmstone/btrfs/releases/tag/v1.10) · [README (v1.10)](https://github.com/maharmstone/btrfs/blob/v1.10/README.md) · [默认分支差异 `v1.10...2eee38d`](https://github.com/maharmstone/btrfs/compare/v1.10...2eee38d5dd656daf19c64f04461edbadcae51d7d) · [特性掩码与挂载拒绝逻辑 `btrfs.c`](https://github.com/maharmstone/btrfs/blob/v1.10/src/btrfs.c#L4633-L4665) · [send v1 `send.cpp`](https://github.com/maharmstone/btrfs/blob/v1.10/src/shellext/send.cpp#L125-L135) · [recv v1 `recv.cpp`](https://github.com/maharmstone/btrfs/blob/v1.10/src/shellext/recv.cpp#L1160-L1174) · [`ChkdskEx` 空实现 `ubtrfs.c`](https://github.com/maharmstone/btrfs/blob/v1.10/src/ubtrfs/ubtrfs.c#L233-L245) · [原生测试目录 `src/tests`](https://github.com/maharmstone/btrfs/tree/v1.10/src/tests) · [WinFsp 2.2](https://github.com/winfsp/winfsp/releases/tag/v2.2)
