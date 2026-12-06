# Btrfs (btrfs-win) vs NTFS vs ReFS vs ReFS DevDrive 综合性能与功能基准报告

本文记录 `btrfs-win` 三套用户态 WinFsp 实现（Go 1.27.4、C# .NET 11.0.100 NativeAOT、Zig 0.17.1 ReleaseFast）与 Windows 原生内核态文件系统（NTFS、NTFS `compact /c`、ReFS、ReFS Integrity Streams、ReFS DevDrive）在同一台 Hyper-V 虚拟机、同一动态 VHDX 存储载体上的实测对比，同时补充 `kernel/btrfskm.sys` 内核态只读原型与 WinFsp 官方 `memfs` 框架基线作为架构天花板参照。文中全部实测数字均直接取自自动化基准脚本产出的原始 JSON，不做估算或平滑处理。

## 1. 测试环境与方法学

### 1.1 硬件与系统环境

| 项目 | 实测规格（`vs-ws25-2`） |
| --- | --- |
| 宿主机 CPU | Intel Core i9-10900X @ 3.70 GHz（Cascade Lake-X，支持 SSE4.2 / PCLMULQDQ / AVX2 / FMA / BMI1 / BMI2 / POPCNT / ERMS / AVX-512F/CD/DQ/BW/VL/VNNI，无 SHA-NI） |
| 虚拟机配置 | Hyper-V 2 vCPU（1 核心 2 逻辑处理器）、4 GiB RAM |
| 操作系统 | Microsoft Windows Server 2025 Standard Evaluation（OS Build 26100） |
| WinFsp 版本 | WinFsp 2.2（`2.2.26323.ada6de1`） |
| 安全防护状态 | Windows Defender 实时保护保持默认开启（`DisableRealtimeMonitoring = False`）；DevDrive 经 `fsutil devdrv query Z:` 实测为 `trusted developer volume`，挂载过滤驱动 `WdFilter`（异步性能模式） |
| Linux 交叉验证环境 | 宿主机 WSL2 Ubuntu 24.04（Linux 6.18.58.1-microsoft-standard-WSL2，`btrfs-progs` + 原生 `btrfs.ko`） |

### 1.2 同载体与负载设计

为保证横向对比公平，全部 10 组目标均在 `vs-ws25-2` 的 `C:\Windows\Temp\btrfs-compare` 下逐一创建全新动态 VHDX（`Z:` 盘），测完立即卸载并删除容器以消除盘间干扰：

- **NTFS / ReFS / ReFS Integrity**：由 `diskpart` 创建 2 GiB 动态 VHDX（4 KiB 分配单元、GPT），其中 `refs_integrity` 启用卷级 `Format-Volume -SetIntegrityStreams $true` 并对根目录执行 `Set-FileIntegrity -Enable $true -Enforce $true`（与 Btrfs 默认每 4 KiB 数据+元数据 CRC32C 校验对齐）；`ntfs` 额外在同卷建立 `compact /c` 压缩目录执行 32 MiB 可压缩载荷对照。
- **ReFS DevDrive**：受 Windows DevDrive 最小卷容量限制，使用 50 GiB 动态 VHDX（GPT + `Format-Volume -FileSystem ReFS -DevDrive`，实际宿主占用约 484 MiB）。
- **Btrfs（Go / C# / Zig 默认与 `-compress zstd`）**：由各语言二进制自带的原生 `mkfs -vhdx -size 2G -force` 独立生成 2 GiB 动态 VHDX（`4 KiB` 扇区、`16 KiB` 节点、`crc32c`、`DATA|SINGLE`、`METADATA|DUP`、`free-space-tree,no-holes,skinny-metadata`），通过 WinFsp 2.2 挂载为 `Z:`。样本采集时间：`2026-12-05 20:02:23–20:04:23 UTC`（原始 JSON 位于 `tmp/bench-compare/*.json`，对应被测二进制体积为 Go `9,420,288 B` / C# `7,425,536 B` / Zig `2,830,336 B`；后续 Phase 8/9 增量构建体积会有所变化）。每个 Btrfs 目标完成全部写读压测并卸载后，均在 VM 内执行各自引擎的 `verify` 校验全部树块与数据扇区校验和（全部 6 组均 `OK`，未压缩模式校验 26,624 个数据扇区，`-compress zstd` 模式校验 18,430 个数据扇区；独立的 WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum` 核验由各专项一致性套件及 `bench_winfsp.ps1` 执行）。

### 1.3 必须透明说明的四个测量边界

在解读下表数字时，以下四项底层系统机制与采样口径差异必须明确区分，避免错误外推：

1. **吞吐单位统一为二进制 `MiB/s`（`2^20 B/s`）**：基准 worker（`tests/vm_fs_compare_worker.ps1`）统一按 `bytes / 1048576 / seconds` 计算，下文所有吞吐表格均按精确单位 `MiB/s` 标注。
2. **`NO_BUFFERING` 直读路径差异**：对于原生内核文件系统（NTFS / ReFS / DevDrive），应用层的 `FILE_FLAG_NO_BUFFERING` 会直穿 `vhdmp.sys` 与 Hyper-V 虚拟 SCSI 控制器落到宿主机存储栈（因此顺序直读稳定在 205–218 MiB/s、4K 随机直读约 4.9k–5.0k IOPS）。而用户态 Btrfs 引擎（`VhdxDevice`）以常规带缓冲文件句柄打开宿主机/VM 内的 `.vhdx` 容器，应用层发往 `Z:` 的 `NO_BUFFERING` 只绕过了 WinFsp 层的 Windows Cache Manager，用户态进程读 `.vhdx` 时仍会命中 VM 内部 NTFS 页缓存及引擎自身的 B-tree 节点 LRU 缓存。因此 Btrfs 的直读列衡量的是**应用层穿透 WinFsp IPC 进入用户态引擎完成 B-tree 查找、CRC32C 校验与解压的通路极限**，而非物理块设备直穿吞吐。
3. **`RandR4K_Cached` 在连续测试中的页缓存失效现象**：本套件紧接在 `SeqRead32MiBDirect` 与 `RandRead4KDirect`（均含 `FILE_FLAG_NO_BUFFERING`）之后执行 `RandRead4KCached`（含 `FILE_FLAG_RANDOM_ACCESS` 禁预读）。Windows 内核 NTFS/ReFS 在处理 `NO_BUFFERING` 句柄时会冲刷并清除该文件的 Cache Manager 映射，致使紧随其后的无预读随机读按单页冷缺页穿透 `vhdmp.sys`（实测 5.0k–6.0k IOPS）；作为参照，在先前不先触发 `NO_BUFFERING` 驱逐的热缓存基准（`tmp/bench-before/ntfs/bench.json`）中，同机 NTFS 4K 热读可达 **207,749 IOPS**（WinFsp `memfs` 为 **220,953 IOPS**）。而 WinFsp 挂载盘在当前缓存配置下保留了前期 `SeqRead32MiBCached` 的页缓存，因此直接命中内核 FastIo 达到 231k–246k IOPS。
4. **块克隆与压缩空间增量的采样口径区分**：在 `tests/vm_fs_compare_worker.ps1` 中，**第 3 节 32 MiB 克隆空间增量**对 ReFS 和 Btrfs 均是在线通过克隆前后调用 `GetDiskFreeSpaceExW` 计算的卷级已用空间差值（并非卸载后超级块差值）；ReFS 块克隆实测耗时仅 2.96–7.11 ms（等效逻辑带宽 4.5–10.8 GiB/s，远超其 619 MiB/s 写入上限），但即时 `GetDiskFreeSpaceExW` 差值仍计入约 32 MiB（ReFS 内部未立即可见释放的具体机制未作单独拆解实测）；Btrfs 组在线差值为 `0 B`（`btrfs_zig_zstd` 样本记录为 `32,768 B`，其具体来源未单独逐块溯源）。而**第 4.1 节 32 MiB 可压缩文本写空间占用**则是卸载后通过 `inspect` 读取超级块物理 `BytesUsed` 前后差值测得的精确物理增量（三语言 `zstd` 均为 `2,195,456 B`）。

## 2. 主性能对比（全部 10 组同机 VHDX 实测）

### 2.1 顺序吞吐、随机 IOPS 与 4 线程并发读

测试项说明：`SeqW` 为 32 MiB 不可压缩随机数据顺序写（64 KiB 块 + `Flush(true)`）；`ColdR` 在原生卷经 `dismount/attach` 清理或 Btrfs 重新挂载后冷读；`CacheR` 为紧接热读；`DirR` 为 `NO_BUFFERING` 64 KiB 直读；`RandR4K` 为 4,000 次 4 KiB 随机读；`RandW4K` 为 8 MiB 文件上 2,000 次 4 KiB 随机覆写 + `Flush(true)`；`Conc4T` 为 4 线程并发各读 32 MiB（共 128 MiB）。

| 目标 | SeqW (MiB/s) | ColdR (MiB/s) | CacheR (MiB/s) | DirR (MiB/s)* | RandR4K Dir (IOPS)* | RandR4K Cch (IOPS)* | RandW4K (IOPS) | Conc4T Cch (MiB/s) | Conc4T Dir (MiB/s)* |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `ntfs` | **659.37** | 467.37 | **4,623.88** | 217.72 | 5,014.5 | 5,926.1 | 19,380.6 | 2,024.40 | 344.28 |
| `refs` | 619.21 | 446.93 | 4,499.82 | 217.55 | 4,913.3 | 5,632.0 | 19,008.3 | 1,618.68 | 240.37 |
| `refs_integrity` | 460.53 | 370.01 | 4,593.61 | 205.34 | 4,960.0 | 5,042.1 | 12,969.8 | 1,731.25 | 263.29 |
| `refs_devdrive` | 548.90 | 528.85 | 2,213.11 | 211.62 | 5,025.2 | 6,002.6 | 22,125.4 | 1,765.16 | 222.75 |
| `btrfs_go` | 231.85 | 463.21 | 3,918.11 | 560.34 | 12,077.0 | 231,006.9 | **30,534.6** | 4,966.01 | 927.43 |
| `btrfs_go_zstd` | 187.72 | 507.37 | 4,375.65 | 576.12 | 12,456.4 | 239,694.6 | 28,779.9 | 6,338.39 | 924.60 |
| `btrfs_csharp` | 244.64 | 535.88 | 4,373.08 | 650.65 | 14,715.1 | 245,498.2 | 19,222.6 | 5,385.82 | 1,159.33 |
| `btrfs_csharp_zstd` | 210.43 | 536.02 | 4,459.68 | 657.26 | 14,479.1 | **246,085.7** | 21,887.3 | 6,192.55 | **1,161.97** |
| `btrfs_zig` | 221.53 | 552.50 | 4,118.25 | 642.90 | 14,107.3 | 242,311.2 | 22,219.1 | 5,791.44 | 1,076.66 |
| `btrfs_zig_zstd` | 189.19 | **559.74** | 4,280.13 | **664.10** | **14,810.8** | 235,197.3 | 20,670.0 | **6,350.78** | 1,050.06 |

*\* 标星列请结合 1.3 节缓存边界解读：Btrfs 直读体现用户态引擎+WinFsp IPC 通路能力（对比同机 WinFsp 官方纯内存 `memfs` 基准：`DirR = 599.28 MiB/s`、`RandR4K Dir = 11,486.3 IOPS`，C#/Zig 在带真实 B-tree 与 CRC32C 校验下反而超过了 `memfs`）。*

关键观察：

- **全数据校验的真实代价**：同一套 ReFS 内核驱动从默认仅元数据校验切换到 `refs_integrity`（开启全数据校验流）后，32 MiB 顺序写从 `619.21 MiB/s` 降为 `460.53 MiB/s`（**-25.6%**），4K 随机写从 `19,008 IOPS` 降为 `12,970 IOPS`（**-31.8%**）。Btrfs 原生默认即对全部数据与元数据做 CRC32C 校验，三语言默认不可压缩顺序写达到 `221–245 MiB/s`（达到 `refs_integrity` 的 48%–53%），瓶颈主要在 WinFsp 用户态内核往返与单事务 COW 刷盘。
- **冷读与热读已逼近原生内核卷**：三语言 Btrfs 重新挂载后的冷读吞吐达到 `463–560 MiB/s`（与 NTFS `467 MiB/s`、DevDrive `529 MiB/s` 处于同一区间），热读达 `3,918–4,460 MiB/s`（达到 NTFS `4,624 MiB/s` 的 85%–96%）。
- **4K 批量随机覆写（带 `Flush`）**：由于 Btrfs 引擎在单次写入窗口内聚合脏页并在 `Flush` 时一次 COW 事务原子落盘，默认模式下 Go 达到 `30,535 IOPS`、Zig `22,219 IOPS`（两者超过 NTFS `19,381 IOPS`），C# 默认为 `19,223 IOPS`（略低于 NTFS `19,381 IOPS` 约 0.8%，`zstd` 样本为 `21,887 IOPS`），全部三语言均显著高于开启全数据校验的 `refs_integrity`（`12,970 IOPS`）。
- **不可压缩数据开启 `-compress zstd` 的保护机制**：对纯高熵不可压缩随机数据，三语言均实现了自动跳过不可压缩块（回退原始 extent 落盘），因此顺序写仅下降 14%–19%（检测压缩率的 CPU 探针成本），不会出现写放大或体积膨胀。

### 2.2 元数据密集操作（500 × 1 KiB 小文件）与挂载时延

| 目标 | 创建 (ops/s) | 创建耗时 (ms) | 列举+Stat (ops/s) | 列举耗时 (ms) | 批量读回 (ops/s) | 读回耗时 (ms) | 批量删除 (ops/s) | 删除耗时 (ms) | 挂载 / 卸载 (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `ntfs` | 4,914.1 | 101.75 | **988,337.6** | 0.51 | 1,348.8 | 370.70 | 7,623.6 | 65.59 | — |
| `refs` | 8,095.7 | 61.76 | 866,851.6 | 0.58 | 1,312.5 | 380.97 | 9,190.4 | 54.40 | — |
| `refs_integrity` | 8,996.4 | 55.58 | 855,432.0 | 0.58 | 1,318.4 | 379.26 | 9,420.6 | 53.08 | — |
| `refs_devdrive` | **11,814.7** | **42.32** | 872,905.0 | 0.57 | **13,650.8** | **36.63** | **18,961.2** | **26.37** | — |
| `btrfs_go` | 762.1 | 656.12 | 453,926.5 | 1.10 | 5,117.3 | 97.71 | 6,485.3 | 77.10 | 155.16 / 42.71 |
| `btrfs_go_zstd` | 748.2 | 668.25 | 463,735.9 | 1.08 | 5,348.9 | 93.48 | 6,874.5 | 72.73 | 145.02 / 53.13 |
| `btrfs_csharp` | 737.2 | 678.23 | 466,417.9 | 1.07 | 5,473.4 | 91.35 | 6,900.5 | 72.46 | 143.78 / **20.19** |
| `btrfs_csharp_zstd` | 750.7 | 666.01 | 550,357.7 | 0.91 | 5,830.7 | 85.75 | 7,253.6 | 68.93 | 156.13 / 56.25 |
| `btrfs_zig` | 624.1 | 801.18 | 470,987.2 | 1.06 | 5,867.8 | 85.21 | 2,469.2 | 202.49 | 157.14 / 97.80 |
| `btrfs_zig_zstd` | 617.1 | 810.26 | 434,140.8 | 1.15 | 5,939.9 | 84.18 | 2,368.9 | 211.07 | **139.99** / 75.13 |

关键观察：

- **DevDrive 的核心优势区**：在 Defender 实时防护开启的默认 Windows 环境下，`refs_devdrive` 凭借异步 AV 过滤将 500 个小文件的批量打开/读取从普通 NTFS/ReFS 的 `1,313–1,349 ops/s` 提升 **10.4×** 至 `13,651 ops/s`，创建与删除也分别达 `11,815 ops/s` 与 `18,961 ops/s`。
- **用户态 WinFsp 的结构性短板与亮点**：受限于每次文件创建都要跨内核/用户态 WinFsp IPC 往返（同机纯内存 `memfs` 创建也仅 `671.5 ops/s`），三语言 Btrfs 小文件创建处于 `617–762 ops/s`（已经触及甚至略超 WinFsp `memfs` 本身），这是 WinFsp 用户态架构无法绕过的创建开销上限。另一方面，得益于全量目录元数据缓存在进程内且未受同步内核 `WdFilter` 文件打开阻塞，Btrfs 小文件读回达 `5,117–5,940 ops/s`（高于普通 NTFS/ReFS 约 4 倍），Go 与 C# 的小文件删除达 `6,485–7,254 ops/s`（接近 NTFS `7,624 ops/s`）；Zig 删除较慢（`2,369–2,469 ops/s`），后续若在 WinFsp `Cleanup` 路径中批量延迟提交可追平 Go/C#。

### 2.3 Windows Defender 默认实时防护 vs 按需排除实测对照

`btrfs-win` 严守默认安全边界，`mkfs`、`mount`、`ui` 等常规流程绝不自动修改 Windows Defender 策略；如需在受信任卷上进一步压低防病毒扫描抖动，用户可在充分知悉风险后通过 CLI（`defender add -confirm [-process] <target>` / `defender remove`）或 Web UI 的按需面板显式启用，并在完成后随时一键撤销（系统根路径、`C:\Windows*`、`C:\Program Files*` 与系统核心进程一律被强制拦截，非管理员返回提权提示）。

以下是在同一 `vs-ws25-2` 管理员环境下使用 `btrfs-win-go.exe`（2 GiB 动态 VHDX，挂载 `Z:`，32 MiB 顺序写读 + 500×1 KiB 小文件，测后全部排除项已清空归零）实测的冷开机首轮与热稳态对照：

| 场景与排除策略 | 32 MiB 顺序写 (MB/s) | 32 MiB 热读 (MB/s) | 500×1K 创建 (ops/s) | 创建耗时 (ms) | 500×1K 读回 (ops/s) | 500×1K 删除 (ops/s) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 冷启动首轮 — 默认无排除 | 244.69 | 3,074.47 | 148.9 | 3,357.08 | 6,729.5 | 6,382.9 |
| 冷启动首轮 — 排除 `Z:\` | 215.39 | 2,872.22 | 612.1 | 816.86 | 6,894.7 | 6,837.0 |
| 冷启动首轮 — 排除 `btrfs-win-go.exe` | 232.37 | 2,881.61 | **772.5** | **647.21** | 5,568.0 | 6,756.0 |
| 冷启动首轮 — 排除 `Z:\` + 进程 | 240.74 | 3,156.85 | 764.7 | 653.81 | **7,878.5** | 6,500.4 |
| 热稳态 — 默认无排除 | 239.88 | 3,023.23 | 701.8 | 712.47 | 6,993.8 | 6,512.2 |
| 热稳态 — 排除 `Z:\` | 219.40 | **3,135.56** | **780.3** | **640.75** | 7,153.9 | **6,870.3** |
| 热稳态 — 排除 `btrfs-win-go.exe` | **247.46** | 2,874.49 | 765.2 | 653.39 | 5,711.8 | 6,488.2 |
| 热稳态 — 排除 `Z:\` + 进程 | 228.43 | 3,045.47 | 715.6 | 698.76 | **7,650.7** | 6,429.9 |

数据表明：在刚开机或新二进制/大量产物触发 Defender 实时深度扫描时，按需排除挂载盘或引擎进程可消除 **4.1×–5.2×** 的小文件创建抖动；而在热稳态普通数据文件场景下，仅排除 `Z:\` 带来约 **+11.2%** 的创建提升（同时排除进程后读回提升 **+9.4%**），此时上限仍主要由 WinFsp 内核/用户态 IPC 决定，因此多数常规使用场景下保持 Defender 默认全开即可兼顾安全与稳态性能。

## 3. Reflink / Block Cloning 对比（32 MiB）

| 目标 | 克隆机制 | 耗时 (ms) | 在线卷级已用空间差值（`GetDiskFreeSpaceExW`） | SHA-256 逐字节核验 |
| --- | --- | ---: | ---: | :---: |
| `ntfs` | `File.Copy`（完整数据复制） | 45.42 | 33,554,432 B（+32.00 MiB） | PASS |
| `refs` | `FSCTL_DUPLICATE_EXTENTS_TO_FILE` | **2.96** | 33,308,672 B（卷级口径见 1.3 节） | PASS |
| `refs_integrity` | `FSCTL_DUPLICATE_EXTENTS_TO_FILE` | 4.96 | 33,619,968 B（卷级口径见 1.3 节） | PASS |
| `refs_devdrive` | `FSCTL_DUPLICATE_EXTENTS_TO_FILE` | 7.11 | 33,554,432 B（卷级口径见 1.3 节） | PASS |
| `btrfs_go` | `IOCTL_BTRFS_CLONE_RANGE` | 13.13 | **0 B** | PASS |
| `btrfs_go_zstd` | `IOCTL_BTRFS_CLONE_RANGE` | 11.29 | **0 B** | PASS |
| `btrfs_csharp` | `IOCTL_BTRFS_CLONE_RANGE` | 12.53 | **0 B** | PASS |
| `btrfs_csharp_zstd` | `IOCTL_BTRFS_CLONE_RANGE` | 13.41 | **0 B** | PASS |
| `btrfs_zig` | `IOCTL_BTRFS_CLONE_RANGE` | 43.73 | **0 B** | PASS |
| `btrfs_zig_zstd` | `IOCTL_BTRFS_CLONE_RANGE` | 41.84 | 32,768 B（卷级 `GetDiskFreeSpaceExW` 差值） | PASS |

ReFS 与 Btrfs 均支持元数据级共享区段克隆（不复制数据块，耗时与文件区段数成正比而非数据字节数；NTFS 不支持 Reflink，只能退化为全量数据复制）。Btrfs 三语言除支持 `IOCTL_BTRFS_CLONE_RANGE` 外，还支持标准的 `FSCTL_DUPLICATE_EXTENTS_TO_FILE` 兼容路径（已在 Phase 4 `test_modern_btrfs.ps1` 中验收通过），且通过 COW 保证任一方后续修改互不影响；Go 与 C# 克隆 32 MiB 耗时仅 `11.3–13.4 ms` 且在线卷级空间增量为 `0 B`（Zig 耗时约 42 ms）。

## 4. 透明压缩与空间节省对比（32 MiB 可压缩文本日志载荷）

### 4.1 32 MiB 结构化日志混合数据写读与空间占用

载荷为 32 MiB（`33,554,432 B`）非零结构化日志与路径文本（近似源码、JSON、日志、构建产物）。Btrfs 通过 `inspect` 在写入前后精确测量 Btrfs 超级块 `BytesUsed` 物理增量（同时记录动态 VHDX 宿主机文件增量）。

| 目标 | 写入 (MiB/s) | 写耗时 (ms) | 热读 (MiB/s) | 直读 (MiB/s)* | 实际占用字节 | 实测压缩比 | 宿主机 VHDX 物理增量 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `ntfs`（默认无压缩） | **863.77** | 37.05 | 1,976.64 | 204.96 | 33,554,432 B (32.00 MiB) | 1.00× | — |
| `ntfs_compressed`（`compact /c` LZNT1） | 92.69 | 345.22 | 1,953.38 | 4,266.15 | 6,291,456 B (6.00 MiB) | 5.33× | — |
| `refs` | 534.58 | 59.86 | 1,818.52 | 205.12 | 33,554,432 B (32.00 MiB) | 1.00× | — |
| `refs_integrity` | 505.04 | 63.36 | 1,739.05 | 202.56 | 33,554,432 B (32.00 MiB) | 1.00× | — |
| `refs_devdrive` | 557.82 | 57.37 | 3,641.58 | 241.91 | 33,554,432 B (32.00 MiB) | 1.00× | — |
| `btrfs_go`（无压缩） | 247.73 | 129.17 | 3,501.90 | 616.06 | 33,603,584 B (32.05 MiB) | 1.00× | +64.00 MiB |
| `btrfs_go_zstd`（`-compress zstd`） | 220.09 | 145.40 | 3,499.83 | 488.27 | **2,195,456 B (2.09 MiB)** | **15.28×** | **0 B** |
| `btrfs_csharp`（无压缩） | 243.81 | 131.25 | 3,801.92 | 637.15 | 33,619,968 B (32.06 MiB) | 1.00× | +64.00 MiB |
| `btrfs_csharp_zstd`（`-compress zstd`） | 245.78 | 130.20 | 3,518.84 | 476.67 | **2,195,456 B (2.09 MiB)** | **15.28×** | **0 B** |
| `btrfs_zig`（无压缩） | 217.42 | 147.18 | 3,618.93 | 634.18 | 33,619,968 B (32.06 MiB) | 1.00× | +64.00 MiB |
| `btrfs_zig_zstd`（`-compress zstd`） | 252.10 | 126.93 | **3,865.62** | 453.62 | **2,195,456 B (2.09 MiB)** | **15.28×** | **0 B** |

这一组对比呈现了 Btrfs 相对 Windows 原生文件系统最显著的综合收益：

- **对比 ReFS / ReFS DevDrive**：ReFS 全系列不支持透明压缩，32 MiB 载荷实占 32 MiB；而 Btrfs `-compress zstd` 将其压至仅 **2.09 MiB（15.28× 压缩比）**，整个 2 GiB 动态 VHDX 测完后的最终宿主机体积也从无压缩的 `196 MiB` 降到 `132 MiB`（对比 NTFS 最终 `260 MiB`、ReFS `420 MiB`、DevDrive `484 MiB`）。
- **对比 NTFS `compact /c`**：NTFS 传统 LZNT1 透明压缩使写入暴跌 89% 至 `92.69 MiB/s`，压缩比仅 `5.33×`（占 6.00 MiB）；而三语言 Btrfs zstd 写入速度达 **`220–252 MiB/s`（NTFS `compact /c` 的 2.4×–2.7×）**，同时占用空间再减少 **65%**（2.09 MiB vs 6.00 MiB）。由于实际落盘数据减少 93%，C# 与 Zig 开启 `-compress zstd` 后写入可压缩数据甚至反超各自的无压缩模式。
- **三语言磁盘格式严密一致**：Go（`klauspost/compress/zstd`）、C#（`ZstdSharp.Port`）、Zig（`libzstd 1.6.0`）三套独立实现写出的 Btrfs 物理 `BytesUsed` 增量精确一致到字节级（全部为 `2,195,456 B`），在本组基准卸载后均通过各自引擎 `verify` 零错误核验（且独立于本组样本的专项一致性测试套件与 `bench_winfsp.ps1` 均通过 WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum` 零错误核验）。

### 4.2 Btrfs 三种内置透明压缩算法解压直读吞吐（Phase 6 `bench_winfsp.ps1` 2 MiB 固定基准镜像）

在 Phase 6 收尾阶段于 `vs-ws25-2` 上使用独立 2 MiB 固定基准镜像（非 1.2 节 `tmp/bench-compare/*.json` 批次）执行 `NO_BUFFERING` 64 KiB 解压直读的历史实测参照（受宿主机实时负载与后续版本演进影响，单次重跑存在波动）：

| 引擎（Phase 6 `oss` 后端样本） | zlib 直读 (MiB/s) | zstd 直读 (MiB/s) | lzo 直读 (MiB/s) |
| --- | ---: | ---: | ---: |
| `btrfs-win-go.exe` | 127.07 | 159.83 | 147.90 |
| `btrfs-win-csharp.exe` | 107.95 | 140.71 | 153.44 |
| `btrfs-win-zig.exe` | **135.79** | **171.29** | **172.07** |

## 5. 原生内核态 FSD 天花板与 WinFsp 架构权衡

为了定量回答「用户态 WinFsp 的性能天花板在哪里，内核态 FSD 能高出多少」，仓库同时保留了两个架构参照基线：

1. **WinFsp 官方纯内存盘 `memfs`（同机 `vs-ws25-2`，2C/4G，无磁盘/无校验和）**：`tmp/bench-before/memfs/bench.json` 实测顺序直读 `599.28 MB/s`、顺序热读 `3,410.75 MB/s`、4K 随机直读 `11,486 IOPS`、4K 随机热读 `220,953 IOPS`、500×1 KiB 创建 `671.5 ops/s`。对照第 2 节数据可见，`btrfs-win` 三语言引擎在真实 B-tree 与 CRC32C 校验加持下的读与小文件创建吞吐已全面逼近甚至超越 `memfs`，说明**用户态读/元数据瓶颈已不在 Btrfs 引擎内部，而在 WinFsp 用户态/内核态 IPC 边界**。
2. **原生 Windows 内核态只读 Btrfs FSD 原型 `kernel/btrfskm.sys`（`vs-ws25-1`，4C/8G，MSVC/WDK，集成 Cache Manager `CcCopyRead` 与 `FsRtlCopyRead` FastIo）**：相对同机同盘本地 NTFS 的归一化实测结果如下：

| 指标（`vs-ws25-1` 4C/8G） | `kernel/btrfskm.sys` 实测 | 同机 NTFS 相对占比 | 正确性与稳定性 |
| --- | ---: | ---: | --- |
| 顺序热读 | 4,832 MB/s | **104%** | 511/511 文件 SHA-256 校验通过，0 BSOD |
| 4 线程并发热读 | 12,441 MB/s | **105%** | 共享锁 B-tree LRU 热路径无竞争 |
| 4K 随机 FastIo 读 | 285.6k IOPS | **96.7%** | 直接命中 `FsRtlCopyRead` 零上下文切换 |

### 5.1 内核态原生 Btrfs DevDrive 实机验证（`kernel/btrfskm.sys`，`vs-ws25-1` Build 26100）

为验证 Windows DevDrive 性能加速通道是否硬编码限定 ReFS，我们在 `kernel/btrfskm.sys` 中按需实现了完整 4 件套内核握手协议（默认 `DevDriveMode = 0` 严格关闭，绝不自动改变系统行为）：挂载时填充 44 字节（`0x2C`）`IRP_MN_MOUNT_VOLUME` 持久卷状态缓冲、响应 `FileFsGuidInformation`（返回 16 字节 Btrfs FSID）、实现 `FSCTL_QUERY_PERSISTENT_VOLUME_STATE` / `FSCTL_SET_PERSISTENT_VOLUME_STATE` 并在 trust/untrust 时同步注册表卷状态。

在 `vs-ws25-1`（Windows Server 2025 Build 26100）实机验证确认：`FltMgr` 与 `fsutil devdrv` 原生接纳 `FileSystemName = "Btrfs"` 卷为 `Trusted DevDrive` 并自动剥离非防病毒过滤驱动 `FileInfo`（同时完整支持 `query`/`trust`/`untrust`/`setFiltersAllowed`/`clearFiltersAllowed`）。冷挂载 A/B/A/B 交替压测 500 个小文件结果如下（全程 0 BSOD / 0 内核错误）：

| 负载（500 小文件，冷挂载 A/B/A/B） | 普通 Btrfs 卷（A 轮） | 原生 Btrfs DevDrive（B 轮） | 实测提速幅度 |
| --- | ---: | ---: | ---: |
| `GetFileAttributesExW`（Stat） | 5.58 ms / 5.22 ms | **3.21 ms / 3.29 ms** | **+58.9% ~ +73.5%** |
| `CreateFile + ReadFile`（打开读回） | 24.27 ms / 22.28 ms | **17.16 ms / 18.83 ms** | **+18.3% ~ +41.4%** |

**工程权衡结论**：用户态 WinFsp 方案无需内核驱动签名（EV 证书/WHQL）、零蓝屏风险、支持 Go/C#/Zig 现代安全语言快速迭代全部 Linux 6.x 高级特性（COW 读写、压缩、多盘 RAID、`RAID_STRIPE_TREE`、`send`/`receive`、`squota`、`fs-verity`、原生 `mkfs`/完整 `[MS-VHDX]`），读吞吐可达 `3.9–4.5 GB/s`（热读）与 `460–560 MB/s`（冷读），足以胜任跨系统数据交换、冷热备份、可压缩代码/日志仓库与日常读写挂载；但在**高并发极小文件创建（如构建 `node_modules` 或大量短命临时文件）与高频同步元数据写入**场景下，WinFsp 每次 syscall 的内核/用户态切换开销使其滞后于原生内核态 NTFS/ReFS/DevDrive 约 6–15 倍，这类极限写元数据场景唯有原生内核态 FSD（现已证实 Btrfs 内核 FSD 亦可原生接入 Windows DevDrive 协议）或使用 ReFS DevDrive 才能抹平差距。

## 6. 三语言引擎架构、后端与 SIMD 横向对比

三套实现均遵循统一 CLI 契约、通过全部共享 WSL2 Linux 6.18 交叉验收套件（`test_modern_btrfs`、`test_multidev_raid`、`test_phase6_ecosystem`、`e2e_winfsp`、原生 11 矩阵 `mkfs` + VHDX 1.0），且均在编译期提供可替换的 `oss`（默认高性能成熟库）与 `builtin`（零第三方自研实现）两套编解码/哈希后端边界，并在运行时通过 CPUID + XGETBV 探测硬件指令集。

| 维度 | Go (`go/`) | C# (`csharp/`) | Zig (`zig/`) |
| --- | --- | --- | --- |
| 工具链与编译模式 | Go 1.27.4，零 CGO 纯静态编译 | .NET 11.0.100 NativeAOT（`<IlcInstructionSet>avx</IlcInstructionSet>`） | Zig 0.17.1 `-Doptimize=ReleaseFast` |
| 单文件体积（Phase 7 对比基准样本 / Windows x64） | 8.98 MiB（9,420,288 B；随 Phase 8/9 演进约 9.4 MiB） | 7.08 MiB（7,425,536 B；随 Phase 8/9 演进约 7.7 MiB） | **2.70 MiB（2,830,336 B）** |
| 核心生产代码 / 测试代码行数 | 30,227 / 5,635 LOC | 30,644 / 5,620 LOC | 28,282 / 3,390 LOC |
| Web 控制面 REST API v1 | 内置（`ui`/`api` 子命令） | 内置（`ui`/`api` 子命令） | 仅引擎（可由 Go/C# 控制面统一调度） |
| 后端切换方式 | 默认 `oss` / `-tags builtin_codecs` | 默认 `oss` / `-p:CodecBackend=builtin -p:HashBackend=builtin` | 默认 `-Dcodec_backend=oss` / `-Dcodec_backend=builtin` |
| `oss` 默认编解码与哈希栈 | `klauspost/compress` (zstd/zlib), `cespare/xxhash/v2`, `x/crypto/blake2b`, stdlib SSE4.2 CRC32C & AVX2 SHA-256, 自研快拷 LZO1X | `ZstdSharp.Port` 0.9.1, BCL `ZLibStream` (zlib-ng), `SauceControl.Blake2Fast` 2.0, 3 路 SSE4.2+PCLMULQDQ CRC32C, AVX2 8-lane SHA-256, 自研 LZO1X | C 源编译 `libzstd 1.6.0`, `zlib-ng 2.3.3`, `minilzo 2.10`, `xxHash 0.8.4` + Zig SIMD CRC32C/SHA-256/Blake2b |
| 实测激活硬件 ISA | SSE4.2, PCLMULQDQ, AVX2, FMA, BMI1/2, POPCNT, ERMS, AVX-512F/CD/DQ/BW/VL/VNNI | SSE4.2, PCLMULQDQ, POPCNT, BMI1/2, AVX2, FMA, AES | SSE4.2, PCLMULQDQ, POPCNT, AVX, AVX2, FMA, BMI1/2, ERMS, AVX-512F/DQ/BW/VL/CD/VNNI |
| 综合实测强项 | 4K 随机写最强（`30.5k IOPS`）、单文件含完整控制面且零 CGO 构建最简、并发开发与竞态检测体验最佳 | 顺序写（`244.6 MB/s`）、4T 直读（`1,162 MB/s`）、4K 热读（`246.1k IOPS`）、卸载最快（`20.2 ms`） | 体积最小（`2.81 MiB`）、压缩写/解压全线领先（zstd 写 `252.1 MB/s`、zstd/lzo 解压 `171–172 MB/s`）、冷读最快（`559.7 MB/s`） |

### 6.1 实测 SIMD 收益与开源库避坑记录

在 Cascade Lake-X（无 SHA-NI）上实测并非「引入第三方库或更宽向量指令就一定更快」，本仓库全部选型均经过微基准实测验证：

- **有效正收益**：Go 汇编 AVX2 `VPOR+VPTEST` 128 B/轮全零稀疏扫描达 `115.6 GB/s`（标量 7.1×）；多核并行 AVX2 批量 SHA-256 达 `1,645.7 MB/s`（单核 3.5×）；SSE4.2+PCLMULQDQ CRC32C 达 `29.9 GB/s`（14.9×）；Zig 切入 `zstd 1.6.0` / `zlib-ng 2.3.3` / `minilzo 2.10` 后 2 MiB 压缩直读吞吐提升 `+22.5%` 到 `+31.5%`；C# 启用 `<IlcInstructionSet>avx</IlcInstructionSet>` 并采用 3 路 PCLMULQDQ CRC32C 与 AVX2 8-lane SHA-256 后成为顺序直读与 4T 直读冠军。
- **实测退化并剔除的坑**：
  - Go 侧测试 `github.com/minio/sha256-simd` 在无 SHA-NI 的 Cascade Lake-X 上比 Go 1.27 标准库 AVX2 SHA-256 慢 **2.2×–14×**，且存在 AVX-512 降频风险，已剔除；`github.com/rasky/go-lzo` 解压速度比自研快拷 LZO1X 慢 **2.8×**，因此 Go 默认 `oss` 组合保留自研 LZO1X。
  - C# 侧清除了早期慢速第三方包装包，改为择优混合后端（BCL `zlib-ng` + `ZstdSharp.Port` + `Blake2Fast` + 自研硬件向量哈希与 LZO1X），在 NativeAOT 下既消除了反射/剪裁隐患，又保持了领先的直读吞吐。

### 6.2 完整 `[MS-VHDX]` 规范支持、`-vhdx-log` 写性能权衡与跨引擎互操作

三套语言均遵循「**零热路径开销的规范能力默认启用，高写放大项默认关闭并按需启用**」原则实现了完整 `[MS-VHDX]` 1.0 支持：

- **默认启用（零热路径开销）**：严格校验 Header `Version == 1` 及 Region/Metadata 未知项的 `IsRequired` 拒开；RW 首次写入前单次轮换双份 Header 的 `FileWriteGuid`/`DataWriteGuid` 与单调 `SequenceNumber`；完整支持 `[MS-VHDX]` §4.3 脏日志重放（RW 自动落盘并清零 `LogGuid`，RO 通过内存叠加层无损读取）；多级差分盘 `.avhdx`（`Parent Locator` 解析与 `parent_linkage` 校验、`BAT_STATE_PARTIALLY_PRESENT (7)` 与 1 MiB Sector Bitmap、`virtdisk.dll` `CreateDifferencing` 及 `vhdx diff` 命令）；以及 `Discard` 置 `BAT_STATE_ZERO` 与 `vhdx compact` 物理迁移截断收缩。
- **Windows `vhdmp.sys` 稀疏属性兼容性发现**：实机测试表明 Windows 原生 `Mount-DiskImage` / `vhdmp.sys` 会以 `0xC03A001A`（`ERROR_VHD_SPARSE_HEADER_UNSUPPORTED`）拒绝挂载带有 `FILE_ATTRIBUTE_SPARSE_FILE` 标志的 `.vhdx`。三语言均已统一规避策略：`Discard` 不主动对常规 `.vhdx` 打稀疏标（仅在文件本身已为稀疏文件时才 `FSCTL_SET_ZERO_DATA`），将物理空间回收交由 `vhdx compact` 搬移截断并调用 `FSCTL_SET_SPARSE(SetSparse=0)` 清除稀疏标，确保 `discard` 后与 `vhdx compact` 后均 100% 兼容原生 `Mount-DiskImage`。
- **默认关闭、按需启用的 `-vhdx-log`（BAT 元数据环形日志）实测写开销**：每次新块分配均需双份 Header `LogGuid` 切换 + 环形日志落盘 + BAT 落盘的多重 `Sync()` 屏障，三语言实测新块分配延迟显著放大（已分配块稳态覆写不触碰 BAT，开销接近 0%），证实了默认关闭、按需启用的合理性：

| 引擎 | 新块分配测项 | `-vhdx-log` 关闭（默认） | `-vhdx-log` 开启 | 相对延迟倍数 |
| --- | --- | ---: | ---: | ---: |
| Go (`go/pkg/vhdx`) | 16 次新 2 MiB BAT 分配 + `Sync` | 39.01 ms/op | 237.96 ms/op | **6.10×**（+510%） |
| C# (`BtrfsWin.Core`) | 动态盘 / 差分盘新块分配 | 基准 1.00× | 动态 **2.21×** / 差分 **11.3×** | **2.21× / 11.3×** |
| Zig (`zig/src/vhdx.zig`) | 32 次新块 BAT 分配 | 基准 1.00× | **2.06×** | **2.06×** |

- **实机原生挂载与三语言差分链互操作验收（`vs-ws25-2`）**：Go、C#、Zig 各自均 4/4 通过 Windows 原生 `Mount-DiskImage` 实测（`child.avhdx`、`discard` 后未 compact、`vhdx compact` 物理收缩 `31.5 MB → 12.6 MB` 后、`mkfs -vhdx -vhdx-log` 全部原生 `Online` 且 `verify` 0 错误）；并实测通过三语言跨引擎差分链互操作——Go `mkfs -vhdx` 建父盘并写基线文件 → C# `vhdx diff` 建 `.avhdx` 子盘并写入/覆写 → Zig `verify` 0 错、逐字节核对父/子文件并 `vhdx compact` → Go `verify` 0 错复核全部文件 → Windows 原生 `Mount-DiskImage` 挂载子盘 `Online`，全程父盘 SHA-256 零变化。

## 7. 全维度功能矩阵：Btrfs (`btrfs-win`) vs NTFS vs ReFS vs ReFS DevDrive

| 能力维度 | `btrfs-win`（Go / C# / Zig） | NTFS | ReFS | ReFS DevDrive |
| --- | --- | --- | --- | --- |
| 架构与权限要求 | 用户态 WinFsp 2.2（单文件 exe，免驱动签名）；支持 `.img` / 免提权原生 VHDX 1.0 / 物理盘（原始盘需管理员） | Windows 内核态 | Windows 内核态 | Windows 内核态（需 Win11 / WS2025，最小卷 50 GiB） |
| 写时复制（COW）与崩溃一致性 | 全元数据+数据 COW，超级块多副本原子切换 | 日志文件系统（非数据 COW） | 元数据 COW（开启 Integrity 后数据 COW） | 同 ReFS（默认仅元数据校验） |
| 数据与元数据端到端校验和 | **默认全开启**（`crc32c` / `xxhash64` / `sha256` / `blake2b` 4 种可选） | 无数据校验和 | 默认仅元数据；需手动开启 Integrity Streams 才保护数据 | 默认仅元数据（追求构建性能） |
| 静默坏块检测与镜像自愈 | 读路径实时校验 + 多副本自动修复 + 在线 `scrub [-repair]` | 无（仅 `chkdsk` 元数据检查） | 配合 Storage Spaces 镜像支持 Scrub 自愈 | 同 ReFS |
| 透明压缩 | **支持 `zstd` / `zlib` / `lzo`**（实测 `15.28×` 压缩比，写速 220–252 MB/s） | 支持 `LZNT1`（`compact /c` 实测 `5.33×` 且写入降速 89%）与 WOF/LZX（只读友好） | **不支持** | **不支持** |
| 子卷与 O(1) 可写/只读快照 | **原生支持**（无限嵌套子卷、O(1) RW/RO 快照、默认子卷切换） | 不支持（仅卷级 VSS 卷影副本） | 不支持子卷（仅卷级 VSS） | 不支持 |
| Reflink / 零拷贝文件克隆 | **支持**（`IOCTL_BTRFS_CLONE_RANGE` + `FSCTL_DUPLICATE_EXTENTS_TO_FILE`） | **不支持** | **支持**（`FSCTL_DUPLICATE_EXTENTS_TO_FILE`） | **支持**（并被 NuGet/npm/MSBuild 生态利用） |
| 多盘卷管理与 RAID | 内置 **SINGLE / DUP / RAID0 / RAID1 / RAID10 / RAID1C3 / RAID1C4** + Linux 6.7+ `RAID_STRIPE_TREE` + 在线 `balance` 转换 | 依赖外部 Storage Spaces / 动态磁盘 | 依赖外部 Storage Spaces | 依赖外部 Storage Spaces |
| 在线空间整理与 TRIM/Discard | `balance`（含 `-dconvert`/`-mconvert`/`-dusage`）+ `discard` + `vhdx compact` 物理收缩 | 碎片整理 + 自动 TRIM | 自动 TRIM | 自动 TRIM |
| 增量流式备份与复制 | **支持 Linux 6.18 双向 `btrfs send`/`receive`**（v1 + v2 `--compressed-data` + `-p` 增量） | 无内置增量流协议 | 无内置增量流协议 | 无内置增量流协议 |
| 配额与只读完整性验证 | **`squota`（Linux 6.7+ 简单配额与硬上限拦截）+ `fs-verity`（SHA-256 4 KiB Merkle Tree）** | 磁盘配额（按用户）；无 `fs-verity` | 不支持用户/目录配额；无 `fs-verity` | 同 ReFS |
| Linux 6.18 原生双向互通 | **原生逐字节兼容**（三语言原生 `mkfs` 与全部读写均通过 Linux 6.18 `btrfs check --check-data-csum` 与内核挂载核验） | 依赖 Linux `ntfs3` / `ntfs-3g`（不支持 Btrfs 高级特性） | Linux 不支持读写 ReFS | Linux 不支持读写 ReFS |
| Windows 系统集成与启动盘 | 仅数据卷/移动镜像/VHDX；受 WinFsp 用户态切换限制，不支持作 Windows 系统启动盘 | 完整原生支持（ACL/EFS/BitLocker/启动盘） | 数据卷为主（支持 BitLocker，不支持启动盘） | 专为本地开发构建缓存优化（异步 Defender 过滤） |

## 8. 复现方式

所有对比数据与跨语言一致性验收均可通过仓库 `tests/` 下的脚本直接复现（宿主机需配置好 WSL2 `Ubuntu-24.04` 及 `var/vm.json` 指向已安装 WinFsp 2.2 的 Hyper-V Windows VM）：

```powershell
# 1. 同机 VHDX 全量 10 目标跨文件系统基准（产出 tmp/bench-compare/*.json）
.\tests\bench_fs_compare.ps1

# 2. 单独增量重跑指定目标（例如仅重测 NTFS、DevDrive 与三语言 zstd）
.\tests\bench_fs_compare.ps1 -Targets @("ntfs","refs_devdrive","btrfs_go_zstd","btrfs_csharp_zstd","btrfs_zig_zstd")

# 3. 各语言全量一致性与生态验收（以 Go 为例，可将 -Binary/-Name 替换为 csharp 或 zig）
.\tests\test_modern_btrfs.ps1 -Binary .\go\bin\btrfs-win-go.exe -Name go
.\tests\test_multidev_raid.ps1 -Binary .\go\bin\btrfs-win-go.exe -Name go
.\tests\test_phase6_ecosystem.ps1 -Binary .\go\bin\btrfs-win-go.exe -Name go
.\tests\e2e_winfsp.ps1 -Binary .\go\bin\btrfs-win-go.exe -Name go
.\tests\bench_winfsp.ps1 -Binary .\go\bin\btrfs-win-go.exe -Name go
```
