[English](BENCHMARK.md) | 简体中文 | [README](README.zh.md)

# btrfs-win 性能基准报告

本文汇总 `btrfs-win` 三套用户态 WinFsp 2.2 引擎（**Go 1.27.4**、**C# .NET 11.0.100 NativeAOT**、**Zig 0.17.1 `ReleaseFast`**）在吞吐、延迟、内存、持久性策略、方案 D 活句柄热升级以及跨文件系统对比上的实测结果。文中所有数字均直接取自自动化基准产出的原始 JSON，不同测试环境与测量口径边界均明确区分、绝不混用。

---

## 1. 结论速览与引擎选型

### `v0.3.2` 官方成品三语言核心快照（物理机 Windows Server 2025，NVMe SSD，2 GiB 动态 VHDX，`-csum blake2 -profile ssd -compress zstd`）

| 维度 | Go（`10.16 MiB`） | C# NativeAOT（`9.29 MiB`） | Zig（`4.18 MiB`） |
| --- | ---: | ---: | ---: |
| W1 256 MiB 不可压缩同步写 / 直读 (MiB/s) | 475.7 / 889.0 | 462.6 / 753.8 | **495.0** / **966.7** |
| W2 256 MiB 可压缩 `zstd` 同步写 / 直读 (MiB/s) | 953.3 / 989.5 | **1,185.2** / **1,016.7** | 636.8 / 969.8 |
| W3 4 线程混合写 / 并发元数据 P99 (MiB/s / ms) | **498.6** / **32.73** | 454.1 / 234.04 | 358.4 / 61.47 |
| W4 2,000 小文件创建 / 1,000 次大小写不敏感 `Stat` | 627.6 f/s / 113.0 ms | **676.1 f/s** / 95.3 ms | 655.8 f/s / **94.6 ms** |
| 方案 D 活句柄热升级停顿（2,007 句柄，`total_ms`） | **15.96 ms** | 24.47 ms | 29.98 ms |
| 离线 7 维 `check -data`（ms，100,352 个 BLAKE2b 扇区） | 409.9–422.4 | 348.7–379.2 | **325.8–339.0** |
| 空闲工作集 WS / 私有内存 Private (MiB) | 18.2 / 54.4 | 15.4 / **7.2** | **11.2** / 41.6 |
| 压测峰值 WS / 压测后 WS (MiB) | 462.8 / 462.8 | 444.9 / 425.7 | **238.3** / **106.1** |

**选型要点：**

- **Go（`btrfs-win-go.exe`）**在并发混合竞争中优势显著（4 线程写 `498.6 MiB/s`、并发元数据 P99 仅 `32.73 ms` / Max `53.57 ms`），同引擎 2,007 活句柄热升级停顿最短（`15.96 ms`），直读吞吐达 `889.0 / 989.5 MiB/s` 且 zstd 压缩 CPU 耗时最短（`16.3 ms`），并内置 REST API 控制面（`ui`）。
- **C# NativeAOT（`btrfs-win-csharp.exe`）**领跑 `zstd` 可压缩同步写（`1,185.2 MiB/s`）、`zstd` `NO_BUFFERING` 直读（`1,016.7 MiB/s`）、2,000 小文件创建（`676.1 f/s`）与最低空闲/热升级后私有内存（`7.2 / 10.9 MiB`），离线 `check -data` 仅需 `348.7–379.2 ms`，2,007 句柄热升级停顿 `24.47 ms`，同样内置 REST API 控制面（`ui`）。
- **Zig（`btrfs-win-zig.exe`）**单文件体积极小（`4.18 MiB`），空闲、压测峰值与压测后工作集均最低（`11.2 / 238.3 / 106.1 MiB`），全面领跑不可压缩同步写（`495.0 MiB/s`）、不可压缩直读（`966.7 MiB/s`）、离线 `check -data`（`325.8–339.0 ms`）、冷 `mkfs`/`mount`/`unmount` 与大小写不敏感 `Stat`（`94.6 ms`），且跨引擎接管停顿最短（`go -> zig` 仅 `7.11 ms`）。
- **用户态 WinFsp 与 Windows 原生内核文件系统的能力边界**：同机跨文件系统对比（第 3 节）表明，`btrfs-win` 在 Linux 6.x 无损双向互通、默认全数据校验和、透明 `zstd` 压缩（写速为 NTFS `compact /c` 的 `2.4–2.7×` 且空间再省 `65%`）、子卷快照与 Reflink 块克隆上优势明显；但在高频创建数万个极小文件的本地编译构建缓存场景下，受 WinFsp 每次 syscall 的内核/用户态切换开销限制，**ReFS DevDrive** 仍是原生内核态最快方案。

---

## 2. 三语言引擎综合基准（`v0.3.2` 官方成品，物理机 NVMe）

### 2.1 测试环境与方法学

| 项目 | 物理宿主机规格 |
| --- | --- |
| CPU | Intel Core i9-10900X @ 3.70 GHz（10 核 / 20 逻辑处理器；支持 SSE4.2、PCLMULQDQ、POPCNT、BMI1、BMI2、AVX2、FMA、ERMS、AVX-512F/CD/DQ/BW/VL/VNNI） |
| 内存 | 223.7 GiB 物理内存 |
| 操作系统 | Microsoft Windows Server 2025 Standard（`10.0.26100` / Build 26100） |
| 宿主存储 | KIOXIA KXG60ZNV1T02 1 TB NVMe SSD（GPT） |
| WinFsp 版本 | WinFsp 2.2（`2.2.26323.ada6de1`） |
| 被测成品 | GitHub Release `v0.3.2` 官方 Windows `amd64` 成品（Go 1.27.4、C# .NET 11.0.100 NativeAOT、Zig 0.17.1 `ReleaseFast`；默认 `oss` 编解码/哈希后端） |
| 卷与挂载配置 | 每引擎独立创建全新 2 GiB 动态 VHDX 挂载至 `S:`；`-csum blake2`、`-profile ssd`、`-compress zstd`、方案 D 自定义 OVERLAPPED 分发器开启、默认启用 NTFS ADS 流 |

**负载定义（`tests/benchmarks/Run-UnifiedBenchmark.ps1`）：**

- **计时隔离**：所有顺序吞吐均采用二进制 `MiB/s`（`2^20 B/s`）。期望 SHA-256 在写计时开始前预计算，直读计时器仅包裹 Win32 `ReadFile`（`FILE_FLAG_NO_BUFFERING`）系统调用，同时仍对每一块读回数据做全量逐字节 SHA-256 核验，确保无校验计算污染 I/O 吞吐。
- **W1（256 MiB 不可压缩数据）**：64 × 4 MiB 高熵随机块顺序 `WriteFile`（缓存写）+ `FlushFileBuffers`（同步写），随后执行 `FILE_FLAG_NO_BUFFERING` 直读并核验 SHA-256。主流程运行于 `-post-sb-sync on-flush`，并在全新 2 GiB VHDX 上另跑一轮 `-post-sb-sync always` 做 A/B 对照。
- **W2（256 MiB 可压缩数据）**：64 × 4 MiB 结构化 JSON 日志在 `-compress zstd` 下执行缓存写 + `FlushFileBuffers` 同步写 + `NO_BUFFERING` 直读 + SHA-256 核验。
- **W3（8 线程混合竞争）**：4 个写线程并发写入 4 × 32 MiB（共 `128 MiB`），同时 4 个元数据线程各执行 100 轮（共 `400` 轮：Create + 4 KiB 写 + Stat + Rename + Delete），记录 P50 / P99 / Max 元数据延迟。
- **W4（小文件与大小写不敏感 `Stat`）**：同目录创建并写入 2,000 个 2 KiB 小文件，随后执行 1,000 次大小写不敏感 `Stat` 压测 `WinFspDirCaseCache`。
- **活句柄热升级与 3×3 交叉体检**：W4 后持打开的活句柄（累计约 2,007 个追踪句柄）验证 `-simulate-fail` 自动回滚，随后执行不卸载盘符的方案 D 热升级并动态覆盖 `-profile hdd -post-sb-sync always`，卸载后执行 3×3 跨引擎离线 `check -data`。此外通过 `tests/contract/Run-ContractSuite.ps1 -Scenarios winfsp-cross-engine-upgrade` 实测三引擎闭环热切（`csharp -> go -> zig -> csharp`，同文件双开活句柄）。

### 2.2 二进制体积、冷启停与内存占用

| 指标 | Go 1.27.4 | C# NativeAOT | Zig 0.17.1（`ReleaseFast`） |
| --- | ---: | ---: | ---: |
| 官方 `windows-amd64` 体积 | 10.16 MiB（`10,657,280 B`） | 9.29 MiB（`9,742,848 B`） | **4.18 MiB**（`4,386,816 B`） |
| 官方 `windows-arm64` 体积 | 9.07 MiB（`9,507,328 B`） | 9.23 MiB（`9,677,824 B`） | **3.44 MiB**（`3,602,944 B`） |
| `mkfs -vhdx -size 2G -csum blake2` (ms) | 107.5 | 124.8 | **92.5** |
| 冷挂载至就绪 `mount` (ms) | 144.7 | 156.5 | **129.8** |
| 卸载 `unmount` (ms) | 253.0 | 209.1 | **199.5** |
| 空闲工作集 WS / 私有内存 Private (MiB) | 18.2 / 54.4 | 15.4 / **7.2** | **11.2** / 41.6 |
| 压测峰值工作集 WS (MiB) | 462.8 | 444.9 | **238.3** |
| 压测后 WS / Private (MiB) | 462.8 / 531.4 | 425.7 / 458.5 | **106.1** / **146.3** |
| 活句柄热升级后 WS / Private (MiB) | 22.5 / 56.8 | 20.8 / **10.9** | **15.0** / 52.1 |

### 2.3 顺序写读与透明压缩（W1 & W2）

均采集于 `-csum blake2 -profile ssd -compress zstd`（主流程 `-post-sb-sync on-flush`；`-post-sb-sync always` 对照见第 2.5 节）。

#### W1：256 MiB 不可压缩数据

| 指标 | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| 缓存写吞吐 (MiB/s) | 1,821.2 | **2,259.4** | 1,816.7 |
| 同步写吞吐（含 `FlushFileBuffers`，MiB/s） | 475.7 | 462.6 | **495.0** |
| `NO_BUFFERING` 直读吞吐 (MiB/s) | 889.0 | 753.8 | **966.7** |
| 4 KiB 熵探针跳过率 | **100%**（跳过 2,048 / 尝试 0） | **100%**（跳过 2,048 / 尝试 0） | **100%**（跳过 2,048 / 尝试 0） |
| 数据区写调用次数（`w1_data_write_calls`） | **33** | 259 | **33** |
| 提交次数 / VHDX `sync` 次数 | 5 / 6 | **4 / 5** | 5 / 9 |
| 全量 SHA-256 读回校验 | ✅ 通过 | ✅ 通过 | ✅ 通过 |

#### W2：256 MiB 高可压缩数据（`-compress zstd`）

| 指标 | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| 缓存写吞吐 (MiB/s) | 2,234.0 | **2,691.8** | 2,245.4 |
| 同步写吞吐（含 `FlushFileBuffers`，MiB/s） | 953.3 | **1,185.2** | 636.8 |
| `NO_BUFFERING` 直读吞吐 (MiB/s) | 989.5 | **1,016.7** | 969.8 |
| 压缩比（`268,435,456 B` → `8,388,608 B`） | **32.0×** | **32.0×** | **32.0×** |
| 压缩 CPU 耗时（`w2_compress_us`） | **16.3 ms**（`16,326 µs`） | 18.8 ms（`18,818 µs`） | 23.5 ms（`23,451 µs`） |
| 数据区写调用次数（`w2_data_write_calls`） | **8** | 40 | **8** |
| 全量 SHA-256 读回校验 | ✅ 通过 | ✅ 通过 | ✅ 通过 |

三套引擎在 W1 不可压缩载荷上的 4 KiB 熵探针均实现 100% 跳过、零无效 zstd 尝试；在 W2 上落盘物理字节数严格一致（均为 `8,388,608 B`，`32.0×`）。

### 2.4 并发混合竞争与小文件（W3 & W4）

| 指标 | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| **W3**：4 线程聚合写吞吐 (MiB/s) | **498.6** | 454.1 | 358.4 |
| **W3**：并发元数据延迟 P50（400 轮，ms） | 2.73 | **2.55** | 2.63 |
| **W3**：并发元数据延迟 P99（400 轮，ms） | **32.73** | 234.04 | 61.47 |
| **W3**：并发元数据延迟 Max（400 轮，ms） | **53.57** | 241.61 | 111.78 |
| **W4**：2,000 小文件创建墙钟耗时 / 速率 | 3.19 s（627.6 f/s） | **2.96 s（676.1 f/s）** | 3.05 s（655.8 f/s） |
| **W4**：2,000 小文件合并 COW 提交次数 | **2** | 3 | 3 |
| **W4**：1,000 次大小写不敏感 `Stat` 耗时 (ms) | 113.0（✅） | 95.3（✅） | **94.6**（✅） |
| **W4**：`WinFspDirCaseCache` 命中次数 / 目录扫描次数 | 8,002 / **1** | 8,426 / **1** | 6,001 / **1** |

### 2.5 持久性策略开销权衡（`-post-sb-sync` 与 `-vhdx-log`）

`btrfs-win` 将两层正交持久性策略开放给用户按介质按需选择：

1. **Btrfs 超级块刷盘策略（`-post-sb-sync always|on-flush`，默认 `always`）**：每次提交写超级块前均强制执行 `pre_sb_sync` 屏障。`always` 会在每次中间后台提交写完超级块后追加一次 `FlushFileBuffers`；`on-flush` 将该额外屏障推迟至显式 `FlushFileBuffers`、`Sync()`、卸载或热升级交接。以下为物理机 NVMe 上 256 MiB W1 不可压缩载荷 A/B 实测：

| 引擎 | `-post-sb-sync` 策略 | W1 缓存写 (MiB/s) | W1 同步写 (MiB/s) | 提交次数 | `pre_sb_sync` (µs) | `post_sb_sync` (µs) | VHDX `sync` 次数 | SHA-256 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| Go | `always`（默认） | 1,774.6 | 480.1 | 6 | 145,757 | 4,533 | 12 | ✅ |
| Go | `on-flush` | 1,821.2 | 475.7 | 5 | 154,474 | 739 | 6 | ✅ |
| C# NativeAOT | `always`（默认） | 1,998.2 | 500.4 | 5 | 147,329 | 3,846 | 10 | ✅ |
| C# NativeAOT | `on-flush` | 2,259.4 | 462.6 | 4 | 155,897 | 0 | 5 | ✅ |
| Zig | `always`（默认） | 1,869.1 | 493.1 | 5 | 120,436 | 3,842 | 11 | ✅ |
| Zig | `on-flush` | 1,816.7 | 495.0 | 5 | 145,274 | 0 | 9 | ✅ |

在本地 NVMe 上，`always` 整轮 256 MiB 写入仅增加 `3.8–4.5 ms` 的累计 `post_sb_sync` 耗时，几乎零代价获得逐事务超级块持久化；而在高延迟 HDD 或远端存储上，`on-flush` 可将 VHDX `sync` 次数最高减半。

2. **VHDX 元数据 BAT 日志化（`-vhdx-log`，`mount` 默认关闭、`vhdx compact` 默认开启）**：开启 `[MS-VHDX]` 环形日志保护后，每次分配全新 VHDX 块均需双份 Header `LogGuid` 切换与日志落盘屏障（对已分配块的稳态覆写不触碰 BAT，开销接近 0%）。独立新块分配微基准实测如下：

| 引擎 | 新块分配微基准测项 | `-vhdx-log` 关闭（默认） | `-vhdx-log` 开启 | 相对延迟倍数 |
| --- | --- | ---: | ---: | ---: |
| Go（`go/pkg/vhdx`） | 16 次新 2 MiB BAT 分配 + `Sync` | 39.01 ms/op | 237.96 ms/op | **6.10×** |
| C#（`BtrfsWin.Core`） | 动态盘 / 差分盘新块分配 | 基准 1.00× | 动态 **2.21×** / 差分 **11.3×** | **2.21× / 11.3×** |
| Zig（`zig/src/vhdx.zig`） | 32 次新块 BAT 分配 | 基准 1.00× | **2.06×** | **2.06×** |

### 2.6 方案 D 活句柄热升级与 3×3 跨引擎离线校验

#### 同引擎活句柄热升级（2,007 个活句柄，动态切 `-profile hdd -post-sb-sync always`）与自动回滚

| 指标 | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| 交接活句柄数 | 2,007 | 2,007 | 2,007 |
| 交接载荷体积（bytes） | 482,191 | 434,102 | 514,387 |
| 排空自定义 OVERLAPPED 分发器（`drain_ms`） | **2.63 ms** | 13.69 ms | 14.84 ms |
| 旧引擎刷盘关闭（`flush_close_ms`） | **0.00 ms** | 0.15 ms | 3.66 ms |
| 导出句柄 + 序列化 + 管道发送 | 3.67 ms | **1.68 ms** | 3.72 ms |
| 备进程接管（`takeover_ms`） | 13.33 ms | 10.54 ms | **8.05 ms** |
| **端到端 I/O 交接停顿（`total_ms`）** | **15.96 ms** | **24.47 ms** | **29.98 ms** |
| 含进程拉起的 CLI 墙钟总耗时 | **149.5 ms** | 196.8 ms | 150.7 ms |
| 注入失败自动回滚（`-simulate-fail`） | ✅（`118.4 ms`） | ✅（`188.2 ms`） | ✅（`150.8 ms`） |

#### 跨引擎闭环热升级（`csharp -> go -> zig -> csharp`，同文件双活句柄 + 辅助活句柄）

| 跳转方向 | 动态覆盖参数（`profile` / `post_sb_sync`） | 排空 / 刷盘关闭 | 备进程接管 | I/O 总停顿（`total_ms`） | CLI 墙钟耗时 | 活句柄连续读写核验 |
| --- | --- | ---: | ---: | ---: | ---: | :---: |
| `csharp -> go` | `hdd` / `on-flush` | 9.08 ms / 0.25 ms | 7.92 ms | **17.35 ms** | 160.72 ms | ✅ 通过 |
| `go -> zig` | `ssd` / `always` | 2.09 ms / 0.68 ms | 4.34 ms | **7.11 ms** | 96.91 ms | ✅ 通过 |
| `zig -> csharp` | `hdd` / `on-flush` | 7.09 ms / 3.92 ms | 4.70 ms | **15.86 ms** | 157.74 ms | ✅ 通过 |

三引擎闭环热切完成并卸载后，全部三套引擎离线执行 `check -data` 均返回 0 错误（C# `56.06 ms`、Go `48.89 ms`、Zig `42.51 ms`）。

#### 3×3 跨引擎离线 `check -data` 矩阵（压测后 2 GiB VHDX，100,352 个 BLAKE2b 扇区）

| 校验引擎 \ 镜像产出引擎 | C# NativeAOT VHDX | Go VHDX | Zig VHDX |
| --- | ---: | ---: | ---: |
| **Zig `check -data`** | ✅ 0 错误（**335.5 ms**） | ✅ 0 错误（**339.0 ms**） | ✅ 0 错误（**325.8 ms**） |
| **C# NativeAOT `check -data`** | ✅ 0 错误（359.7 ms） | ✅ 0 错误（379.2 ms） | ✅ 0 错误（348.7 ms） |
| **Go `check -data`** | ✅ 0 错误（418.4 ms） | ✅ 0 错误（422.4 ms） | ✅ 0 错误（409.9 ms） |

---

## 3. 跨文件系统参照：`btrfs-win` vs NTFS / ReFS / ReFS DevDrive

为衡量用户态 WinFsp Btrfs 与 Windows 原生内核态文件系统的相对位置，以下 10 目标对比采集于独立的 **Hyper-V Windows Server 2025 虚拟机**（Build 26100，2 vCPU / 4 GiB RAM，宿主 Intel Core i9-10900X，Windows Defender 实时防护默认开启，WinFsp `2.2.26323.ada6de1`）。全部目标逐一创建全新动态 VHDX 挂载至 `Z:`（NTFS/ReFS/ReFS Integrity/Btrfs 为 2 GiB，ReFS DevDrive 受最小卷限制为 50 GiB；Btrfs 组格式化采用 `crc32c`、`DATA|SINGLE`、`METADATA|DUP`）。

**四项必须区分的测量口径边界（请勿与第 2 节物理机数据混比）：**

1. **二进制吞吐单位 `MiB/s`（`2^20 B/s`）**：第 3.1 与 3.2 节吞吐统一按 `bytes / 1,048,576 / seconds` 计算。
2. **`NO_BUFFERING` 直读路径差异（`*`）**：原生内核文件系统（NTFS/ReFS/DevDrive）的 `FILE_FLAG_NO_BUFFERING` 直穿 `vhdmp.sys` 与虚拟 SCSI（顺序直读稳定在 `205–218 MiB/s`、4K 直读 `4.9k–5.0k IOPS`）；用户态 `btrfs-win` 绕过 WinFsp 层 Cache Manager 后，后端 `.vhdx` 句柄仍会命中虚拟机内 NTFS 页缓存与 B-tree LRU 缓存，因此其直读列反映的是 WinFsp IPC + B-tree 查找 + 校验/解压通路极限，而非物理块设备直穿吞吐。
3. **`RandR4K_Cached` 连续测试缓存驱逐效应（`*`）**：本套件紧接 `NO_BUFFERING` 读之后执行无预读 4K 随机读，原生 NTFS/ReFS 在处理 `NO_BUFFERING` 时会清空该文件 Cache Manager 映射（实测 `5.0k–6.0k IOPS`；不先触发 `NO_BUFFERING` 驱逐时同机 NTFS 热读为 `207,749 IOPS`、WinFsp `memfs` 为 `220,953 IOPS`），而 WinFsp 保留了前期页缓存（`231k–246k IOPS`）。
4. **在线卷差值与离线物理增量口径**：第 3.2 节克隆空间增量由克隆前后在线调用 `GetDiskFreeSpaceExW` 测得（ReFS 块克隆仅耗 `2.96–7.11 ms`，但即时卷级已用配额仍计入约 32 MiB；Btrfs 6 组中 5 组为 `0 B`、`btrfs_zig_zstd` 样本为 `32,768 B`）；可压缩文本写入的 Btrfs 占用空间则由卸载后超级块物理 `BytesUsed` 差值精确测得（三语言均为 `2,195,456 B`）。

### 3.1 顺序、随机、4 线程并发读与 500×1 KiB 元数据对比

`SeqW`：32 MiB 不可压缩写 + `Flush(true)`；`ColdR`：重挂/卸载清缓存后冷读；`CacheR`：热读；`DirR`：`NO_BUFFERING` 64 KiB 直读；`RandW4K`：2,000 次 4 KiB 随机覆写 + `Flush(true)`；`Conc4T`：4 线程各读 32 MiB 并发读。

| 目标 | SeqW (MiB/s) | ColdR (MiB/s) | CacheR (MiB/s) | DirR* (MiB/s) | RandW4K (IOPS) | Conc4T 热读 / 直读* (MiB/s) | 500×1K 创建 / 读回 / 删除 (ops/s) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `ntfs` | **659.37** | 467.37 | **4,623.88** | 217.72 | 19,380.6 | 2,024.4 / 344.3 | 4,914 / 1,349 / 7,624 |
| `refs` | 619.21 | 446.93 | 4,499.82 | 217.55 | 19,008.3 | 1,618.7 / 240.4 | 8,096 / 1,313 / 9,190 |
| `refs_integrity` | 460.53 | 370.01 | 4,593.61 | 205.34 | 12,969.8 | 1,731.3 / 263.3 | 8,996 / 1,318 / 9,421 |
| `refs_devdrive` | 548.90 | 528.85 | 2,213.11 | 211.62 | 22,125.4 | 1,765.2 / 222.8 | **11,815** / **13,651** / **18,961** |
| `btrfs_go` | 231.85 | 463.21 | 3,918.11 | 560.34 | **30,534.6** | 4,966.0 / 927.4 | 762 / 5,117 / 6,485 |
| `btrfs_go_zstd` | 187.72 | 507.37 | 4,375.65 | 576.12 | 28,779.9 | 6,338.4 / 924.6 | 748 / 5,349 / 6,875 |
| `btrfs_csharp` | 244.64 | 535.88 | 4,373.08 | 650.65 | 19,222.6 | 5,385.8 / 1,159.3 | 737 / 5,473 / 6,901 |
| `btrfs_csharp_zstd` | 210.43 | 536.02 | 4,459.68 | 657.26 | 21,887.3 | 6,192.6 / **1,162.0** | 751 / 5,831 / 7,254 |
| `btrfs_zig` | 221.53 | 552.50 | 4,118.25 | 642.90 | 22,219.1 | 5,791.4 / 1,076.7 | 624 / 5,868 / 2,469 |
| `btrfs_zig_zstd` | 189.19 | **559.74** | 4,280.13 | **664.10** | 20,670.0 | **6,350.8** / 1,050.1 | 617 / 5,940 / 2,369 |

### 3.2 透明压缩与 Reflink 块克隆对比（32 MiB）

| 目标 | 32 MiB 可压缩写速 (MiB/s) | 物理空间占用 / 压缩比 | 32 MiB 克隆机制与耗时 | 在线克隆卷差值 |
| --- | ---: | ---: | --- | ---: |
| `ntfs`（默认） | **863.77** | 32.00 MiB / 1.00× | `File.Copy`（45.42 ms） | +32.00 MiB |
| `ntfs`（`compact /c` LZNT1） | 92.69 | 6.00 MiB / 5.33× | — | — |
| `refs` | 534.58 | 32.00 MiB / 1.00× | `FSCTL_DUPLICATE_EXTENTS`（**2.96 ms**） | 约 32 MiB（见口径 #4） |
| `refs_integrity` | 505.04 | 32.00 MiB / 1.00× | `FSCTL_DUPLICATE_EXTENTS`（4.96 ms） | 约 32 MiB（见口径 #4） |
| `refs_devdrive` | 557.82 | 32.00 MiB / 1.00× | `FSCTL_DUPLICATE_EXTENTS`（7.11 ms） | 约 32 MiB（见口径 #4） |
| `btrfs_go`（`-compress zstd`） | 220.09 | **2.09 MiB / 15.28×**（`2,195,456 B`） | `IOCTL_BTRFS_CLONE_RANGE`（11.29 ms） | **0 B** |
| `btrfs_csharp`（`-compress zstd`） | 245.78 | **2.09 MiB / 15.28×**（`2,195,456 B`） | `IOCTL_BTRFS_CLONE_RANGE`（13.41 ms） | **0 B** |
| `btrfs_zig`（`-compress zstd`） | **252.10** | **2.09 MiB / 15.28×**（`2,195,456 B`） | `IOCTL_BTRFS_CLONE_RANGE`（41.84 ms） | 32,768 B |

启用 `-compress zstd` 后，`btrfs-win` 写入可压缩文本日志的速度达到 NTFS `compact /c` 的 **2.4–2.7×**，同时物理空间再省 **65%**（`2.09 MiB` vs `6.00 MiB`；ReFS 全系不支持透明压缩，实占 `32.00 MiB`）。

### 3.3 Windows Defender 默认实时防护 vs 按需排除实测对照

`btrfs-win` 绝不自动修改 Windows Defender 策略；如需降低防病毒扫描抖动，仅由用户通过 `defender add -confirm` 按需显式开启，并可随时 `defender remove` 撤销。以下在同机 Hyper-V 虚拟机上以 `btrfs-win-go.exe` 实测（32 MiB 顺序写读 + 500×1 KiB 小文件）：

| 场景与排除策略 | 32 MiB 顺序写 (MiB/s) | 32 MiB 热读 (MiB/s) | 500×1K 创建 (ops/s / ms) | 500×1K 读回 (ops/s) | 500×1K 删除 (ops/s) |
| --- | ---: | ---: | ---: | ---: | ---: |
| 冷启动首轮 — 默认无排除 | 244.69 | 3,074.47 | 148.9 / 3,357.1 ms | 6,729.5 | 6,382.9 |
| 冷启动首轮 — 排除 `Z:\` | 215.39 | 2,872.22 | 612.1 / 816.9 ms | 6,894.7 | 6,837.0 |
| 冷启动首轮 — 排除 `btrfs-win-go.exe` | 232.37 | 2,881.61 | **772.5** / **647.2 ms** | 5,568.0 | 6,756.0 |
| 冷启动首轮 — 排除 `Z:\` + 进程 | 240.74 | 3,156.85 | 764.7 / 653.8 ms | **7,878.5** | 6,500.4 |
| 热稳态 — 默认无排除 | 239.88 | 3,023.23 | 701.8 / 712.5 ms | 6,993.8 | 6,512.2 |
| 热稳态 — 排除 `Z:\` | 219.40 | **3,135.56** | **780.3** / **640.8 ms** | 7,153.9 | **6,870.3** |
| 热稳态 — 排除 `btrfs-win-go.exe` | **247.46** | 2,874.49 | 765.2 / 653.4 ms | 5,711.8 | 6,488.2 |
| 热稳态 — 排除 `Z:\` + 进程 | 228.43 | 3,045.47 | 715.6 / 698.8 ms | **7,650.7** | 6,429.9 |

按需排除可消除冷启动首轮突发扫描带来的 **4.1–5.2×** 小文件创建抖动；而在热稳态下性能主要由 WinFsp IPC 决定，保持 Defender 默认开启与排除后的创建速率差距仅约 11%。

### 3.4 架构天花板参照：WinFsp `memfs` 与原生内核态只读原型（`kernel/btrfskm.sys`）

1. **WinFsp 官方纯内存盘 `memfs`（同机 2 vCPU / 4 GiB 虚拟机，无磁盘 I/O、无校验和）**：`DirR = 599.28 MiB/s`、`CacheR = 3,410.75 MiB/s`、`RandR4K Dir = 11,486 IOPS`、`RandR4K Cch = 220,953 IOPS`、`500×1K Create = 671.5 ops/s`。`btrfs-win` 在带完整 B-tree 与 CRC32C 校验下读与小文件创建吞吐已追平甚至超过 `memfs`，表明剩余用户态天花板位于 WinFsp 内核/用户态 IPC 边界。
2. **原生 Windows 内核态只读原型（`kernel/btrfskm.sys`，4 vCPU / 8 GiB Windows Server 2025 虚拟机，集成 `CcCopyRead` 与 `FsRtlCopyRead` FastIo）**：

| 指标（4 vCPU / 8 GiB 虚拟机） | `kernel/btrfskm.sys` 实测 | 同机 NTFS 相对占比 | 说明 |
| --- | ---: | ---: | --- |
| 顺序热读 | 4,832 MiB/s | **104%** | 511/511 文件 SHA-256 校验通过，0 BSOD |
| 4 线程并发热读 | 12,441 MiB/s | **105%** | 共享锁 B-tree LRU 热路径 |
| 4K 随机 FastIo 读 | 285.6k IOPS | **96.7%** | 直接命中 `FsRtlCopyRead`，零用户态切换 |

3. **原生 Btrfs DevDrive 实机验证（`kernel/btrfskm.sys`，默认严格关闭、按需开启）**：在 Windows Server 2025 Build 26100 实机证实，`FltMgr` 与 `fsutil devdrv` 原生接纳 `FileSystemName = "Btrfs"` 为 `Trusted DevDrive` 并自动剥离非防病毒过滤驱动 `FileInfo`。500 个小文件冷挂载 A/B/A/B 交替实测：

| 500 小文件（冷挂载 A/B/A/B） | 普通 Btrfs 卷（A 轮） | 原生 Btrfs DevDrive（B 轮） | 实测提速 |
| --- | ---: | ---: | ---: |
| `GetFileAttributesExW`（`Stat`） | 5.58 ms / 5.22 ms | **3.21 ms / 3.29 ms** | **+58.9% ~ +73.5%** |
| `CreateFile + ReadFile` | 24.27 ms / 22.28 ms | **17.16 ms / 18.83 ms** | **+18.3% ~ +41.4%** |

### 3.5 与 Windows 原生文件系统的能力边界简表

| 维度 | `btrfs-win`（用户态 WinFsp） | NTFS | ReFS / ReFS DevDrive |
| --- | --- | --- | --- |
| 数据完整性保护 | 默认全数据+元数据校验和（4 种算法）+ 在线 `scrub` | 仅元数据日志 | 默认仅元数据；数据 Integrity 需手动开启（DevDrive 默认关闭） |
| 透明压缩与快照 | 透明 `zstd`/`zlib`/`lzo` + 子卷与 O(1) RW/RO 快照 | 仅 LZNT1 / WOF；仅卷级 VSS | 无透明压缩；无子卷 |
| Linux 双向互通 | 原生逐字节兼容 Linux 6.18 + 增量 `send`/`receive` | 仅基础读写（`ntfs3`/`ntfs-3g`） | Linux 不支持 |
| Windows 最佳定位 | 移动卷/VHDX 数据盘、BitLocker 承载的 Btrfs 容器、跨系统交换、压缩归档、可热升级挂载 | Windows 系统启动盘与通用本地盘 | 本地高频极小文件编译构建缓存（DevDrive） |

---

## 4. 复现指南

以下脚本均可在 Windows 仓库根目录直接执行（请勿指定生产盘符）：

```powershell
# 1. 三语言统一宿主机黑盒基准（256 MiB W1/W2、W3 8T 混合、W4 2k 小文件、-post-sb-sync A/B、方案 D 热升级、3×3 check -data）
.\tests\benchmarks\Run-UnifiedBenchmark.ps1 `
  -Engines @(
    "csharp=C:\opt\btrfs-win\releases\v0.3.2\btrfs-win-csharp-windows-amd64.exe",
    "go=C:\opt\btrfs-win\releases\v0.3.2\btrfs-win-go-windows-amd64.exe",
    "zig=C:\opt\btrfs-win\releases\v0.3.2\btrfs-win-zig-windows-amd64.exe"
  ) `
  -JsonOut .\bench_v032.json

# 2. 全量 7 场景黑盒契约验收（含同引擎与三引擎闭环活句柄热升级）
.\tests\contract\Run-ContractSuite.ps1 `
  -RequireWinFsp `
  -Engines @(
    "csharp=C:\opt\btrfs-win\releases\v0.3.2\btrfs-win-csharp-windows-amd64.exe",
    "go=C:\opt\btrfs-win\releases\v0.3.2\btrfs-win-go-windows-amd64.exe",
    "zig=C:\opt\btrfs-win\releases\v0.3.2\btrfs-win-zig-windows-amd64.exe"
  ) `
  -JsonOut .\contract_v032.json

# 3. 10 目标 Hyper-V 跨文件系统对比基准（btrfs-win vs NTFS / ReFS / ReFS Integrity / ReFS DevDrive）
.\tests\bench_fs_compare.ps1
```
