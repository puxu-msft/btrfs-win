[English](architecture.md) · **简体中文** | [概览](../README.zh.md) · [使用与运维指南](user-guide.zh.md) · **架构与验证** · [与 WinBtrfs 对比](vs-winbtrfs.zh.md) · [性能基准](../BENCHMARK.zh.md)

# btrfs-win 架构原理与可靠性验证

本文面向希望深入理解工程设计与质量保障机制的读者，基于当前仓库真实源码说明 `btrfs-win` 的分层架构、保句柄在线热升级的完整交接流程、三语言对齐与编解码/哈希后端取舍、交叉验证体系，以及 `kernel/btrfskm.sys` 只读内核原型的技术边界。

> **版本说明**：本文反映当前 `main` 分支（`7f1cb93`，未发布）的架构实现；标注 **`（main）`** 的子系统为已发布 `v0.3.5` Release 二进制（`01bbaf0`）之后的新增模块。

---

## 1. 整体分层架构

`btrfs-win` 在工程上严格区分通用核心机制（对所有硬件与负载成立）、显式部署调优（`-profile`、`-post-sb-sync`、`-vhdx-log`）以及低开销可观测性（`-metrics-file`、`-event-log`）。

```mermaid
flowchart TB
    App["Windows 应用与资源管理器"] --> WinFsp["已签名 WinFsp 2.2 内核驱动"]
    WinFsp <--> Bridge["用户态 WinFsp 桥接层\n（OVERLAPPED 分发器、cbControl、目录缓存、ADS/UidMap/Launcher）"]
    Bridge <--> Core["Btrfs 用户态核心引擎（Go / C# NativeAOT / Zig）\n（COW 事务、写回、在线维护、RAID5/6、Zoned、SIMD 编解码）"]
    Core <--> Block["块设备抽象层\n（[MS-VHDX] + BAT 日志、MBR/GPT、Raw、DeviceSet、Zoned / SCSI ZBC）"]
    Control["本地 Web 控制面\n（Go/C# REST API v1 + React 19 + 环回 Caddy）"] -.租约与在线维护管道.-> Bridge
    Control -.离线维护.-> Core
    Core -.原子 JSON / JSONL.-> Obs["可观测性\n（metrics.json 与 events.jsonl）"]
```

- **WinFsp 2.2 桥接层（`go/pkg/winfsp`、`csharp/.../WinFsp`、`zig/src/winfsp` 及 `launcher`）**：负责把 NT 文件系统语义映射为 Btrfs 操作，涵盖 NTFS 备用数据流（默认 `user.ads.<stream>`，**`（main）`** 新增 WinBtrfs v1.10 兼容 `-ads-layout winbtrfs`，以 `user.<stream>` 存 ADS、以 `user.EA` 独立存 NT EA 并严格保护 `user.DOSATTRIB`/`user.EA`/`user.reparse`/`user.casesensitive`）、DOS 属性（`user.DOSATTRIB`）、扩展属性、符号链接与联接点、可选 `security.NTACL`（`-acl`）、**`（main）`** 零注册表配置驱动的双向 SID↔UID/GID 映射（`UidMap`，支持 JSON/TOML v1，保持 `-acl` 优先级与损坏 NTACL fail-closed 校验），以及联动 **`（main）`** 目录级 `user.casesensitive="1"` 的 `DirStamp` 有界目录查找缓存（通过 `CASE_GET`/`CASE_SET` 控制管道 RPC 与自定义 IOCTL `0x80422008`/`0x8042200C` 操作，因 WinFsp 2.2 内核尚未分发 NT `FileCaseSensitiveInformation` 信息类 71）。其 `cbControl` 回调 **`（main）`** 暴露了已核验的 WinBtrfs v1.10 `FSCTL_BTRFS_*`、标准 `FSCTL_FILE_LEVEL_TRIM` 与 WinFsp 2.2 可转发 `METHOD_BUFFERED` `IOCTL_BTRFS_*` 入口（对只读挂载与只读句柄一律 fail-closed）。独立 `launcher` 模块 **`（main）`** 负责校验 v1 JSON 挂载清单并管理 `HKLM\SOFTWARE\WOW6432Node\WinFsp\Services\<service>` 服务注册，不含 Explorer 右键菜单与 `.vhdx` 桌面关联。
- **Btrfs 核心引擎（`go/pkg/btrfs`、`csharp/.../Btrfs`、`zig/src/btrfs`）**：实现标准 Linux 6.x Btrfs 磁盘结构、COW 事务提交、分片并发 B-tree 节点与解压 extent LRU 缓存、带高水位背压的双缓冲异步写回，并遵循严格无环锁序（`commitMu -> mu -> wbMu`），使后台刷盘提交不阻塞并发读与前端写缓冲。当前 **`main`** 进一步扩展了以下清晰分层模块：
  - **在线维护控制器（`maintenance`）**：通过非阻塞控制管道 RPC（`MAINT_START`、`MAINT_STATUS`、`MAINT_CANCEL`）与 `cbControl` 统一编排活卷上的 `scrub`、`balance` 与 `discard`，提供进度查询与安全取消；
  - **多盘生命周期管理（`lifecycle`）**：落实 `-degraded`（默认强制只读）/`-degraded-rw` 全 chunk 冗余门槛校验、离线 `resize`（自动 COW 搬迁超界 `DEV_EXTENT` 并跨 64 MiB / 256 GiB 阈值维护备份超块），以及离线 `device add`/`remove`（既有文件系统签名检测、活成员防自毁、`device remove missing` 故障盘重建与超块魔数抹除）；
  - **压缩内联写入与离线 `rescue zero-log`**：对 `<= sectorsize` 且压缩后严格缩小至 `maxInlineSize` 以内的小型文件自动写入压缩 `FileExtentInline`（`zstd`/`zlib`/`lzo`），同时坚持正常 `Open`/`mount` 遇非空 `log_root` 保留日志并只读保护，把破坏性日志清零隔离到强制二次确认的离线 `rescue zero-log`；
  - **独立 `raid56` 模块（`raid56.go` / `Raid56.cs` / `raid56.zig`）**：实现 `GF(2^8)`（多项式 `0x11D`，生成元 `0x02`）、64-bit SWAR Horner P/Q 编码、RAID5 单盘与 RAID6 全组合双盘恢复、Full Stripe 旋转（`rot = stripe_nr % N`）、受控部分条带 RMW 与在线/离线奇偶 Scrub，并与 `RAID_STRIPE_TREE` 和 `zoned` 严格 fail-closed 互斥；
  - **Zoned Btrfs（`INCOMPAT_ZONED`，`0x1000`）**：实现双 Zone 环形超级块日志（`0`、`512 GiB`、`4 TiB`；Conventional Zone 0 时写 `64 KiB`）、1:1 `zone_size` 块组（`4 MiB..8 GiB`）、独立双 Zone `METADATA|DUP`、事务内按偏移排序的严格 `alloc_offset == wp` 顺序写、空块组 `ResetZone` 回收，并禁用 `NOCOW`、`mixed-bg` 与 `Zoned + RAID5/6`。
- **块设备层（`blockdev` + `vhdx`）**：统一抽象单文件镜像、Windows 原始设备、MBR/GPT 分区切片（`-part`）、显式列表或按 FSID 扫描聚合的多盘 `DeviceSet`（`-scan-dir`），以及支持 BAT 环形日志、离线 `vhdx resize` **`（main）`** 与离线物理收缩的原生 `[MS-VHDX]` 1.0 动态/差分容器。当前 **`main`** 在不增加非 Zoned 设备热路径开销的前提下新增 `ZonedDevice` 扩展与两套后端：零宽容写指针校验的虚拟 HM-SMR 后端 `EmulatedZonedDevice`（100% 纯净原始镜像 + `.zoned.json` sidecar，强校验 `offset == wp`、对齐、`MaxOpenZones`/`MaxActiveZones` 与 ZBC `URSWRZ` 越界零读）以及 Windows `IOCTL_SCSI_PASS_THROUGH_DIRECT` SCSI ZBC 透传后端（支持 `\\.\ScsiN:path:target:lun` PDT `0x14` HM-SMR LUN 与 `\\.\PhysicalDriveN` Host-Aware 盘，配套全离线单测的 T10 ZBC CDB 编解码器）。
- **本地控制面与可观测性（`webui`、`web/`、`metrics`、`eventlog`）**：Go 与 C# 共用 `/api/v1/*` REST 协议并由环回 Caddy 托管前端（`127.0.0.1:8080` → `127.0.0.1:8787`）。在 **`main`** 上，针对已挂载卷发起的 `scrub`、`balance` 与 `discard` 请求会自动路由到活跃挂载的控制管道（配套 `GET /api/v1/volumes/{id}/ops/maintenance` 与 `POST .../ops/maintenance/cancel` 实时进度与取消控制），而 `VolumeLeaseManager` 仍对离线专属写操作（`check -repair`、`vhdx compact`、`resize`、`device add/remove` 等）强制返回 `409 VOLUME_MOUNTED` / `409 VOLUME_BUSY`。冷路径原子指标与 JSONL 事件在不影响热路径的前提下补齐了新能力观测（`compress_inline_hits`、`maint_*`、`raid56_*`、`zoned_resets`、`zoned_sb_log_writes`、`zoned_active_zones`、`zoned_wp_errors` 以及 `maintenance_*`、`degraded_mount`、`zoned_zone_reset`、`zoned_wp_error`）。

---

## 2. 保句柄在线热升级的工作原理

常规 WinFsp 用户态文件系统使用库内置分发线程池，停止时会向内核发送 `FspFsctlStop0` / `FspFsctlStop`，导致挂载点下线并中断所有已打开的文件句柄。`btrfs-win` 自建了一套 WinFsp `OVERLAPPED` 请求分发循环，使活跃盘符能够在保持用户句柄不断开的前提下移交给新进程——甚至跨 Go / C# / Zig 语言接管。

### ABI 门槛与快速分发

挂载初始化时会先验证 `sizeof(FSP_FILE_SYSTEM) == 792`、检查 WinFsp 服务版本处于已验证的 2.x ABI 区间（`0x00020000 <= version < 0x00030000`），并解析所需 DLL 导出函数。任一校验不通过（或显式传入 `-no-live-upgrade`）时，自动打印警告并回退至标准 WinFsp 分发器。

在自定义分发循环中，工作线程直接对内核 `VolumeHandle` 发起 `OVERLAPPED` `DeviceIoControl`。对于句柄身份不可变的操作——`Read`、`Write` 以及基于具体文件句柄的 `FlushBuffers`（`UserContext != 0 || UserContext2 != 0`）——分发器跳过 WinFsp 内置的 `OpGuardLock`（`FspFileSystemOpEnter`/`OpLeave`）而交由 Btrfs 引擎内部锁保障并发安全，避免磁盘刷盘阻塞并发重命名；卷级 `FlushBuffers` 与元数据操作仍保留 `OpEnter`/`OpLeave`。

### 交接与自动回滚流程

```mermaid
sequenceDiagram
    participant CLI as upgrade 命令
    participant Active as 原活跃进程（旧 PID）
    participant Standby as 预热备进程（新 PID）
    participant Kernel as WinFsp 2.2 内核驱动

    CLI->>Active: STATUS（通过控制命名管道查询）
    CLI->>Standby: 拉起 mount -takeover-pipe（停顿窗外预热 DLL/SD/编解码）
    CLI->>Standby: PING 与 OVERRIDES（先校验覆盖参数）
    CLI->>Active: HANDOFF（targetPid, takeoverPipe）
    Active->>Active: DuplicateHandle(VolumeHandle, MountHandle) 到备进程 PID
    Active->>Active: 暂停新指标快照，并用轻量探测排空分发线程（不调用 STOP0）
    Note over Kernel: 真实应用 IRP 留在内核 FspIoq 安全排队
    Active->>Active: 刷盘并关闭旧 Btrfs/VHDX 句柄，导出 OpenHandleState 表
    Active->>Standby: TAKEOVER（句柄表 + 配置 + 复制后的内核句柄）
    Standby->>Standby: 打开 VHDX/Btrfs、挂载内核句柄、导入句柄表、启动分发线程
    Standby->>Kernel: 恢复 OVERLAPPED 事务分发循环
    Standby-->>Active: OK（newPid + 备进程分阶段耗时）
    Active->>Active: 不触发卸载直接脱离并退出
    Active-->>CLI: 交接成功
```

三套引擎共同遵守的 4 条关键安全不变量：

1. **停顿窗外完成预热**：备进程在收到 `TAKEOVER` 之前就已加载 WinFsp DLL、初始化安全描述符与回调表并预热 JSON 编解码器，因此 `v0.3.5` 实测真实 I/O 停顿可控制在 **10–22 ms**。
2. **无损排空而不取消应用请求**：热交接期间原进程绝不调用 `FspFsctlStop0`/`FspFsctlStop`，而是置位 `customDraining` 并发送轻量非缓存查找探测唤醒阻塞中的分发线程，让外部应用的真实 I/O 请求继续留在内核 `FspIoq` 队列中等待备进程接手。
3. **完整移交打开句柄状态与挂载策略**：每个追踪中的 `FileNode` 连同全部 13 个状态字段（`id`、`path`、`name`、`subvolId`、`ino`、目录/符号链接/子卷占位标志、ADS `streamName`/`streamXattrKey`、`isOrphaned`、`refCount`、`grantedAccess`）及 `nextHandleId`，经分块定长命名管道帧完整发送给备进程。在 `main` 上，同一控制管道亦复用承载非阻塞的 `MAINT_START`/`MAINT_STATUS`/`MAINT_CANCEL` 与 `CASE_GET`/`CASE_SET` RPC，且 `TAKEOVER` 自动透传 `-degraded`/`-degraded-rw`、`-ads-layout` 以及在线调整后的 `-uid`/`-gid`/`-uid-map` 配置。
4. **防脑裂自动回滚**：一旦备进程接管失败（含 `-simulate-fail` 演练）或向原进程回传 `OK` ACK 失败，备进程会立即排空并脱离分发器（不停止内核卷）、关闭已打开的 Btrfs/VHDX 与复制的内核句柄，彻底杜绝双写脑裂；随后原进程恢复打开引擎继续服务（`Draining -> Active`）并写入 `live_upgrade_rollback` 事件。

---

## 3. 三语言对齐策略与编解码/哈希后端（`oss` vs `builtin`）

在同一份磁盘格式与 CLI 契约下并行维护 **Go 1.27.4**、**C# .NET 11 NativeAOT** 与 **Zig 0.17.1** 三套独立引擎，主要出于两点考量：

1. **消除单一实现自证盲区**：每个写路径与格式特性均接受 3×3 跨引擎 `check -data` 互检，避免单个实现的编码或计数错误在自测中被掩盖。
2. **零锁定自由选型**：由于跨语言保句柄热升级打通了三套引擎（`csharp -> go -> zig -> csharp`），用户可在同一份卷上按需选择 Go（零 CGO、最快直读）、C# NativeAOT（最快 Zstd 同步写与最低闲置私有内存）或 Zig（最小体积 `4.20 MiB` `amd64` / `3.45 MiB` `arm64` 与最低工作集）。

### 编译期后端取舍（`oss` vs `builtin`）

三套引擎默认构建均选用成熟开源 SIMD 加速库（`oss`），同时保留编译期 `builtin` 回退路径以便审计或去除外部 C/第三方编解码依赖。任意二进制均可运行 `inspect -backends` 核对当前激活实现与宿主机 CPU 指令集。

| 引擎 | 目标与指令集基线 | 默认 `oss` 后端 | 编译期 `builtin` 开关与范围 |
| --- | --- | --- | --- |
| **Go**（`1.27.4`） | 零 CGO 静态 `amd64` / `arm64` | `klauspost/compress`（Zstd、zlib）、`cespare/xxhash/v2`、`golang.org/x/crypto/blake2b`、标准库 `hash/crc32`（Castagnoli）与 `crypto/sha256`、内置 LZO1X | `-tags builtin_codecs` 切至纯内置编解码与哈希实现。 |
| **C# NativeAOT**（`.NET 11.0.100`） | x64 默认 `IlcInstructionSet=avx`（`win-x64` / `win-arm64`） | .NET 11 BCL `ZLibStream`（zlib-ng）、`ZstdSharp.Port 0.9.1`、内置托管 LZO1X-1、`SauceControl.Blake2Fast 2.0.0`，叠加托管硬件 SIMD（`SSE4.2+PCLMULQDQ` CRC32C、`AVX-512`/`AVX2` 批处理 BLAKE2b/SHA-256/XXHash64） | `-p:CodecBackend=builtin -p:HashBackend=builtin` 将 zlib 与哈希路径切至全托管自研 SIMD 代码（Zstd 仍使用 `ZstdSharp.Port`）。 |
| **Zig**（`0.17.1`，`ReleaseFast`） | 基线 `x86-64` / `aarch64` 配合运行时 SIMD 分发 | 静态链接 Zstd `1.6.0`（BMI2 分发）、zlib-ng `2.3.3`（最高 AVX2）、miniLZO `2.10`、xxHash `0.8.4`，外加共享 Zig CRC32C（`PCLMULQDQ`）、SHA-256（8 页 `AVX2`）与 BLAKE2b-256 | `-Dcodec_backend=builtin`（可另配 `-Dhash_backend=oss\|builtin`）切至不链接 C 库的纯 Zig 实现。分发与指令集细节见 [`zig/README.md`](../zig/README.md)（注意默认产物含 GPL-2.0-or-later 的 `miniLZO`）。 |

---

## 4. 质量与可靠性验证体系

`btrfs-win` 通过三层递进验证检验正确性：

1. **GitHub Actions CI（`.github/workflows/ci.yml`）**：覆盖 Linux（`amd64` / `arm64`）与 Windows（`amd64` / `arm64`）及 `oss` / `builtin` 双后端。Linux Go 任务启用 `-race` 竞争检测并调用原生 `btrfs-progs` 核验，同时设定最低叶子测试数（`>= 55`）与必过回归用例防线，防止测试被静默跳过。
2. **参数化黑盒契约套件（`tests/contract/Run-ContractSuite.ps1`）**：对预编译成品统一执行 7 个端到端场景：
   - `cli-inspect-backends` 与 `cli-post-sb-sync-validation`（含 `vhdx compact` 默认日志模式与 `-no-vhdx-log`）；
   - `image-roundtrip-check` 与 `cross-engine-nxn-interop`（3×3 跨引擎 `check -data`）；
   - `winfsp-core-semantics`、`winfsp-live-upgrade-rollback`（`-simulate-fail` 回滚与同引擎热升级）及 `winfsp-cross-engine-upgrade`（持有 3 个应用活句柄的 `csharp -> go -> zig -> csharp` 闭环热切及卸载后三引擎 `check -data`）。
3. **外部 Linux 6.18 真内核裁判**：集成测试套件（`tests/test_phase6_ecosystem.ps1`、`tests/test_multidev_raid.ps1`、`tests/test_phase9_winfsp_full.ps1`）与各波次回归验收将 Windows 写入的卷送入 WSL2 Linux 6.18 执行 `btrfs check --readonly --check-data-csum` 与真实内核挂载回归，覆盖 `send`/`receive` v1/v2、`squota`、`fs-verity`、多盘 RAID0–6/`RAID_STRIPE_TREE`、降级挂载与离线 `resize`/`device add|remove`、ADS 布局迁移、压缩内联写、`rescue zero-log` 与 MBR/GPT 分区。针对 Zoned Btrfs（`main`），三套引擎均通过严格写指针/双 Zone 超块回卷/2× 容量循环 `ResetZone` 单测、全 SWR（`conv-zones=0`）与混合（`conv-zones=2`）拓扑的实机 WinFsp 挂载及 3×3 跨引擎 `check -data`（9/9，0 错误），且混合 `conv-zones=2` 镜像通过 WSL2 Linux 6.18 `btrfs --param zone-size=16M check --readonly --check-data-csum`（3/3，0 错误）。另新增 `tests/benchmarks/Run-WinBtrfsComparison.ps1`（`main`，附单元测试 `Test-WinBtrfsComparison.ps1`）提供与 `WinBtrfs` 同机对跑的标准化框架。

### 客观认识验证局限与开放路线图

单元测试、CI 可运行项、需要 WinFsp/WSL2 的黑盒契约以及历史基准记录属于不同强度的证据。三套独立实现叠加 Linux 6.18 外部裁判能有效拦截单实现缺陷，但**共享规范与共享测试套件仍无法完全排除三实现共同误读规范的可能**，也不能替代长期海量生产暴露与常规数据备份。

当前 `main` 明确登记的待验证边界与路线图如下：
- **实体 HM-SMR 真机 + HBA SCSI ZBC I/O**：全部 T10 ZBC CDB 构造、大端响应解析与 Sense Code 映射已在 Go / C# / Zig 离线单测覆盖，但实体 HM-SMR 硬盘与 HBA 下的真机透传 I/O 待具备硬件环境后验证。
- **Linux 原生内核 `mount -t btrfs` 挂载 Zoned 块设备**：本机 WSL2 Linux 6.18 虽开启 `CONFIG_BLK_DEV_ZONED=y` 并已完成混合拓扑 `btrfs --param zone-size=16M check --readonly --check-data-csum` 核验，但内核未编入 `null_blk`/`scsi_debug`；真实内核挂载 Zoned 块设备留待具备 Zoned 模块的 Linux 主机/虚拟机验证。
- **`btrfs-win` vs `WinBtrfs` 同机实测回填**：`tests/benchmarks/Run-WinBtrfsComparison.ps1` 套件已就绪，实际同机胜负数据待在已安装 `WinBtrfs` 的管理员环境运行后回填。
- **已挂载卷在线 `device add`/`remove` 与在线 `resize`**：当前仅支持离线模式，在线版留待后续演进。
- **原生 `fsutil` 目录级大小写敏感透传**：受限于上游 WinFsp 2.2 内核尚未分发 NT `FileCaseSensitiveInformation`（信息类 71），当前通过 `case-sensitive` CLI、控制管道（`CASE_GET`/`CASE_SET`）与自定义 IOCTL（`0x80422008`/`0x8042200C`）提供。

---

## 5. 只读内核原型（`kernel/btrfskm.sys`）的技术定位

仓库 `kernel/` 目录包含一套独立的 Windows x64 WDK 只读 Btrfs 内核文件系统原型（`btrfskm.sys`），仅用于两项明确的技术验证：

1. **量化原生内核热读天花板**：通过直接接入 Windows Cache Manager（`CcCopyRead`）与 Fast I/O（`FsRtlCopyRead`）配合共享锁 B-tree LRU 缓存，在 4 vCPU / 8 GiB Windows Server 2025 虚拟机上测得缓存热读达到同机 NTFS 的 **104%–105%**（顺序热读 `4,832 MiB/s`、4 线程热读 `12,441 MiB/s`、4K FastIo 随机读 `285.6k IOPS`，详见 [`BENCHMARK.zh.md` §3.4](../BENCHMARK.zh.md)）。
2. **实证 Windows 原生 Dev Drive 机制**：在 Windows Server 2025 Build 26100 上验证了 `FltMgr`（`IRP_MN_MOUNT_VOLUME` 输出标志）与 `fsutil devdrv` 可将 `FileSystemName = "Btrfs"` 接纳为按卷 opt-in 的 `Trusted DevDrive`（默认严格关闭：`BTRFSKM_DEVDRV_MODE_OFF = 0`），使 500 个小文件冷挂载 `Stat` 提速 `+58.9%` 至 `+73.5%`。

**严格限制边界**（核验自 `kernel/btrfs_engine.c` 与 `kernel/btrfskm.h`）：
- **严格只读**：所有写入路径直接返回 `STATUS_MEDIA_WRITE_PROTECTED`。
- **仅限单盘 CRC32C**：拒绝 `NumDevices != 1`、非 CRC32C 校验和及 `BTRFS_SUPPORTED_INCOMPAT` 白名单之外的任何不兼容特性位。
- **不属于正式读写发布产物**：不参与 Go / C# / Zig 的 WinFsp 读写路径，不随 GitHub Releases 分发，也**不能等同于微软官方支持的生产级可写 Btrfs Dev Drive**。
