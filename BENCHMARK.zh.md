[English](BENCHMARK.md) · **简体中文** | [概览](README.zh.md) · [使用与运维指南](docs/user-guide.zh.md) · [架构与验证](docs/architecture.zh.md) · [与 WinBtrfs 对比](docs/vs-winbtrfs.zh.md) · **性能基准**

# btrfs-win 性能基准报告

本文汇总 `btrfs-win` 三套用户态 WinFsp 2.2 引擎（**Go 1.27.4**、**C# .NET 11.0.100 NativeAOT**、**Zig 0.17.1 `ReleaseFast`**）在吞吐、延迟、内存、持久性策略、保句柄在线热升级以及跨文件系统对比上的实测结果。文中所有数字均直接取自自动化基准产出的原始 JSON，不同测试环境与测量口径边界均明确区分、绝不混用。

---

## 1. 结论速览与引擎选型

### `v0.3.5` 官方成品三语言核心快照（物理机 Windows Server 2025，NVMe SSD，2 GiB 动态 VHDX，`-csum blake2 -profile ssd -compress zstd`，Windows Defender 实时防护默认开启）

| 维度 | Go（`10.17 MiB`） | C# NativeAOT（`9.33 MiB`） | Zig（`4.20 MiB`） |
| --- | ---: | ---: | ---: |
| W1 256 MiB 不可压缩同步写 / 直读 (MiB/s) | 500.5 / **895.8** | 432.2 / 889.6 | **503.0** / 787.2 |
| W2 256 MiB 可压缩 `zstd` 同步写 / 直读 (MiB/s) | 1,015.7 / **914.8** | **1,081.3** / 899.0 | 984.4 / 769.8 |
| W3 4 线程混合写 / 并发元数据 P99 (MiB/s / ms) | **520.2** / 28.81 | 510.4 / 187.91* | 509.0 / **19.57** |
| W4 2,000 小文件创建 / 1,000 次大小写不敏感 `Stat` | 543.4 f/s / 106.7 ms | **595.5 f/s** / **93.2 ms** | 543.3 f/s / 194.9 ms |
| 保句柄在线热升级停顿（2,007 追踪句柄，`total_ms`） | 19.63 ms | **13.12 ms** | 15.42 ms |
| 离线全量 `check -data`（ms，100,352 个 BLAKE2b 扇区 / 392 MiB） | 422.4–641.2 | **393.4–489.8** | 403.6–474.0 |
| 空闲工作集 WS / 私有内存 Private (MiB) | 18.2 / 54.2 | 15.4 / **7.2** | **11.4** / 42.4 |
| 压测峰值 WS / 压测后 WS (MiB) | 440.1 / 440.1 | 441.7 / 406.6 | **303.1** / **235.7** |

*\* 表 1 汇总 `v0.3.5` 统一基准单次运行结果（`runId=20261210-235757-9fba2f`，`metrics_stale=false`，Windows Defender 实时防护开启、`defender_bench_excluded=false`）。W3 中 C# 的 4 个慢样本（`>= 40 ms`）各自出现在线程本地 `round=10`（`187.9–196.7 ms`），而针对全部 400 轮分别统计的分步骤 P99 为 `Create+Write=8.14 ms`、`Stat=0.03 ms`、`Move=6.16 ms`、`Delete=3.78 ms`（详见第 2.7 节）。*

**选型要点：**

- **Go（`btrfs-win-go.exe`）**领跑 W1/W2 双项 `NO_BUFFERING` 直读（`895.8 / 914.8 MiB/s`）、最快 `zstd` 压缩 CPU 耗时（`16.3 ms`）、4 线程混合写（`520.2 MiB/s`）与稳健并发元数据尾延迟（P99 `28.81 ms`，仅 1 轮 `>= 40 ms`）、最快自动回滚（`124.9 ms`），并具备零 CGO 纯静态构建与内置 REST API 控制面（`ui`）。
- **C# NativeAOT（`btrfs-win-csharp.exe`）**领跑 `zstd` 可压缩同步写（`1,081.3 MiB/s`）、2,000 小文件创建（`595.5 f/s`）、1,000 次大小写不敏感 `Stat`（`93.2 ms`）、最短同引擎活句柄热升级停顿（`13.12 ms`）、最低空闲/热切后私有内存（`7.2 / 10.9 MiB`）与最快离线 `check -data`（`393.4–489.8 ms`），同时内置 REST API 控制面（`ui`）。
- **Zig（`btrfs-win-zig.exe`）**单文件体积最小（`amd64` `4.20 MiB` / `arm64` `3.45 MiB`），空闲/峰值/压测后工作集最低（`11.4 / 303.1 / 235.7 MiB`），领跑不可压缩同步写（`503.0 MiB/s`），W3 全程 **0 慢轮**（P99 `19.57 ms` / Max `31.71 ms`），同引擎热切停顿为 `15.42 ms`，跨引擎接管停顿最短（`go -> zig` 仅 `10.23 ms`）。
- **系统边界**：在同一 NVMe 宿主机上（独立裸 NTFS 探针：同步写 `987.3 MiB/s`、直读 `1,827.6 MiB/s`），三套引擎在全扇区 BLAKE2b + COW + 动态 VHDX 屏障下的不可压缩同步写达裸 NTFS 的 `44–51%`（`432.2–503.0 MiB/s`），开启 `zstd` 后与裸 NTFS 持平或反超（`984.4–1,081.3 MiB/s`）。W4 小文件中两段应用墙钟（`2,000 文件 + 1,000 Stat`）减去选定 13 项已计时 WinFsp 回调累计和的算术残差占 `76.4–88.0%`（第 2.7 节）；对于高频极小文件本地构建缓存，**ReFS DevDrive** 仍是原生内核态最快方案（第 3 节）。

---

## 2. 三语言引擎综合基准（`v0.3.5` 官方成品，物理机 NVMe）

### 2.1 测试环境、数据来源与方法学

| 项目 | 物理宿主机规格 |
| --- | --- |
| CPU | Intel Core i9-10900X @ 3.70 GHz（10 核 / 20 逻辑处理器；支持 SSE4.2、PCLMULQDQ、POPCNT、BMI1、BMI2、AVX2、FMA、ERMS、AVX-512F/CD/DQ/BW/VL/VNNI） |
| 内存 | 223.7 GiB 物理内存 |
| 操作系统 | Microsoft Windows Server 2025 Standard（`10.0.26100` / Build 26100） |
| 宿主存储（`C:`） | KIOXIA KXG60ZNV1T02 1 TB NVMe SSD（GPT） |
| WinFsp 版本 | WinFsp 2.2（`2.2.26323.ada6de1`） |
| 被测成品（`v0.3.5` `windows-amd64`） | Go 1.27.4（`f4e3516060bcb81b77ed1883cc427ce51e8c22d9fa47fb52f0f829cc68c20240`）、C# .NET 11.0.100 NativeAOT（`7b092f0e40e0b3a572dcba03aac6a8eb3558a55cab92cd34811d9a39503fe732`）、Zig 0.17.1 `ReleaseFast`（`2cb78052b02e20aa64134817882811bb6bedd6b618adfbc472a3e35b66c82b34`）；默认 `oss` 编解码/哈希后端 |
| 卷与挂载配置 | 每引擎独立创建全新 2 GiB 动态 VHDX 挂载至 `S:`；`-csum blake2`、`-profile ssd`、`-compress zstd`、自定义 OVERLAPPED 热升级分发器开启、默认启用 NTFS ADS 流 |
| Defender 状态 | Windows Defender 实时防护开启（`defender_realtime_protection=true`）；`defender_bench_excluded=false` 仅表示本次运行未额外新增临时排除（未假定宿主机不存在既有预存排除）。`Run-UnifiedBenchmark.ps1` 亦提供显式 opt-in 开关 `-ExcludeBenchmarkDriveFromDefender`（需管理员权限），移除后会重读 `(Get-MpPreference).ExclusionPath` 验证并输出 `defender_exclusions_restored_verified`。 |

**第 2 节 4 项独立数据来源（各表口径分列，绝不跨源混拼）：**

1. **`v0.3.5` 统一基准 JSON（`runId=20261210-235757-9fba2f`）**：覆盖 §1、§2.2、§2.3、§2.4、§2.5（`-post-sb-sync` A/B）、§2.6（同引擎热升级与 3×3 `check -data`）以及 §2.7（W1/W2/W3/W4 同轮子阶段拆账）。
2. **`v0.3.5` 跨引擎契约 JSON（`Run-ContractSuite.ps1 -Scenarios winfsp-cross-engine-upgrade`）**：覆盖 §2.6 三引擎闭环热升级（`csharp -> go -> zig -> csharp`）与卸载后 `check -data`。
3. **同机 `C:` NVMe 宿主机裸 NTFS 探针（`2026-12-10T15:59:10Z`）**：覆盖 §2.7 裸 NTFS 256 MiB 缓存写、同步写与 `NO_BUFFERING` 直读基线。
4. **独立新块分配微基准**：覆盖 §2.5 `-vhdx-log` 新块 BAT 分配相对延迟表（按各语言模块独立测量）。

**负载定义（`tests/benchmarks/Run-UnifiedBenchmark.ps1`）：**

- **计时隔离与快照新鲜度检测**：所有顺序吞吐均采用二进制 `MiB/s`（`2^20 B/s`）。期望 SHA-256 在写计时前预计算，直读计时器仅包裹 Win32 `ReadFile`（`FILE_FLAG_NO_BUFFERING`）系统调用，同时仍逐块做全量 SHA-256 核验。快照新鲜度（`LastWriteTimeUtc > phase_end` 与写回队列排空）仅在指定采样点（排空后 / 操作完成后）检查（W1 主流程与 A/B 的起始基线仅等待可读快照）；超时且已有可读快照时标记 `metrics_stale=true`（本文仅采纳 `metrics_stale=false` 样本），若始终未能读到有效快照则直接报错失败。
- **W1（256 MiB 不可压缩数据）**：64 × 4 MiB 高熵随机块顺序 `WriteFile`（缓存写）+ `FlushFileBuffers`（同步写），随后执行 `FILE_FLAG_NO_BUFFERING` 直读并核验 SHA-256。主流程运行于 `-post-sb-sync on-flush`，并在全新 2 GiB VHDX 上另跑一轮 `-post-sb-sync always` 做 A/B 对照。
- **W2（256 MiB 可压缩数据）**：64 × 4 MiB 结构化 JSON 日志在 `-compress zstd` 下执行缓存写 + `FlushFileBuffers` 同步写 + `NO_BUFFERING` 直读 + SHA-256 核验。
- **W3（8 线程混合竞争）**：4 个写线程并发写入 4 × 32 MiB（共 `128 MiB`），同时 4 个元数据线程各执行 100 轮（共 `400` 轮），记录每轮 4 个步骤（`Create+Write`、`Stat`、`Move`、`Delete`）的分项延迟与慢轮（`>= 40 ms`）明细。
- **W4（小文件与大小写不敏感 `Stat`）**：同目录创建并写入 2,000 个 2 KiB 小文件，随后执行 1,000 次大小写不敏感 `Stat` 压测 `WinFspDirCaseCache`，汇总选定 13 项已计时 WinFsp 回调耗时（三套引擎实际导出 15 项回调计时，另含 `rename` 与 `can_delete_or_set_delete`）并如实记录原始算术残差（`wall - sum(选定 13 项回调)`，不做截断掩盖）。
- **活句柄热升级与 3×3 交叉体检**：W4 后测试脚本持续持有 **1** 个应用层验证文件句柄（引擎向备进程交接 **2,007** 条追踪句柄记录），先验证 `-simulate-fail` 自动回滚，再执行不卸载盘符的保句柄热升级（动态覆盖 `-profile hdd -post-sb-sync always`）并在跨 PID 切换前后经同一句柄连续写入校验，卸载后执行 3×3 跨引擎离线 `check -data`。此外通过 `Run-ContractSuite.ps1 -Scenarios winfsp-cross-engine-upgrade` 实测三引擎闭环热切（`csharp -> go -> zig -> csharp`，持续持有 **3** 个应用层活句柄：同文件双开 + 1 个辅助句柄）。

### 2.2 二进制体积、冷启停与内存占用

| 指标 | Go 1.27.4 | C# NativeAOT | Zig 0.17.1（`ReleaseFast`） |
| --- | ---: | ---: | ---: |
| 官方 `windows-amd64` 体积 | 10.17 MiB（`10,665,472 B`） | 9.33 MiB（`9,788,416 B`） | **4.20 MiB**（`4,403,200 B`） |
| 官方 `windows-arm64` 体积 | 9.07 MiB（`9,515,520 B`） | 9.27 MiB（`9,718,784 B`） | **3.45 MiB**（`3,615,744 B`） |
| `mkfs -vhdx -size 2G -csum blake2` (ms) | **115.5** | 123.5 | 152.7 |
| 冷挂载至就绪 `mount` (ms) | 139.0 | 145.8 | **129.8** |
| 卸载 `unmount` (ms) | 311.8 | 258.9 | **252.8** |
| 空闲工作集 WS / 私有内存 Private (MiB) | 18.2 / 54.2 | 15.4 / **7.2** | **11.4** / 42.4 |
| 压测峰值工作集 WS (MiB) | 440.1 | 441.7 | **303.1** |
| 压测后 WS / Private (MiB) | 440.1 / 476.6 | 406.6 / 440.1 | **235.7** / **278.1** |
| 活句柄热升级后 WS / Private (MiB) | 22.6 / 58.5 | 20.8 / **10.9** | **15.1** / 52.7 |

### 2.3 顺序写读与透明压缩（W1 & W2）

以下主表 W1–W4 与子阶段数据来自统一基准单次运行 `20261210-235757-9fba2f`（`-csum blake2 -profile ssd -compress zstd`，主流程 `-post-sb-sync on-flush`；各独立来源分工见第 2.1 节，`-post-sb-sync always` 对照见第 2.5 节）。

#### W1：256 MiB 不可压缩数据

| 指标 | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| 缓存写吞吐 (MiB/s) | **2,103.4** | 1,307.1 | 2,062.3 |
| 同步写吞吐（含 `FlushFileBuffers`，MiB/s） | 500.5 | 432.2 | **503.0** |
| `NO_BUFFERING` 直读吞吐 (MiB/s) | **895.8** | 889.6 | 787.2 |
| 直读耗时拆账：`wall` = `cb_read` + 未归因残差 (ms) | **285.8** = **211.1** + 74.7 | 287.8 = 219.2 + **68.6** | 325.2 = 224.9 + 100.3 |
| 同轮写子阶段：`csum` / `data_write` / `tree_write` / `pre_sb_sync` (ms) | 32.3 / **143.3** / **6.0** / 155.3 | 32.1 / 148.1 / 13.1 / **155.2** | **29.6** / 146.4 / 6.5 / 161.2 |
| 同轮 VHDX：`blocks_allocated` / `alloc_flush` / `bat_flush` / `sync_calls` | 8 / 150.5 ms / 4.7 ms / **6** | 8 / 151.0 ms / 4.2 ms / **6** | 8 / **148.2 ms** / **3.2 ms** / 10* |
| 4 KiB 熵探针跳过率 | **100%**（跳过 2,048 / 尝试 0） | **100%**（跳过 2,048 / 尝试 0） | **100%**（跳过 2,048 / 尝试 0） |
| 逻辑数据区写调用次数（`w1_data_write_calls`）* | 33 | 260 | 33 |
| 提交次数 / 全量 SHA-256 读回校验 | 5 / ✅ 通过 | 5 / ✅ 通过 | 5 / ✅ 通过 |

*\* `w1_data_write_calls` 反映引擎内部逻辑写段粒度（C# 为 1 MiB 分段，Go/Zig 为 8 MiB 合并段），不等同于物理 NVMe I/O 次数；Zig `10` vs `6` 的 4 次 `vhdx.sync_calls` 差额与空显式 flush 等路径相关，但仅凭聚合计数无法把全部差额归因于单一分支。*

#### W2：256 MiB 高可压缩数据（`-compress zstd`）

| 指标 | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| 缓存写吞吐 (MiB/s) | 2,326.6 | 2,744.8 | **2,759.5** |
| 同步写吞吐（含 `FlushFileBuffers`，MiB/s） | 1,015.7 | **1,081.3** | 984.4 |
| `NO_BUFFERING` 直读吞吐 (MiB/s) | **914.8** | 899.0 | 769.8 |
| 直读耗时拆账：`wall` = `cb_read` + 未归因残差 (ms) | **279.8** = **201.3** + 78.5 | 284.8 = 222.1 + **62.6** | 332.6 = 238.6 + 93.9 |
| 压缩比（`268,435,456 B` → `8,388,608 B`） | **32.0×** | **32.0×** | **32.0×** |
| 压缩 CPU 耗时（`w2_compress_us`） | **16.3 ms**（`16,251 µs`） | 16.9 ms（`16,918 µs`） | 40.0 ms（`39,957 µs`） |
| 逻辑数据区写调用次数（`w2_data_write_calls`） | **8** | 40 | 10 |
| 全量 SHA-256 读回校验 | ✅ 通过 | ✅ 通过 | ✅ 通过 |

### 2.4 并发混合竞争与小文件（W3 & W4）

| 指标 | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| **W3**：4 线程聚合写吞吐 (MiB/s) | **520.2** | 510.4 | 509.0 |
| **W3**：并发元数据延迟 P50 / P99 / Max（400 轮，ms） | 2.71 / 28.81 / 45.13 | 2.63 / 187.91 / 196.68 | **2.57** / **19.57** / **31.71** |
| **W3**：慢轮次数 `>= 40 ms`（`w3_slow_round_count`） | 1 | 4（各自在线程本地 `round=10`） | **0** |
| **W3**：全部 400 轮分步骤 P99 `Create+Write` / `Stat` / `Move` / `Delete` (ms) | **3.54** / 0.03 / 10.19 / 13.80 | 8.14 / 0.03 / **6.16** / 3.78 | 7.15 / 0.03 / 12.09 / **3.22** |
| **W4**：2,000 小文件创建墙钟耗时 / 速率 | 3.68 s（543.4 f/s） | **3.36 s（595.5 f/s）** | 3.68 s（543.3 f/s） |
| **W4**：2,000 小文件合并 COW 提交次数 | 2 | **1** | 4 |
| **W4**：1,000 次大小写不敏感 `Stat` 耗时 (ms) | 106.7（✅） | **93.2**（✅） | 194.9（✅） |
| **W4**：选定 13 项已计时 WinFsp 回调总和（`w4_engine_total_cb_ms`） | 892.8 ms（`create=215.0`、`write=123.4`） | **412.6 ms**（`create=221.8`、`write=18.6`） | 728.0 ms（`create=222.9`、`write=212.5`） |
| **W4**：算术残差（`wall - sum(选定 13 项回调)`，ms / `%`） | 2,894.3 ms（`76.4%`） | 3,039.1 ms（`88.0%`） | 3,148.0 ms（`81.2%`） |
| **W4**：`WinFspDirCaseCache` 命中次数 / 目录扫描次数 | 8,002 / **1** | 8,292 / **1** | 6,001 / **1** |

### 2.5 持久性策略开销权衡（`-post-sb-sync` 与 `-vhdx-log`）

`btrfs-win` 将两层正交持久性策略开放给用户按介质按需选择：

1. **Btrfs 超级块刷盘策略（`-post-sb-sync always|on-flush`，默认 `always`）**：每次提交写超级块前均强制执行 `pre_sb_sync` 屏障。`always` 会在每次中间后台提交写完超级块后追加一次 `FlushFileBuffers`；`on-flush` 将该额外屏障推迟至显式 `FlushFileBuffers`、`Sync()`、卸载或热升级交接。以下为同轮 `v0.3.5` 物理机 NVMe 上 256 MiB W1 不可压缩载荷 A/B 实测：

| 引擎 | `-post-sb-sync` 策略 | W1 缓存写 (MiB/s) | W1 同步写 (MiB/s) | 提交次数 | `pre_sb_sync` (µs) | `post_sb_sync` (µs) | VHDX `sync` 次数 | SHA-256 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| Go | `always`（默认） | 1,847.7 | 482.3 | 6 | 164,337 | 4,323 | 12 | ✅ |
| Go | `on-flush` | 2,103.4 | 500.5 | 5 | 155,271 | 319 | 6 | ✅ |
| C# NativeAOT | `always`（默认） | 2,080.0 | 495.6 | 5 | 166,163 | 4,146 | 10 | ✅ |
| C# NativeAOT | `on-flush` | 1,307.1 | 432.2 | 5 | 155,239 | 0 | 6 | ✅ |
| Zig | `always`（默认） | 1,677.9 | 462.2 | 5 | 166,059 | 4,083 | 10 | ✅ |
| Zig | `on-flush` | 2,062.3 | 503.0 | 5 | 161,240 | 812 | 10 | ✅ |

在本地 NVMe 上，`always` 整轮 256 MiB 写入仅增加 `4.1–4.3 ms` 的累计 `post_sb_sync` 耗时，几乎零代价获得逐事务超级块持久化；而在高延迟 HDD 或远端存储上，`on-flush` 可减少额外刷盘屏障。

2. **VHDX 元数据 BAT 日志化（`-vhdx-log`，`mount` 默认关闭、`vhdx compact` 默认开启）**：开启 `[MS-VHDX]` 环形日志保护后，每次分配全新 VHDX 块均需双份 Header `LogGuid` 切换与日志落盘屏障（对已分配块的稳态覆写不触碰 BAT，开销接近 0%）。独立新块分配微基准实测如下：

| 引擎 | 新块分配微基准测项 | `-vhdx-log` 关闭（默认） | `-vhdx-log` 开启 | 相对延迟倍数 |
| --- | --- | ---: | ---: | ---: |
| Go（`go/pkg/vhdx`） | 16 次新 2 MiB BAT 分配 + `Sync` | 39.01 ms/op | 237.96 ms/op | **6.10×** |
| C#（`BtrfsWin.Core`） | 动态盘 / 差分盘新块分配 | 基准 1.00× | 动态 **2.21×** / 差分 **11.3×** | **2.21× / 11.3×** |
| Zig（`zig/src/vhdx.zig`） | 32 次新块 BAT 分配 | 基准 1.00× | **2.06×** | **2.06×** |

### 2.6 保句柄在线热升级与 3×3 跨引擎离线校验

#### 同引擎活句柄热升级（1 个持续验证应用句柄 + 2,007 条追踪句柄交接，动态切 `-profile hdd -post-sb-sync always`）与自动回滚

| 指标 | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| 持续验证应用句柄 / 交接追踪句柄条目数 | 1 / 2,007 | 1 / 2,007 | 1 / 2,007 |
| 交接载荷体积（bytes） | 482,595 | 434,094 | 514,788 |
| 排空自定义 OVERLAPPED 分发器（`drain_ms`） | 2.69 ms | 2.53 ms | **1.76 ms** |
| 旧引擎刷盘关闭（`flush_close_ms`） | **0.00 ms** | 0.15 ms | 1.64 ms |
| 导出句柄 + 序列化 + 管道发送 | 4.03 ms | **1.54 ms** | 4.41 ms |
| 备进程接管（`takeover_ms`） | 16.94 ms | 10.35 ms | **7.94 ms** |
| **端到端 I/O 交接停顿（`total_ms`）** | 19.63 ms | **13.12 ms** | **15.42 ms** |
| 含进程拉起的 CLI 墙钟总耗时 | 171.1 ms | 193.4 ms | **168.3 ms** |
| 注入失败自动回滚（`-simulate-fail`） | ✅（`124.9 ms`） | ✅（`248.5 ms`） | ✅（`133.9 ms`） |

在 `v0.3.5` 中，三套引擎在 2,007 条追踪句柄交接下的端到端 I/O 停顿均处于 **`13.12–19.63 ms`** 区间。Zig 从较早版本（`v0.3.4` `50.56 ms`）降至 `v0.3.5` 的 `15.42 ms` 属于跨版本观测（而非单一改动的受控 A/B）；`v0.3.5` 移除了停顿窗内新发起的同步 `metrics.json` 写盘，而 `total_ms` 仍包含等待已有在途指标快照结束的时间。

#### 跨引擎闭环热升级（`csharp -> go -> zig -> csharp`，3 个持续验证应用句柄：同文件双开 + 1 个辅助句柄）

| 跳转方向 | 动态覆盖参数（`profile` / `post_sb_sync`） | 排空 / 刷盘关闭 | 备进程接管 | I/O 总停顿（`total_ms`） | CLI 墙钟耗时 | 活句柄连续读写核验 |
| --- | --- | ---: | ---: | ---: | ---: | :---: |
| `csharp -> go` | `hdd` / `on-flush` | 3.06 ms / 0.26 ms | 7.37 ms | 10.81 ms | 158.31 ms | ✅ 通过 |
| `go -> zig` | `ssd` / `always` | 2.57 ms / 1.01 ms | 6.34 ms | **10.23 ms** | 141.13 ms | ✅ 通过 |
| `zig -> csharp` | `hdd` / `on-flush` | 3.91 ms / 5.14 ms | 12.28 ms | 21.80 ms | 286.73 ms | ✅ 通过 |

三引擎闭环热切完成并卸载后，全部三套引擎离线执行 `check -data` 均返回 0 错误（C# `62.19 ms`、Go `57.60 ms`、Zig `49.34 ms`）。

#### 3×3 跨引擎离线 `check -data` 矩阵（压测后 2 GiB VHDX：100,352 × 4 KiB = 392 MiB BLAKE2b 数据 + B-tree）

以下为包含进程启停、开卷、全量 B-tree 与元数据核对（详述见 [使用与运维指南 §7](docs/user-guide.zh.md)）及全部 100,352 个数据扇区 BLAKE2b 核验的端到端 CLI 墙钟耗时：

| 校验引擎 \ 镜像产出引擎 | C# NativeAOT VHDX | Go VHDX | Zig VHDX |
| --- | ---: | ---: | ---: |
| **C# NativeAOT `check -data`** | ✅ 0 错误（**396.2 ms**） | ✅ 0 错误（489.8 ms） | ✅ 0 错误（**393.4 ms**） |
| **Zig `check -data`** | ✅ 0 错误（474.0 ms） | ✅ 0 错误（**405.3 ms**） | ✅ 0 错误（403.6 ms） |
| **Go `check -data`** | ✅ 0 错误（555.2 ms） | ✅ 0 错误（422.4 ms） | ✅ 0 错误（641.2 ms） |

### 2.7 瓶颈与子阶段账本剖析（`v0.3.5` 统一基准同轮归因）

以下引擎子阶段数字取自统一基准单次运行 `20261210-235757-9fba2f`（`metrics_stale=false`，Windows Defender 实时防护开启、`defender_bench_excluded=false`），并对照同会话在 `C:` NVMe 分区上独立采集的宿主机裸 NTFS 探针基线（256 MiB 缓存写 `2,198.2 MiB/s`、同步写 **`987.3 MiB/s`**、`NO_BUFFERING` 直读 **`1,827.6 MiB/s`** / 墙钟 `140.1 ms`）。

#### A. W1 不可压缩同步写子阶段账本（256 MiB）

| 子阶段（`v0.3.5` 统一基准） | Go | C# NativeAOT | Zig | 统计口径说明 |
| --- | ---: | ---: | ---: | --- |
| W1 同步写吞吐 (MiB/s) | 500.5 | 432.2 | **503.0** | 独立 `C:` NVMe 裸 NTFS 探针基线：**`987.3 MiB/s`** |
| `csum`（65,536 × 4 KiB BLAKE2b，ms） | 32.3 | 32.1 | **29.6** | 引擎多核 SIMD BLAKE2b 校验计算 |
| `data_write` (ms) | **143.3** | 148.1 | 146.4 | 含引擎逻辑映射 + VHDX 动态块分配（新分配 8 块）+ 宿主 NTFS 写入（非纯 NVMe 物理耗时） |
| `tree_write` (ms) | **6.0** | 13.1 | 6.5 | COW B-tree 节点序列化与落盘 |
| `pre_sb_sync` (ms) | 155.3 | **155.2** | 161.2 | 包含相关设备/BAT 屏障在内的超级块前同步总计（`alloc_flush` `148.2–151.0 ms`、`bat_flush` `3.2–4.7 ms`，不暗示在 BAT 双屏障外必然存在额外第三次刷盘） |
| WinFsp `cb_write` (ms) | 223.7 | 214.2 | **183.0** | WinFsp `Write` 回调累计时间（与异步刷盘并发重叠，不与提交阶段简单相加） |

*注：因三套引擎对背压/刷盘等待（`flushing_wait_ms`）的计时范围不同，此处不将其作为可累加阶段做横向比较；同样，Zig `10` vs `6` 的 `vhdx.sync_calls` 差额与空显式 flush 等路径有关，但仅凭聚合计数不能把全部 4 次差额归因给单一分支。*

#### B. W1 与 W2 `NO_BUFFERING` 直读 4 段精确拆账（256 MiB）

| 读路径阶段（`v0.3.5` 统一基准，ms） | Go（W1 / W2） | C# NativeAOT（W1 / W2） | Zig（W1 / W2） |
| --- | ---: | ---: | ---: |
| `ReadFile` 墙钟总耗时（独立裸 NTFS W1 探针 = `140.1 ms`） | **285.8** / **279.8** | 287.8 / 284.8 | 325.2 / 332.6 |
| 引擎内部 `cb_read_ms` | **211.1** / **201.3** | 219.2 / 222.1 | 224.9 / 238.6 |
| ↳ `read_csum_lookup_ms`（CSUM_TREE B-tree 查找） | **0.7** / 3.2 | 1.1 / **0.7** | 1.4 / 1.8 |
| ↳ `read_dev_io_ms`（后端 VHDX/NTFS 读取） | 149.2 / 21.9 | **131.4** / 22.5 | 178.5 / **19.0** |
| ↳ `read_verify_ms`（BLAKE2b 扇区校验） | 49.9 / 10.8 | 58.8 / **7.0** | **43.6** / 15.4 |
| ↳ `cb_read` 内未拆账残差（`cb_read - 前3项`） | 11.3 / 165.4 | 27.9 / 191.9 | **1.4** / 202.4 |
| 未归因残差（`wall - cb_read`，含 WinFsp IPC、OS I/O 与调度等） | 74.7 / 78.5 | **68.6** / **62.6** | 100.3 / 93.9 |

在 W1 不可压缩直读中，后端 VHDX/NTFS 读取（`131.4–178.5 ms`）与 BLAKE2b 校验（`43.6–58.8 ms`）几乎占满 `cb_read`，`csum_lookup` 仅 `0.7–1.4 ms`。在 W2 压缩直读中，后端读取降至 `19.0–22.5 ms`，而 `165.4 / 191.9 / 202.4 ms` 落入 **`cb_read` 内的未拆账残差**（`cb_read - (csum_lookup + dev_io + verify)`）：该数值并非单独实测的 zstd 解压计时——代码结构表明逐 extent 串行 `zstd` 解压是主要嫌疑，但其中同样混杂了压缩缓存处理、内存拷贝、extent 映射与锁开销。两组负载的 `wall - cb_read` 残差位于 `62.6–100.3 ms`。

#### C. W3 并发元数据尾延迟 —— 逐步骤 Profiler（全部 400 轮）

| 引擎（`v0.3.5`） | 总延迟 P50 / P99 / Max (ms) | 全部 400 轮分步骤 P99：`Create+Write` / `Stat` / `Move` / `Delete` (ms) | 分步骤 Max：`Create+Write` / `Stat` / `Move` / `Delete` (ms) | 慢轮数（`>= 40 ms`） |
| --- | ---: | ---: | ---: | ---: |
| **Zig** | **2.57** / **19.57** / **31.71** | 7.15 / 0.03 / 12.09 / **3.22** | 19.06 / 0.04 / **16.12** / 12.08 | **0** |
| **Go** | 2.71 / 28.81 / 45.13 | **3.54** / 0.03 / 10.19 / 13.80 | **13.78** / 0.09 / 19.50 / 17.14 | 1（`45.13 ms`：`cw=11.98`、`mv=17.20`、`dl=15.94`） |
| **C# NativeAOT** | 2.63 / 187.91 / 196.68 | 8.14 / 0.03 / **6.16** / 3.78 | 187.55 / 0.09 / 187.67 / **6.81** | 4（线程本地 `round=10`：2 样本在 `Move` `180.2–187.7 ms`，2 样本在 `Create+Write` `186.8–187.6 ms`） |

需要说明的是，表中各分步骤 P99 均是对**全部 400 轮**分别计算的（而非剔除慢轮后的子集），且 `round=10` 是各线程本地迭代序号而非跨线程共同绝对时间戳。本轮 C# 的 4 个慢样本落在 `Move` 与 `Create+Write` 上，同期用户态 `cb_rename`/`cb_create` 累计耗时仅几十毫秒；因脚本未记录跨线程共同绝对时间戳，也未采集 Windows 内核等待栈，将停顿归于 `winfsp-x64.sys` 内核卷级重命名锁等待在途 `FlushBuffers` IRP 或提交屏障仅作为**待内核/ETW 跟踪进一步证实的候选解释**，同时单轮并发压测本身亦存在样本方差。

#### D. W4 小文件 —— 选定 13 项已计时回调 vs 算术残差

| 引擎（`v0.3.5`，Defender 开启、`defender_bench_excluded=false`） | W4 两段应用墙钟（`2,000 文件 + 1,000 Stat`，ms） | 选定 13 项已计时 WinFsp 回调总和（`w4_engine_total_cb_ms`） | 算术残差（`wall - sum(选定 13 项回调)`，ms / `%`） |
| --- | ---: | ---: | ---: |
| **C# NativeAOT** | **3,451.7** | **412.6 ms**（`create=221.8`、`write=18.6`） | 3,039.1 ms（`88.0%`） |
| **Go** | 3,787.1 | 892.8 ms（`create=215.0`、`write=123.4`） | 2,894.3 ms（`76.4%`） |
| **Zig** | 3,876.0 | 728.0 ms（`create=222.9`、`write=212.5`） | 3,148.0 ms（`81.2%`） |

`w4_engine_total_cb_ms` 累加的是**选定 13 项已计时回调**（`create`、`write`、`open`、`close`、`cleanup`、`set_file_size`、`set_basic_info`、`get_sec_by_name`、`read_dir`、`read`、`flush`、`get_file_info`、`get_security`；三套引擎共导出 15 项回调计时，另含 `rename` 与 `can_delete_or_set_delete`）。表中 `76.4–88.0%` 严格定义为两段应用墙钟（`2,000 文件 + 1,000 Stat`）减去阶段累计选定 13 项回调的**算术残差**（而非严格的“回调外墙钟占比”），其间混杂了 Windows I/O Manager、Defender 实时扫描、WinFsp IPC 切换、未计入/未选定回调、目录创建及 OS 延迟关闭窗口等路径。

---

## 3. 跨文件系统参照：`btrfs-win` vs NTFS / ReFS / ReFS DevDrive

为衡量用户态 WinFsp Btrfs 与 Windows 原生内核态文件系统的相对位置，以下 10 目标对比采集于独立的 **Hyper-V Windows Server 2025 虚拟机**（Build 26100，2 vCPU / 4 GiB RAM，宿主 Intel Core i9-10900X，Windows Defender 实时防护默认开启，WinFsp `2.2.26323.ada6de1`）。全部目标逐一创建全新动态 VHDX 挂载至 `Z:`（NTFS/ReFS/ReFS Integrity/Btrfs 为 2 GiB，ReFS DevDrive 受最小卷限制为 50 GiB；Btrfs 组格式化采用 `crc32c`、`DATA|SINGLE`、`METADATA|DUP`）。

**四项必须区分的测量口径边界（请勿与第 2 节物理机数据混比）：**

1. **二进制吞吐单位 `MiB/s`（`2^20 B/s`）**：第 3.1 与 3.2 节吞吐统一按 `bytes / 1,048,576 / seconds` 计算。
2. **`NO_BUFFERING` 直读路径差异（`*`）**：原生内核文件系统（NTFS/ReFS/DevDrive）的 `FILE_FLAG_NO_BUFFERING` 直穿 `vhdmp.sys` 与虚拟 SCSI（顺序直读稳定在 `205–218 MiB/s`、4K 直读 `4.9k–5.0k IOPS`）；用户态 `btrfs-win` 绕过 WinFsp 层 Cache Manager 后，后端 `.vhdx` 句柄仍会命中虚拟机内 NTFS 页缓存与 B-tree LRU 缓存，因此其直读列反映的是 WinFsp IPC + B-tree 查找 + 校验/解压通路极限，而非物理块设备直穿吞吐。
3. **`RandR4K_Cached` 连续测试缓存驱逐效应（`*`）**：本套件紧接 `NO_BUFFERING` 读之后执行无预读 4K 随机读，原生 NTFS/ReFS 在处理 `NO_BUFFERING` 时会清空该文件 Cache Manager 映射（实测 `5.0k–6.0k IOPS`；不先触发 `NO_BUFFERING` 驱逐时同机 NTFS 热读为 `207,749 IOPS`、WinFsp `memfs` 为 `220,953 IOPS`），而 WinFsp 保留了前期页缓存（`231k–246k IOPS`）。
4. **在线卷差值与离线物理增量口径**：第 3.2 节克隆空间增量由克隆前后在线调用 `GetDiskFreeSpaceExW` 测得（ReFS 块克隆仅耗 `2.96–7.11 ms`，但即时卷级已用配额仍计入约 32 MiB；Btrfs 6 组中 5 组为 `0 B`、`btrfs_zig_zstd` 样本为 `32,768 B`）；可压缩文本写入的 Btrfs 占用空间则由卸载后超级块物理 `BytesUsed` 差值精确测得（三语言均为 `2,195,456 B`）。

### 3.1 顺序、随机、4 线程并发读与 500×1 KiB 元数据对比

`SeqW`：32 MiB 不可压缩写 + `Flush(true)`；`ColdR`：重挂/卸载清缓存后冷读；`CacheR`：热读；`DirR`：`NO_BUFFERING` 64 KiB 直读；`RandR4K`：4,000 次 4 KiB 随机读；`RandW4K`：2,000 次 4 KiB 随机覆写 + `Flush(true)`；`Conc4T`：4 线程各读 32 MiB 并发读。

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
| 数据完整性保护 | 默认全数据+元数据校验和（4 种算法）+ `scrub` 与离线 `check -repair` | 仅元数据日志 | 默认仅元数据；数据 Integrity 需手动开启（DevDrive 默认关闭） |
| 透明压缩与快照 | 透明 `zstd`/`zlib`/`lzo` + 子卷与 O(1) RW/RO 快照 | 仅 LZNT1 / WOF；仅卷级 VSS | 无透明压缩；无子卷 |
| Linux 双向互通 | 原生逐字节兼容 Linux 6.18 + 增量 `send`/`receive` | 仅基础读写（`ntfs3`/`ntfs-3g`） | Linux 不支持 |
| Windows 最佳定位 | 移动卷/VHDX 数据盘、BitLocker 承载的 Btrfs 容器、跨系统交换、压缩归档、可热升级挂载 | Windows 系统启动盘与通用本地盘 | 本地高频极小文件编译构建缓存（DevDrive） |

---

## 4. 复现指南

以下脚本均可在 Windows 仓库根目录直接执行（请勿指定生产盘符）：

```powershell
# 1. 三语言统一宿主机黑盒基准（保持 Defender 默认开启；若需隔离杀毒干扰，可在管理员终端显式追加 -ExcludeBenchmarkDriveFromDefender，移除后重读验证复原并输出 defender_exclusions_restored_verified）
.\tests\benchmarks\Run-UnifiedBenchmark.ps1 `
  -Engines @(
    "csharp=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-csharp-windows-amd64.exe",
    "go=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-go-windows-amd64.exe",
    "zig=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-zig-windows-amd64.exe"
  ) `
  -JsonOut .\bench_v035.json

# 可选（管理员 PowerShell）：显式 opt-in 临时排除测试盘符与工作区 Defender（finally 自动撤销并重读校验）
.\tests\benchmarks\Run-UnifiedBenchmark.ps1 -ExcludeBenchmarkDriveFromDefender `
  -Engines @(
    "csharp=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-csharp-windows-amd64.exe",
    "go=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-go-windows-amd64.exe",
    "zig=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-zig-windows-amd64.exe"
  ) `
  -JsonOut .\bench_v035_excl.json

# 2. 全量 7 场景黑盒契约验收（含同引擎与三引擎闭环活句柄热升级）
.\tests\contract\Run-ContractSuite.ps1 `
  -RequireWinFsp `
  -Engines @(
    "csharp=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-csharp-windows-amd64.exe",
    "go=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-go-windows-amd64.exe",
    "zig=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-zig-windows-amd64.exe"
  ) `
  -JsonOut .\contract_v035.json

# 3. 10 目标 Hyper-V 跨文件系统对比基准（btrfs-win vs NTFS / ReFS / ReFS Integrity / ReFS DevDrive）
.\tests\bench_fs_compare.ps1
```
