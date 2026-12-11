[English](user-guide.md) · **简体中文** | [概览](../README.zh.md) · **使用与运维指南** · [架构与验证](architecture.zh.md) · [与 WinBtrfs 对比](vs-winbtrfs.zh.md) · [性能基准](../BENCHMARK.zh.md)

# btrfs-win 使用与运维指南

本指南面向实际使用与运维场景，覆盖 `btrfs-win` 三套用户态引擎（**Go**、**C# NativeAOT**、**Zig**）的日常工作流、参数调优、维护边界与跨平台互通注意事项。文中所有子命令、旗标名、默认值与约束均已对照当前仓库源码（`main` 至 `7f1cb93`）核验。

> **版本说明**：GitHub Releases 当前预编译二进制基线为 **`v0.3.5`**。下文标注 **`（main）`** 的命令与旗标已在当前 `main` 分支（未发布）落地，在下一版本发布前需从源码构建。

---

## 1. 安装前置与引擎选择

### 挂载前置条件

将卷挂载为 Windows 盘符或 UNC 路径需要安装 [**WinFsp 2.2+**](https://winfsp.dev/rel/)。`btrfs-win` 读写路径不包含任何自研内核代码，但挂载依赖 WinFsp 自身已签名的内核驱动与 Windows I/O 管理器桥接。离线镜像操作（`mkfs`、`inspect`、`ls`、`cat`、`write`、`check`、`vhdx`、`send`、`receive`）直接读写文件或设备，无需挂载。

### 选择预编译二进制

[GitHub Releases](https://github.com/puxu-msft/btrfs-win/releases) 发布 `windows-amd64` 与 `windows-arm64` 单文件可执行程序（附 `SHA256SUMS.txt` 校验清单）以及独立前端静态资产（`btrfs-win-web-dist.zip`）。三套引擎共享同一磁盘格式与 CLI 契约，可随时在同一份卷上互换挂载或互相体检：

| 可执行文件 | 内置 Web 控制面（`ui`） | 特点与适用偏好 |
| --- | :---: | --- |
| `btrfs-win-go.exe` | ✅ | 默认通用主力；无缓冲直读最快、4 线程并发写最高、零 CGO 构建简单。 |
| `btrfs-win-csharp.exe` | ✅ | Zstd 同步写、小文件创建、大小写不敏感 `Stat` 与同引擎热升级停顿最快，空闲私有内存最低。 |
| `btrfs-win-zig.exe` | ❌（可由 Go/C# `ui` 调度） | 体积最小（`amd64` `4.20 MiB` / `arm64` `3.45 MiB`）、工作集内存最低、不可压缩同步写最快、并发元数据尾延迟最稳。 |

### 从源码构建

三套引擎默认均以 `oss` 编解码/哈希后端构建（集成开源 SIMD 加速库），同时支持编译期切换至无外部编解码/哈希依赖的 `builtin` 自研后端：

```powershell
# 在仓库根目录执行
$repo = (Get-Location).Path

# Go 1.27.4（零 CGO 静态构建；加 -tags builtin_codecs 切换至 builtin 后端）
Push-Location (Join-Path $repo "go")
New-Item -ItemType Directory -Force .\bin | Out-Null
go build -trimpath -ldflags="-s -w" -o .\bin\btrfs-win-go.exe .\cmd\btrfs-win-go
Pop-Location

# C# .NET 11.0.100 NativeAOT（需 MSVC BuildTools；加 -p:CodecBackend=builtin -p:HashBackend=builtin 切换至 builtin）
Push-Location (Join-Path $repo "csharp")
dotnet publish .\src\BtrfsWin.Cli\BtrfsWin.Cli.csproj -c Release -r win-x64 -o .\bin
Pop-Location

# Zig 0.17.1（加 -Dcodec_backend=builtin 切换至纯 Zig builtin 后端；对外分发默认 oss 产物前请查阅 zig/README.md）
Push-Location (Join-Path $repo "zig")
zig build -Doptimize=ReleaseFast
New-Item -ItemType Directory -Force .\bin | Out-Null
Copy-Item .\zig-out\bin\btrfs-win-zig.exe .\bin\btrfs-win-zig.exe -Force
Pop-Location
```

> **Zig 分发提示**：默认 Zig `oss` 产物静态链接了 GPL-2.0-or-later 许可的 `miniLZO`；再分发前请阅读 [`zig/README.md`](../zig/README.md)，或使用 `-Dcodec_backend=builtin` 构建不链接上述 C 库的纯 Zig 版本。

---

## 2. VHDX 与差分 AVHDX 容器生命周期

三套引擎均原生实现 `[MS-VHDX]` 1.0 容器，无需依赖 Hyper-V 管理工具或 Windows 磁盘管理。

### 格式化新卷（`mkfs`）

`mkfs` 默认采用现代 Linux 6.x Btrfs 布局：`crc32c` 校验、`4096` 字节扇区、`16384` 字节 B-tree 节点，默认开启 `-features free-space-tree,no-holes,skinny-metadata`。追加特性（`block-group-tree`、`squota`、`mixed-bg`、`raid-stripe-tree`，以及 `main` 的 `zoned`）与默认值叠加生效，加前缀 `^` 可显式关闭默认特性。

```powershell
# 创建 10 GiB 动态增长 VHDX，启用 BLAKE2b 校验
.\btrfs-win-go.exe mkfs -vhdx -size 10G -csum blake2 -label work -force .\work.vhdx

# 创建固定大小 VHDX，同时启用 block-group-tree 与 simple quota
.\btrfs-win-go.exe mkfs -vhdx-fixed -size 4G -csum xxhash -features block-group-tree,squota -force .\fixed.vhdx

# 格式化原始磁盘镜像（不传 -vhdx / -vhdx-fixed）
.\btrfs-win-go.exe mkfs -size 2G -csum crc32c -force .\disk.img
```

`-csum` 支持 `crc32c`（默认）、`xxhash`、`sha256`、`blake2`。`-sectorsize` 支持 `4096`（默认）、`16384`、`65536`；`-nodesize` 默认 `max(16384, sectorsize)`，支持 `4096..65536` 的 2 的幂。如需在格式化阶段即开启 VHDX BAT 环形日志保护，可追加 `-vhdx-log`（默认关闭）。

### 差分盘、离线扩容与物理收缩（`vhdx`）

```powershell
# 基于父镜像创建差分盘 .avhdx
.\btrfs-win-go.exe vhdx diff .\base.vhdx .\branch.avhdx

# （main）离线扩容（或安全收缩）动态 VHDX 容器，再衔接 Btrfs resize 撑满新容量
.\btrfs-win-go.exe vhdx resize .\work.vhdx 20G
.\btrfs-win-go.exe resize .\work.vhdx max

# 离线回收空洞块并收缩宿主 NTFS 上的物理文件体积（务必先卸载！）
# compact 默认启用 BAT 写日志保护；传 -no-vhdx-log 可关闭
.\btrfs-win-go.exe vhdx compact .\work.vhdx
.\btrfs-win-go.exe vhdx compact -no-vhdx-log .\work.vhdx
```

`vhdx resize` 亦支持 `-vhdx-log` 开启 `[MS-VHDX]` BAT 环形日志保护。为了获得更彻底的物理收缩效果，建议先执行 `discard`（在线或离线），再卸载并运行 `vhdx compact`。

### 与宿主 NTFS 及 BitLocker 协作的边界

- **静态加密**：将 `.vhdx` / `.avhdx` 存放在已启用 BitLocker 的宿主 NTFS 分区上，可自然继承宿主卷的静态加密保护。需明确这属于宿主层静态加密而非 Btrfs 内建加密——既不保护已解锁主机上的明文访问，也不保护把镜像拷出到未加密介质后的文件。
- **备份与父链保护**：直接复制正在读写挂载中的 `.vhdx` **不能**得到一致性快照；备份前请先卸载，或用 `send` 导出只读快照流。使用差分 `.avhdx` 时必须连同完整父链一起保留，且一旦存在子差分盘，切勿再修改父镜像。

---

## 3. Raw 分区、多盘 RAID（含 RAID5/6）、运维闭环与 Zoned / HM-SMR

### MBR/GPT 分区切片（`-part`）

支持直接扫描和挂载包含 MBR 或 GPT 分区表的物理盘或原始磁盘镜像：

```powershell
# 扫描分区表并识别 Btrfs 分区、卷标与 FSID
.\btrfs-win-go.exe inspect -partitions .\disk.img

# 指定 1-based 分区号 2 执行检查或挂载
.\btrfs-win-go.exe inspect -part 2 .\disk.img
.\btrfs-win-go.exe mount -part 2 .\disk.img Z:
```

当 `-part` 为默认值 `0` 时，若磁盘上恰好只有 1 个 Btrfs 分区会自动切片选中；若检测到多个 Btrfs 分区，命令会报 `MultipleBtrfsPartitions`，提示先运行 `inspect -partitions` 再显式传入 `-part N`。

### 多盘阵列、RAID 档位与 `RAID_STRIPE_TREE`

所有接受 `<devices>` 参数的命令均支持单路径或逗号分隔的多设备列表（如 `d1.vhdx,d2.vhdx`）；打开已有卷的命令还支持 `-scan-dir DIR` 按 FSID 自动发现同目录内的其余成员设备。

| Profile（`-data` / `-metadata`） | 最少设备数 | 说明 |
| --- | ---: | --- |
| `single` / `dup` | 1 | `dup` 在单盘写两份副本以抵御扇区损坏，不提供跨盘故障冗余。 |
| `raid0` / `raid1` | 2 | `raid1` 跨盘保存双副本，读路径支持健康镜像自愈。 |
| `raid1c3` | 3 | 3 副本镜像冗余。 |
| `raid10` / `raid1c4` | 4 | 条带镜像（`raid10`）或 4 副本镜像（`raid1c4`）。 |
| `raid5` *（main）* | 2 *（常见 3+）* | 单奇偶校验条带（`P = XOR`，容忍 1 盘缺失/损坏）。支持读写、降级恢复、`balance`、`device add/remove`、`resize`、`discard`、`check -data` 及在线/离线 `scrub -repair`（含纯 P 奇偶修复）。 |
| `raid6` *（main）* | 3 *（常见 4+）* | 双奇偶校验条带（`GF(2^8)` `0x11D` 上的 `P`/`Q`，容忍任意 2 盘缺失/损坏）。支持全部 RAID5 能力及全组合双盘恢复与 P/Q 奇偶 Scrub。 |

```powershell
# 格式化双盘 RAID1 动态 VHDX
.\btrfs-win-go.exe mkfs -vhdx -size 4G -data raid1 -metadata raid1 -csum blake2 -force .\d1.vhdx,.\d2.vhdx

# 在多盘条带卷上启用 Linux 6.18 RAID_STRIPE_TREE
.\btrfs-win-go.exe mkfs -vhdx -size 4G -data raid0 -metadata raid1 -features raid-stripe-tree -force .\s1.vhdx,.\s2.vhdx

# （main）格式化 4 盘 RAID6 数据 + RAID1C3 元数据卷
.\btrfs-win-go.exe mkfs -vhdx -size 4G -data raid6 -metadata raid1c3 -csum blake2 -force .\r1.vhdx,.\r2.vhdx,.\r3.vhdx,.\r4.vhdx

# 显式传入成员列表，或通过 -scan-dir 按 FSID 扫描成员
.\btrfs-win-go.exe mount .\d1.vhdx,.\d2.vhdx Z:
.\btrfs-win-go.exe mount -scan-dir . .\d1.vhdx Z:
```

`RAID_STRIPE_TREE` 支持符合条件的纯数据条带与 Linux 6.18 无头 `RAID_STRIPE_KEY` 布局；若打开包含 Linux 6.13 之前实验性 8 字节头布局的卷，引擎会自动强制只读以避免混写格式。`RAID5`/`RAID6`（`main`，不包含于 `v0.3.5` 预编译产物）与 `raid-stripe-tree` 和 `zoned` 均严格 fail-closed 互斥。

> **RAID5/6 工程运维提示**：与上游 Linux Btrfs 相同，传统 Btrfs RAID5/6 在部分条带 RMW 更新期间若遭遇突然断电存在固有的 **write-hole** 风险（跨盘数据与奇偶条带非原子更新）。建议元数据优先采用镜像档位（`-metadata raid1` 或 `raid1c3`），异常断电后执行 `scrub`，并对关键数据保持独立备份。

### 降级挂载与离线多盘生命周期管理 *（main）*

```powershell
# 降级只读检查或救援挂载（默认 -degraded 始终强制只读）
.\btrfs-win-go.exe inspect -degraded .\d1.vhdx
.\btrfs-win-go.exe check -data -degraded .\d1.vhdx
.\btrfs-win-go.exe mount -degraded .\d1.vhdx Z:

# 显式降级读写挂载（仅当全部 chunk 满足冗余门槛时允许；与 -ro 互斥）
.\btrfs-win-go.exe mount -degraded-rw -event-log .\events.jsonl .\r1.vhdx,.\r2.vhdx,.\r3.vhdx Z:

# 离线扩缩容（支持绝对大小、+delta、-delta、max 或 Linux 风格 <devid>:<spec>；最小 16 MiB）
# 缩容时自动 COW 搬迁超界 DEV_EXTENT，并跨 64 MiB / 256 GiB 阈值自动维护或擦除备份超块
.\btrfs-win-go.exe resize -devid 1 .\d1.vhdx,.\d2.vhdx -512M
.\btrfs-win-go.exe resize .\d1.vhdx,.\d2.vhdx 1:max

# 离线添加成员盘（默认检测既有文件系统签名防止误覆盖，需 -force 覆盖；内置活成员防自毁守卫）
.\btrfs-win-go.exe device add .\d1.vhdx,.\d2.vhdx .\d3.vhdx

# 离线移除成员盘（COW 迁出全部 chunk 并抹除被删盘超块魔数）或故障盘缺失重建救援
.\btrfs-win-go.exe device remove .\d1.vhdx,.\d2.vhdx,.\d3.vhdx .\d3.vhdx
.\btrfs-win-go.exe device remove .\d1.vhdx,.\d2.vhdx,.\d3.vhdx missing
```

降级模式（`-degraded` / `-degraded-rw`）会透传跨活句柄热升级，并向 `-event-log` 写入 `degraded_mount` 事件。**当前边界**：`resize`、`device add` 与 `device remove` 当前均为**离线模式**（须先卸载卷）；已挂载卷上的在线增删盘与在线扩缩容留待后续路线图演进。

### Host-Managed SMR / Zoned Btrfs（`INCOMPAT_ZONED`）*（main）*

`btrfs-win` 实现了 Linux 6.x `INCOMPAT_ZONED`（`0x1000`）：支持双 Zone 环形超级块日志（Zone `0..1`，容量达到 `512 GiB` / `4 TiB` 时自动覆盖备份对；Zone 0 为 Conventional 时写入标准 `64 KiB`）、1:1 `zone_size` 块组（`4 MiB..8 GiB` 的 2 的幂且 64 KiB 对齐）、独立双 Zone `METADATA|DUP`、严格 `alloc_offset == wp` 顺序写，以及空 SWR 块组释放或经 `balance` 迁空后的自动 `ResetZone` 写指针复位回收。Zoned 模式禁止 `NOCOW`（`chattr +C`）、`mixed-bg`、`RAID5/6` 及无 `raid-stripe-tree` 的非 `SINGLE` 数据档位。

```powershell
# 创建严格虚拟 HM-SMR 卷（纯净原始镜像 .\zoned.img + .\zoned.img.zoned.json sidecar）
# -conv-zones 0 为全 SWR 双 Zone 环形超块日志；-conv-zones 2 为混合 Conventional Zone 0 + SWR 拓扑
.\btrfs-win-go.exe mkfs -zoned-emu -zone-size 16M -conv-zones 0 -max-open-zones 16 -size 256M -csum crc32c -force .\zoned.img

# 查看 Zone 表、类型、状态、写指针与活跃配额（同时支持虚拟 HM-SMR 与 Windows 真机 ZBC 设备）
.\btrfs-win-go.exe inspect -zones .\zoned.img
.\btrfs-win-go.exe inspect -zones \\.\Scsi2:0:1:0
.\btrfs-win-go.exe inspect -zones \\.\PhysicalDrive3

# 挂载、透明压缩、在线 balance（触发 ResetZone 回收）与校验
.\btrfs-win-go.exe mount -compress zstd .\zoned.img Z:
.\btrfs-win-go.exe balance -mount Z: -dusage 50
.\btrfs-win-go.exe check -data .\zoned.img
```

Windows 真机 SCSI ZBC 透传层（`IOCTL_SCSI_PASS_THROUGH_DIRECT`）支持通过 `\\.\ScsiN:path:target:lun` 访问 Host-Managed SMR LUN（PDT `0x14`）及通过 `\\.\PhysicalDriveN` 访问 Host-Aware SMR 盘。注意 `-zoned-emu` 不可与 `-vhdx`/`-vhdx-fixed` 同时使用。

> **Zoned 实测边界与路线图**：已在 Go、C#、Zig 三套引擎上通过虚拟 HM-SMR 写指针/配额/超块日志回卷/2× 容量循环回收单测、全 SWR（`conv-zones=0`）与混合（`conv-zones=2`）拓扑的 WinFsp 实机挂载及 3×3 跨引擎 `check -data`（9/9，0 错误），以及混合 `conv-zones=2` 镜像的 WSL2 Linux 6.18 `btrfs --param zone-size=16M check --readonly --check-data-csum`（3/3，0 错误）。但受限于当前测试环境无实体 HM-SMR HDD + HBA 且 WSL2 内核未编入 `null_blk`/`scsi_debug`，**实体 HM-SMR 真机 ZBC I/O 与 Linux 内核原生 `mount -t btrfs` 对 Zoned 块设备的实机挂载仍列为路线图待验证项**。

---

## 4. 挂载选项、Windows 语义与调优档位

### 常用挂载模式

```powershell
# 挂载到盘符，启用 SSD 调优档位与透明 Zstd 压缩
.\btrfs-win-go.exe mount -profile ssd -compress zstd .\work.vhdx Z:

# 将指定子卷（支持 ID 或路径）作为 Windows 根目录挂载
.\btrfs-win-go.exe mount -subvol /work .\work.vhdx Z:

# 挂载为 WinFsp.Net UNC 路径（盘符可选；不会自动对外导出 SMB 共享）
.\btrfs-win-go.exe mount -unc \btrfs\work .\work.vhdx

# 只读挂载、严格同步提交（禁用写回合并）或提交后在线 discard
.\btrfs-win-go.exe mount -ro .\work.vhdx Z:
.\btrfs-win-go.exe mount -sync .\work.vhdx Z:
.\btrfs-win-go.exe mount -discard .\work.vhdx Z:

# 自动化脚本集成：就绪文件与优雅停止哨兵文件
.\btrfs-win-go.exe mount -ready-file .\mount.ready -stop-file .\mount.stop .\work.vhdx Z:
```

### Windows 文件系统语义开关

- **NTFS 备用数据流 ADS（`-streams` / `-no-streams` 与 `-ads-layout default|winbtrfs`）**：默认开启以开箱兼容资源管理器与 SmartScreen（`Zone.Identifier`），传 `-no-streams` 可关闭。默认布局将 ADS 存于 `user.ads.<stream>`、NT EA 存于 `user.<EA>`。在 `main` 上可传 `-ads-layout winbtrfs` 切换至 WinBtrfs v1.10 兼容的 `user.<stream>` 布局（NT EA 独立存于 `user.EA`，并严格保护 `user.DOSATTRIB`/`user.EA`/`user.reparse`/`user.casesensitive` 四个保留键）。离线盘点与迁移命令如下：
  ```powershell
  .\btrfs-win-go.exe ads inspect .\work.vhdx
  .\btrfs-win-go.exe ads migrate -to winbtrfs -dry-run .\work.vhdx
  .\btrfs-win-go.exe ads migrate -to winbtrfs -conflict error .\work.vhdx
  ```
  `ads migrate` 会自动去重相同内容、支持 `-conflict error|skip|overwrite` 冲突策略并自动跳过只读快照。
- **大小写策略（`-case-sensitive` 与目录级 `case-sensitive get|set` *（main）*）**：默认挂载采用 `DirStamp` 校验的有界目录缓存（`-case-cache-dirs`、`-case-cache-entries`）执行大小写不敏感查找，并支持与 WinBtrfs 对齐的目录级持久化标记 `user.casesensitive="1"`。在线或离线均可通过 `case-sensitive get|set [-mount Z: | -control-pipe NAME] [-part N] [-subvol ID|PATH] <devices_or_mount> <dir> [on|off]`、控制管道 RPC（`CASE_GET`/`CASE_SET`）或自定义 WinFsp IOCTL（`0x80422008`/`0x8042200C`）查询或切换。开启要求目录为空，关闭时若存在大小写冲突兄弟项会 fail-closed 拒绝。**实测边界**：WinFsp 2.2 内核尚未分发 NT `FileCaseSensitiveInformation`（信息类 71），直接对盘符调用 `fsutil file queryCaseSensitiveInfo/setCaseSensitiveInfo` 会返回 Error 144，当前需通过 `case-sensitive` CLI / 控制管道 / IOCTL 操作。传 `-case-sensitive` 则整卷强制大小写敏感。
- **SID ↔ UID/GID 双向映射（`-uid`、`-gid`、`-uid-map` *（main）*）**：默认关闭且**零 Windows 注册表绑定**。传入 `-uid <uint32>` / `-gid <uint32>` 或 v1 `.json`/`.toml` 映射文件 `-uid-map <path>`（含 `version = 1`、可选 `default_uid`/`default_gid`、`users: [{sid, uid, gid?}]`、`groups: [{sid, gid}]`）可在 `mount`、`launcher` 清单与 `upgrade` 中启用 Windows SID ↔ Linux UID/GID 双向映射，并严格保持 `-acl` `security.NTACL` 优先级与损坏 NTACL fail-closed 校验。
- **NTFS ACL 持久化（`-acl`）**：默认关闭，按需显式开启后通过 `security.NTACL` xattr 持久化 Windows 安全描述符。
- **隐藏点文件（`-hide-dot-files`）**：自动为点号开头条目（不含 `.` 和 `..`）设置 `FILE_ATTRIBUTE_HIDDEN`。
- **扩展属性与 Inode 标志**：Windows EA 映射至 `user.*`（`-ads-layout winbtrfs` 下独立打包至 `user.EA`，始终保护内部元数据命名空间），DOS 属性映射至 `user.DOSATTRIB`；离线 CLI 提供 `xattr ls|get|set|rm` 与 `chattr <devices> <path> <+C|-C|+m|-m>`（`+C` 置 `NOCOW`+`NODATASUM`，Zoned 卷上拒绝；`+m` 置 `NOCOMPRESS`）。

### `WinFsp.Launcher` 声明式服务挂载（`launcher`）*（main）*

如需通过 WinFsp 内置的 `WinFsp.Launcher` Windows 服务（`HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\WinFsp\Services\<service>`）管理常驻挂载，可编写 v1 JSON 清单（`{"version": 1, "mounts": [{"name": "work", "devices": "D:\\work.vhdx", "mountPoint": "Z:", "profile": "ssd", "compress": "zstd"}]}`）并显式完成校验与注册：

```powershell
# 严格校验 v1 清单（拒绝未知字段与冲突参数）
.\btrfs-win-go.exe launcher validate -config .\mounts.json

# 导出 UTF-16LE .reg 文件（或输出至标准输出），不改动注册表
.\btrfs-win-go.exe launcher export-reg -service btrfs-win -config .\mounts.json -out .\btrfs-win.reg

# 注册 / 注销 HKLM 服务项（需管理员权限 + 显式 -confirm）
# 默认省略 Security SDDL，保留 WinFsp 最小权限默认值（仅 LocalSystem 与 Administrators）
.\btrfs-win-go.exe launcher register -service btrfs-win -config .\mounts.json -confirm
.\btrfs-win-go.exe launcher status -service btrfs-win -config .\mounts.json
.\btrfs-win-go.exe launcher unregister -service btrfs-win -confirm

# 由 WinFsp.Launcher（或手工）按清单条目启动挂载
.\btrfs-win-go.exe launcher run -config .\mounts.json work Z:
```

`launcher` 刻意收敛在服务级挂载范围内，**不包含** File Explorer 右键菜单与 `.vhdx` 桌面文件关联。

### 调优档位（`-profile`）

参数解析严格遵循优先级：**显式 CLI 参数 > `-profile` 档位 > `default`**。以下为三套引擎共享的核验预设值：

| 参数项（显式 CLI 覆盖） | `default` | `ssd` | `hdd` | `low-mem` |
| --- | ---: | ---: | ---: | ---: |
| 脏页刷盘阈值（`-dirty-mb`） | 64 MiB | 32 MiB | 128 MiB | 16 MiB |
| 写回背压高水位（`-backpressure-mb`） | 192 MiB | 128 MiB | 384 MiB | 48 MiB |
| 后台定时刷盘周期（`-flush-interval-ms`，`< 0` 禁用） | 5,000 ms | 2,000 ms | 15,000 ms | 3,000 ms |
| B-tree LRU 节点缓存（`-node-cache-nodes`） | 16,384 | 16,384 | 32,768 | 4,096 |
| 解压 Extent 缓存（`-comp-cache-mb`） | 64 MiB | 64 MiB | 128 MiB | 16 MiB |
| 暂存元数据上限（`-staged-max-ops` / `-dirty-nodes` / `-delayed-refs`） | 4,096 / 512 / 2,048 | 4,096 / 512 / 2,048 | 8,192 / 1,024 / 4,096 | 1,024 / 128 / 512 |
| 目录大小写缓存（`-case-cache-dirs` / `-case-cache-entries`） | 1,024 / 262,144 | 1,024 / 262,144 | 2,048 / 524,288 | 256 / 32,768 |
| WinFsp `FileInfoTimeout`（`-file-info-timeout-ms`，可填 `infinite`） | 引擎默认 | 引擎默认 | 引擎默认 | `5000` ms |

---

## 5. Btrfs 核心特性用法

### 透明压缩

通过 `mount -compress none|zlib|zstd|lzo`（默认 `none`）或 `write -compress` 开启。写入常规 extent 前会先执行 4 KiB 熵微探测，对高熵不可压缩数据（压缩包、音视频、密文）自动跳过压缩以避免无谓 CPU 消耗。在 `main` 上，对于不超过 `sectorsize` 且压缩后满足 `maxInlineSize`（默认 4 KiB 扇区 / 16 KiB 节点下 `<= 2048` 字节）并严格缩小的小型可压缩文件，引擎会自动写入**压缩 inline extents**（`zstd`/`zlib`/`lzo`），同步置位相应 `INCOMPAT_COMPRESS_*`（`LZO`/`ZSTD`）并精确维护 `inode.nbytes`。也可通过 `chattr <image> <path> +m` 为特定文件关闭压缩。

### 子卷、快照与 Reflink 零拷贝克隆

```powershell
# 子卷与快照管理（请在卷未挂载时执行）
.\btrfs-win-go.exe subvol create .\work.vhdx /app
.\btrfs-win-go.exe subvol snapshot -r .\work.vhdx /app /app-snap-20261211
.\btrfs-win-go.exe subvol list .\work.vhdx
.\btrfs-win-go.exe subvol set-ro .\work.vhdx /app-snap-20261211 false
.\btrfs-win-go.exe subvol get-default .\work.vhdx
.\btrfs-win-go.exe subvol set-default .\work.vhdx /app
.\btrfs-win-go.exe subvol delete .\work.vhdx /app-snap-20261211

# 元数据级 COW Reflink：整文件克隆或按扇区对齐的范围克隆 [src_off dst_off length]
.\btrfs-win-go.exe reflink .\work.vhdx /app/data.bin /app/data-copy.bin
.\btrfs-win-go.exe reflink .\work.vhdx /app/data.bin /app/partial.bin 0 0 1048576
```

范围克隆要求 `src_off` 与 `dst_off` 按扇区大小对齐（非对齐到源文件 EOF 时 `length` 也必须扇区对齐），拒绝同文件重叠区间克隆，且源与非空目标文件的 `NODATASUM` 标志必须一致。已挂载卷上同时支持 Windows 重复 extents ioctl 克隆路径。

### Simple Quota（`squota`）

支持 Linux 6.7+ 的 Simple Quota（`squota`）进行 `0/<subvolume>` 空间计量与限额控制；不支持传统层级 qgroup（`quota enable -simple=false` 会显式拒绝）。

```powershell
.\btrfs-win-go.exe quota enable -simple .\work.vhdx
.\btrfs-win-go.exe quota limit .\work.vhdx /app 1073741824 536870912
.\btrfs-win-go.exe quota show .\work.vhdx
```

### `fs-verity`

支持对常规文件生成 SHA-256 + 4 KiB Merkle 树，将其锁定为只读（`INODE_RO_VERITY`）并在读取时校验完整性：

```powershell
.\btrfs-win-go.exe verity enable .\work.vhdx /app/release.bin
.\btrfs-win-go.exe verity measure .\work.vhdx /app/release.bin
```

### `send` 与 `receive`（协议 v1 / v2）

```powershell
# 导出 v2 全量流，并通过 ENCODED_WRITE 保留已压缩数据段
.\btrfs-win-go.exe send -proto 2 -compressed .\work.vhdx /app-snap-1 .\snap1.btrfs

# 基于只读父快照导出 v2 增量流
.\btrfs-win-go.exe send -p /app-snap-1 -proto 2 -compressed .\work.vhdx /app-snap-2 .\snap2.inc.btrfs

# 导出兼容 v1 流（与 WinBtrfs v1.10 交换流时必须使用 v1）
.\btrfs-win-go.exe send -proto 1 .\work.vhdx /app-snap-1 .\snap1-v1.btrfs

# 将快照流接收到目标卷的指定目录（输出/输入均可填 "-" 对接标准流管道）
.\btrfs-win-go.exe receive .\backup.vhdx /backups .\snap1.btrfs
```

未显式指定 `-proto` 时，默认导出协议 v1；若传入 `-compressed` 则自动选用协议 v2。规范中的加密 `ENCODED_WRITE` 命令会被显式拒绝。

---

## 6. 保句柄在线热升级与跨引擎切换

在 WinFsp 2.x 环境下挂载时，`btrfs-win` 默认启用自定义 `OVERLAPPED` 分发器并监听本地控制命名管道（默认按盘符自动派生，也可用 `-control-pipe NAME` 指定；传 `-no-live-upgrade` 可禁用）。无需卸载盘符或关闭应用已打开的文件句柄，即可升级引擎、在 Go / C# / Zig 之间切换，或在线调整运行参数：

```powershell
# 查询在线挂载的 PID、热升级就绪状态、追踪句柄数与控制管道
.\btrfs-win-go.exe upgrade -mount Z: -status

# 注入接管失败演练自动回滚（不替换原进程）
.\btrfs-win-go.exe upgrade -mount Z: -simulate-fail

# 原地在线调优（不更换二进制；main 支持在线调整 -uid/-gid/-uid-map，-degraded/-degraded-rw 与 -ads-layout 自动透传）
.\btrfs-win-go.exe upgrade -mount Z: -profile hdd -post-sb-sync always -compress zstd

# 热升级至新版本二进制，或在活卷上跨引擎切换（例如 Go -> Zig）
.\btrfs-win-go.exe upgrade -mount Z: -exe .\btrfs-win-zig.exe -profile ssd
```

**适用边界**：
- 热升级仅适用于**计划内的受控交接**，不能恢复已崩溃退出的引擎进程。
- 需要受检的 WinFsp 2.x ABI（`0x00020000 <= version < 0x00030000`）；若不满足，`mount` 会打印警告并自动回退至标准 WinFsp 分发器。
- 默认超时 `-timeout-sec 15`（最小 `3`）。若备进程预热、开卷或 ACK 失败，备进程会立即释放设备句柄，原进程自动恢复服务。

---

## 7. 持久性分层、可观测性与离线深度体检修复

### 两层正交持久性控制

1. **Btrfs 超级块刷盘策略（`-post-sb-sync always|on-flush`，默认 `always`）**：每次 COW 提交写超级块前均强制执行 `pre_sb_sync` 屏障。`always` 会在每次中间后台提交写完超级块后立即追加刷盘（在 `v0.3.5` NVMe 实测中，整轮 256 MiB 写入仅增加约 4.1–4.3 ms）；`on-flush` 将该额外屏障推迟至显式 `FlushFileBuffers`、`Sync()`、卸载、热升级交接或 `-sync` 模式，适合高延迟 HDD 或远端存储。
2. **VHDX BAT 元数据日志化（`-vhdx-log`）**：通过 `[MS-VHDX]` 环形日志保护动态块分配表更新。`mount` 与 `mkfs` 默认关闭（已分配块的稳态覆写几乎零开销，仅分配全新动态块时增加额外刷盘）；**`vhdx compact` 默认开启**（可用 `-no-vhdx-log` 关闭）。

### 可观测性（`-metrics-file`、`-event-log`、`inspect -backends`）

```powershell
# 每 5 秒（默认）原子刷新指标快照，并追加低频 JSONL 运行事件流
.\btrfs-win-go.exe mount -metrics-file .\metrics.json -metrics-interval-sec 5 -event-log .\events.jsonl .\work.vhdx Z:

# 查看激活的编解码/哈希后端与运行时检测到的 CPU SIMD 指令集
.\btrfs-win-go.exe inspect -backends
```

`-metrics-file` 采用临时文件写入加原子重命名，外部采集不会读到半截 JSON；`-event-log` 记录低频关键事件（如 `mount_started`、`takeover_completed`、`live_upgrade_rollback`、强制只读原因等）。

### 离线深度体检与安全原地修复（`check`）

`verify` 执行快速只读树/extent 核验；`check [-repair] [-data]` 则可在纯 Windows 环境下离线完成以下 7 个具体维度的深度检查与受限修复：

1. **超级块镜像**：校核所有成员设备上全部有效偏移处的超级块（`-repair` 用权威超级块重写过期/损坏镜像）。
2. **Chunk 与设备账本**：核对 `sys_chunk_array`、`CHUNK_ITEM` 条带、`DEV_EXTENT` 与 `DEV_ITEM.bytes_used`（`-repair` 修复 `DEV_ITEM.bytes_used`）。
3. **全量 B-tree 结构与物理副本**：校验所有树与物理副本的校验和、层级、代数与键序（`-repair` 用已验证健康副本修复损坏/过期副本；若无权威期望代数且副本代数冲突，则拒绝盲修）。
4. **Extent Tree 与块组**：核对引用计数、边界、重叠、`BLOCK_GROUP_ITEM.used` 与 `superblock.bytes_used`（`-repair` 修复 `BG.used` 与 `SB.bytes_used`）。
5. **Free Space Tree**：比对 FST extent/位图与 `EXTENT_TREE` 补集（`-repair` 重建失配块组的 FST 记录）。
6. **校验和覆盖与全量数据/奇偶扇区（`-data`）**：校验 `CSUM_TREE` 覆盖完整性，加 `-data` 时逐扇区核对全部数据副本校验和——`main` 同步覆盖 RAID5/6 奇偶校验与 Zoned SWR 写指针边界核验（`-repair` 在存在健康镜像或 RAID5/6 奇偶时修复坏扇区）。
7. **全子卷/快照文件系统树**：核对 inode `nlink`、`DIR_ITEM` ↔ `DIR_INDEX` 配对、目录 `size`、`nbytes`、文件 extent 重叠与 `ROOT_REF` ↔ `ROOT_BACKREF`（`-repair` 在单个原子 COW 事务中应用可确定重算的 `nlink`、目录 `size` 与 `nbytes` 修正）。

```powershell
# 只读深度校验（含全量数据扇区校验和）
.\btrfs-win-go.exe check -data .\work.vhdx

# 先卸载并备份，再执行安全原地修复
.\btrfs-win-go.exe check -repair -data .\work.vhdx
```

> `check -repair` 刻意只修复可确定重算的元数据与冗余镜像/奇偶副本，并非 Linux `btrfs-progs` 全部取证/救援工具的替代品。

### 紧急离线日志清零救援（`rescue zero-log`）*（main）*

正常 `Open` 与 `mount` **绝不**清除非空 Linux 事务日志（`log_root != 0`），而是保留日志并强制只读挂载，便于回到 Linux 安全回放。仅在无法回 Linux 回放且明确接受丢失未提交 `fsync` 日志记录的离线紧急救援场景下，可使用 `rescue zero-log`：

```powershell
# 1) 只读预览（零字节写入）
.\btrfs-win-go.exe rescue zero-log -dry-run .\work.vhdx

# 2) 破坏性清零：必须同时传入 -confirm 与 -i-understand-data-loss
.\btrfs-win-go.exe rescue zero-log -confirm -i-understand-data-loss .\work.vhdx
```

`rescue zero-log` 支持单盘与多盘卷（可配合 `-part` 与 `-scan-dir`），即便 `log_root` 指向损坏或未映射块也能跨全部有效超块镜像清零 `log_root`/`log_root_transid`/`log_root_level`；若卷本就干净或缺少任一确认旗标则零写入。

---

## 8. 在线与离线维护、本地 Web 控制面与按需 Defender 排除

### 在线 vs 卸载后维护边界

| 操作 | 挂载状态要求与实际行为 |
| --- | --- |
| `mount -discard` | 挂载期间**在线执行**，随 COW 提交释放空闲空间。 |
| `scrub`（含 `-repair`）、`balance`、显式 `discard` *（main）* | **支持对已挂载卷在线执行**：Go / C# / Zig 三引擎均支持 CLI（`-mount Z:` / `-control-pipe NAME`）、WinFsp `cbControl` FSCTL/IOCTL 入口及 Web 控制面自动路由（含实时进度轮询与安全取消）；卸载后仍兼容原有离线 `<devices>` 调用。*（已发布的 `v0.3.5` 二进制仍需先卸载。）* |
| `check -repair`、`vhdx compact`、`vhdx resize`、`resize`、`device add/remove`、`ads migrate`、`rescue zero-log`，以及离线 `subvol`/`quota`/`verity`/`receive`/`write` | **必须先卸载。** 在 Web 控制面中，独占卷租约会对离线专属写操作返回 HTTP `409 VOLUME_MOUNTED` 拒绝并发修改；切勿对正在读写挂载的卷执行离线写操作 CLI。 |
| 离线只读 `verify`、不带 `-repair` 的 `check`、`ads inspect` | 直接以只读方式打开底层设备；对正在持续写入的挂载卷执行不构成一致性点快照，建议卸载后运行以获得准确结论。 |

### 已挂载卷在线 `scrub`、`balance` 与 `discard` *（main）*

```powershell
# 通过控制管道对活跃挂载点在线执行 scrub（含修复）、balance 或 discard
.\btrfs-win-go.exe scrub -repair -mount Z:
.\btrfs-win-go.exe balance -mount Z: -dusage 50 -async
.\btrfs-win-go.exe discard -mount Z:

# 查询在线维护进度或安全取消运行中的任务
.\btrfs-win-go.exe balance -mount Z: -status
.\btrfs-win-go.exe balance -mount Z: -cancel
```

三条命令同样支持 `-control-pipe NAME` 与 `-timeout-sec N`。在 WinFsp `cbControl` 层，引擎还同时暴露了已核验的 WinBtrfs v1.10 `FSCTL_BTRFS_*`（balance 与 scrub 的 `START`/`QUERY`/`PAUSE`/`RESUME`/`STOP`）、标准 `FSCTL_FILE_LEVEL_TRIM`（`0x00098208`）及 WinFsp 2.2 可转发的 `METHOD_BUFFERED` 自定义设备码（`IOCTL_BTRFS_*` `0x802220C0..0x802220F4`、`IOCTL_BTRFS_DISCARD` `0x80098208`），对只读挂载与只读句柄一律 fail-closed。

### 本地 Web 控制面（`ui` + Caddy）

任选 **Go** 或 **C# NativeAOT** 启动本地 REST API v1 服务（默认监听 `127.0.0.1:8787`，状态文件默认存于 `var/webui-volumes.json`，可用 `-state-file` 覆盖），即可统一调度 Go / C# / Zig 三套引擎。在 `main` 上，对已挂载卷发起 `scrub`（含 `-repair`）、`balance` 或 `discard` 时，后端会自动路由至活跃挂载点的控制管道（配套 `GET /api/v1/volumes/{id}/ops/maintenance` 与 `POST /api/v1/volumes/{id}/ops/maintenance/cancel`），前端实时展示进度与取消按钮而不再返回 `409 VOLUME_MOUNTED`。前端静态资源（`web/dist` 或 Releases 中的 `btrfs-win-web-dist.zip`）由 Caddy 独立托管：

```powershell
# 1) 构建一次 web/dist（或直接解压 Releases 中的 btrfs-win-web-dist.zip）
Push-Location .\web
bun install
bun run build
Pop-Location

# 2) 终端 1：启动 REST API 控制面（Go 或 C# 二选一）
.\go\bin\btrfs-win-go.exe ui -listen 127.0.0.1:8787

# 3) 终端 2（在 web/ 目录下）：使用 Caddy 托管前端并反代 /api/*（默认 http://127.0.0.1:8080）
Push-Location .\web
caddy run --config .\Caddyfile
Pop-Location
```

`web/Caddyfile` 默认仅绑定 `127.0.0.1:8080`，支持环境变量 `BTRFS_UI_BIND`、`BTRFS_UI_LISTEN`、`BTRFS_API_UPSTREAM` 与 `BTRFS_UI_ROOT`。该控制面未内建认证，仅适用于本机环回管理，切勿直接暴露到公网或多租户环境。

### 可选 Windows Defender 排除（严格按需开启）

`btrfs-win` **绝不**自动修改任何 Windows Defender 策略，也不建议关闭 Windows 实时防病毒保护。仅当冷启动小文件密集创建触发明显杀毒扫描抖动时（详见 [`BENCHMARK.zh.md` §3.3](../BENCHMARK.zh.md)），管理员可显式按需添加窄范围路径或进程排除，并可随时撤销：

```powershell
.\btrfs-win-go.exe defender status
.\btrfs-win-go.exe defender add -confirm Z:\
.\btrfs-win-go.exe defender add -confirm -process .\btrfs-win-go.exe
.\btrfs-win-go.exe defender remove Z:\
```

`defender add` 需要管理员权限且必须显式传入 `-confirm`。

---

## 9. 已知限制与 Linux / WinBtrfs 互操作清单

- **不支持的磁盘特性**：当前 `main` 仍不支持 `extent-tree-v2`、传统层级 qgroup 以及加密 `send` `ENCODED_WRITE`（遇到未知 `incompat` 位拒绝打开；遇到未知 `compat_ro` 位强制只读）。已发布的 `v0.3.5` Release 二进制还不支持 `RAID56` 与 `zoned`。
- **多盘拓扑变更当前仅支持离线**：`main` 已支持活卷在线 `scrub`/`balance`/`discard`，但 `device add`、`device remove`、`resize` 与 `vhdx resize` 目前仍需先卸载（在线版留待后续演进）。
- **WinFsp 2.2 目录级大小写敏感边界**：WinFsp 2.2 内核尚未分发 NT `FileCaseSensitiveInformation`（信息类 71），对挂载盘符直接运行 `fsutil file queryCaseSensitiveInfo/setCaseSensitiveInfo` 会返回 Error 144；当前请通过 `case-sensitive get|set` CLI、控制管道（`CASE_GET`/`CASE_SET`）或自定义 IOCTL（`0x80422008`/`0x8042200C`）操作。
- **Zoned / HM-SMR 实测范围**：三引擎严格虚拟 HM-SMR、WinFsp 3×3 `check -data`（9/9）与 WSL2 Linux 6.18 混合拓扑 `btrfs --param zone-size=16M check`（3/3）均已通过；**实体 HM-SMR 真机 + HBA SCSI ZBC I/O 与 Linux 内核原生 `mount -t btrfs` 对 Zoned 块设备的挂载仍为路线图待验证项**。
- **传统 Btrfs RAID5/6 write-hole 注意点**：跨盘部分条带 RMW 更新在突然断电时非原子；建议元数据采用镜像（`raid1`/`raid1c3`）、异常断电后执行 `scrub` 并保留备份。`RAID5/6` 与 `RAID_STRIPE_TREE`、`zoned` 互斥。
- **非空 Linux tree log（`log_root != 0`）**：正常 `Open`/`mount` 始终完整保留未回放的 Linux 事务日志并强制只读；常规做法是回 Linux 干净挂载卸载一次后再重新读写。仅在紧急离线救援且明确接受丢失未提交 `fsync` 日志时，才使用 `rescue zero-log -dry-run <devices>` 与 `rescue zero-log -confirm -i-understand-data-loss <devices>`（`main`）。
- **与 WinBtrfs（`maharmstone/btrfs` v1.10）双驱动互通**：完整说明见 [`docs/vs-winbtrfs.zh.md`](vs-winbtrfs.zh.md)——重点包括在 `main` 上通过 `-ads-layout winbtrfs`（或离线 `ads migrate -to winbtrfs`）对齐 ADS 编码、共享给 WinBtrfs v1.10 的卷不要启用 `RAID_STRIPE_TREE`/`squota`/`INCOMPAT_ZONED`、显式同步 SID↔UID 映射（`-uid-map` vs WinBtrfs 注册表 `Mappings`），以及向 WinBtrfs 导出 `send` 流必须加 `-proto 1`。
- **场景与桌面边界**：不支持 Windows 系统盘引导、物理盘原生 PnP 自动枚举、Explorer 右键菜单或 `.vhdx` 桌面关联；高频创建数万极小文件的本地构建缓存仍应优先使用 **ReFS Dev Drive**。
