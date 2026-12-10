[English](BENCHMARK.md) | 简体中文 | [README](README.zh.md)

# btrfs-win 性能基准报告

本文汇总 `btrfs-win` 三套用户态 WinFsp 2.2 引擎（**Go 1.27.4**、**C# .NET 11.0.100 NativeAOT**、**Zig 0.17.1 `ReleaseFast`**）在吞吐、延迟、内存、持久性策略、方案 D 活句柄热升级以及跨文件系统对比上的实测结果。文中所有数字均直接取自自动化基准产出的原始 JSON，不同测试环境与测量口径边界均明确区分、绝不混用。

---

## 1. 结论速览与引擎选型

### `v0.3.3` 官方成品三语言核心快照（物理机 Windows Server 2025，NVMe SSD，2 GiB 动态 VHDX，`-csum blake2 -profile ssd -compress zstd`）

| 维度 | Go（`10.17 MiB`） | C# NativeAOT（`9.30 MiB`） | Zig（`4.19 MiB`） |
| --- | ---: | ---: | ---: |
| W1 256 MiB 不可压缩同步写 / 直读 (MiB/s) | 473.7 / 814.7 | **517.2** / **946.0** | 515.1 / 844.6 |
| W2 256 MiB 可压缩 `zstd` 同步写 / 直读 (MiB/s) | 954.3 / 819.7 | **1,174.2** / **918.8** | 1,033.0 / 865.7 |
| W3 4 线程混合写 / 并发元数据 P99 (MiB/s / ms) | 523.3 / 34.97 | **607.3** / 159.75* | 521.0 / **19.33** |
| W4 2,000 小文件创建 / 1,000 次大小写不敏感 `Stat` | 628.1 f/s / 111.2 ms | **682.4 f/s** / **80.3 ms** | 656.9 f/s / 93.6 ms |
| 方案 D 活句柄热升级停顿（2,007 句柄，`total_ms`） | 20.70 ms | **17.07 ms** | 21.46 ms |
| 离线 7 维 `check -data`（ms，100,352 个 BLAKE2b 扇区） | 436.1–444.2 | 406.9–428.6 | **389.4–403.8** |
| 空闲工作集 WS / 私有内存 Private (MiB) | 18.8 / 55.1 | 15.4 / **7.2** | **11.5** / 42.7 |
| 压测峰值 WS / 压测后 WS (MiB) | 533.6 / 533.3 | 449.8 / 431.1 | **322.0** / **237.2** |

*\* 在独立 3 轮 W3 连续稳定性压测（第 2.7 节）中，三套引擎在小文件背压隔离保护下均无饥饿毛刺：C# P99 `14.44–44.28 ms`、Go `23.92–38.50 ms`、Zig `19.86–30.77 ms`。*

**选型要点：**

- **C# NativeAOT（`btrfs-win-csharp.exe`）**全面领跑顺序同步写与 `NO_BUFFERING` 直读（不可压缩 `517.2 / 946.0 MiB/s`、zstd 压缩 `1,174.2 / 918.8 MiB/s`）、4 线程混合写（`607.3 MiB/s`）、2,000 小文件创建（`682.4 f/s`）与 1,000 次大小写不敏感 `Stat`（`80.3 ms`），2,007 活句柄同引擎热升级停顿最短（`17.07 ms`），空闲与热升级后私有内存最低（`7.2 / 10.7 MiB`），同时内置 REST API 控制面（`ui`）。
- **Zig（`btrfs-win-zig.exe`）**单文件体积最小（`amd64` `4.19 MiB` / `arm64` `3.44 MiB`），空闲/峰值/压测后工作集均最低（`11.5 / 322.0 / 237.2 MiB`），`zstd` 同步写突破 `1,033.0 MiB/s`、不可压缩同步写达 `515.1 MiB/s`，并发元数据 P99 最优（`19.33 ms` / Max `36.49 ms`）、离线 `check -data` 最快（`389.4–403.8 ms`），跨引擎接管停顿最短（`go -> zig` 仅 `9.48 ms`）。
- **Go（`btrfs-win-go.exe`）**在并发混合负载下尾延迟稳健（主基准 P99 `34.97 ms`，连续 3 轮稳定在 `23.92–38.50 ms`），`zstd` 压缩 CPU 耗时仅 `19.8 ms`，2,007 句柄热升级停顿 `20.70 ms`，自动回滚最快（`123.2 ms`），具备零 CGO 纯静态构建与内置 REST API 控制面（`ui`）。
- **用户态 WinFsp 与 Windows 原生内核文件系统的能力边界**：在物理机 NVMe 上，三套 `btrfs-win` 引擎带全数据 BLAKE2b 校验 + COW + 动态 VHDX 双屏障的不可压缩同步写已达同盘裸 NTFS（`993.7 MiB/s`）的 `48–52%`，开启 `zstd` 后更以 `1,033–1,174 MiB/s` 反超裸 NTFS 未压缩写入；跨文件系统对比（第 3 节）表明其在 Linux 6.x 互通、默认端到端校验、透明压缩（写速为 NTFS `compact /c` 的 `2.4–2.7×` 且空间再省 `65%`）、子卷快照与 Reflink 克隆上优势突出，而在高频创建数万极小文件的本地构建缓存场景下，受 WinFsp 用户态切换开销限制，**ReFS DevDrive** 仍是原生内核态最快方案。

---

## 2. 三语言引擎综合基准（`v0.3.3` 官方成品，物理机 NVMe）

### 2.1 测试环境与方法学

| 项目 | 物理宿主机规格 |
| --- | --- |
| CPU | Intel Core i9-10900X @ 3.70 GHz（10 核 / 20 逻辑处理器；支持 SSE4.2、PCLMULQDQ、POPCNT、BMI1、BMI2、AVX2、FMA、ERMS、AVX-512F/CD/DQ/BW/VL/VNNI） |
| 内存 | 223.7 GiB 物理内存 |
| 操作系统 | Microsoft Windows Server 2025 Standard（`10.0.26100` / Build 26100） |
| 宿主存储 | KIOXIA KXG60ZNV1T02 1 TB NVMe SSD（GPT） |
| WinFsp 版本 | WinFsp 2.2（`2.2.26323.ada6de1`） |
| 被测成品 | GitHub Release `v0.3.3` 官方 Windows `amd64` 成品（Go 1.27.4、C# .NET 11.0.100 NativeAOT、Zig 0.17.1 `ReleaseFast`；默认 `oss` 编解码/哈希后端） |
| 卷与挂载配置 | 每引擎独立创建全新 2 GiB 动态 VHDX 挂载至 `S:`；`-csum blake2`、`-profile ssd`、`-compress zstd`、方案 D 自定义 OVERLAPPED 分发器开启、默认启用 NTFS ADS 流 |

**负载定义（`tests/benchmarks/Run-UnifiedBenchmark.ps1`）：**

- **计时隔离**：所有顺序吞吐均采用二进制 `MiB/s`（`2^20 B/s`）。期望 SHA-256 在写计时开始前预计算，直读计时器仅包裹 Win32 `ReadFile`（`FILE_FLAG_NO_BUFFERING`）系统调用，同时仍对每一块读回数据做全量逐字节 SHA-256 核验，确保无校验计算污染 I/O 吞吐。
- **W1（256 MiB 不可压缩数据）**：64 × 4 MiB 高熵随机块顺序 `WriteFile`（缓存写）+ `FlushFileBuffers`（同步写），随后执行 `FILE_FLAG_NO_BUFFERING` 直读并核验 SHA-256。主流程运行于 `-post-sb-sync on-flush`，并在全新 2 GiB VHDX 上另跑一轮 `-post-sb-sync always` 做 A/B 对照。
- **W2（256 MiB 可压缩数据）**：64 × 4 MiB 结构化 JSON 日志在 `-compress zstd` 下执行缓存写 + `FlushFileBuffers` 同步写 + `NO_BUFFERING` 直读 + SHA-256 核验。
- **W3（8 线程混合竞争）**：4 个写线程并发写入 4 × 32 MiB（共 `128 MiB`），同时 4 个元数据线程各执行 100 轮（共 `400` 轮：Create + 4 KiB 写 + Stat + Rename + Delete），记录 P50 / P99 / Max 元数据延迟。
- **W4（小文件与大小写不敏感 `Stat`）**：同目录创建并写入 2,000 个 2 KiB 小文件，随后执行 1,000 次大小写不敏感 `Stat` 压测 `WinFspDirCaseCache`。
- **活句柄热升级与 3×3 交叉体检**：W4 后持打开的活句柄（累计 2,007 个追踪句柄）验证 `-simulate-fail` 自动回滚，随后执行不卸载盘符的方案 D 热升级并动态覆盖 `-profile hdd -post-sb-sync always`，卸载后执行 3×3 跨引擎离线 `check -data`。此外通过 `tests/contract/Run-ContractSuite.ps1 -Scenarios winfsp-cross-engine-upgrade` 实测三引擎闭环热切（`csharp -> go -> zig -> csharp`，同文件双开活句柄）。

### 2.2 二进制体积、冷启停与内存占用

| 指标 | Go 1.27.4 | C# NativeAOT | Zig 0.17.1（`ReleaseFast`） |
| --- | ---: | ---: | ---: |
| 官方 `windows-amd64` 体积 | 10.17 MiB（`10,659,840 B`） | 9.30 MiB（`9,756,672 B`） | **4.19 MiB**（`4,391,424 B`） |
| 官方 `windows-arm64` 体积 | 9.07 MiB（`9,510,400 B`） | 9.24 MiB（`9,685,504 B`） | **3.44 MiB**（`3,607,552 B`） |
| `mkfs -vhdx -size 2G -csum blake2` (ms) | 109.6 | 111.7 | **104.9** |
| 冷挂载至就绪 `mount` (ms) | **128.0** | 163.3 | 143.8 |
| 卸载 `unmount` (ms) | **249.3** | 251.3 | 254.4 |
| 空闲工作集 WS / 私有内存 Private (MiB) | 18.8 / 55.1 | 15.4 / **7.2** | **11.5** / 42.7 |
| 压测峰值工作集 WS (MiB) | 533.6 | 449.8 | **322.0** |
| 压测后 WS / Private (MiB) | 533.3 / 580.5 | 431.1 / 464.3 | **237.2** / **279.0** |
| 活句柄热升级后 WS / Private (MiB) | 23.1 / 58.3 | 20.7 / **10.7** | **15.0** / 52.0 |

### 2.3 顺序写读与透明压缩（W1 & W2）

均采集于 `-csum blake2 -profile ssd -compress zstd`（主流程 `-post-sb-sync on-flush`；`-post-sb-sync always` 对照见第 2.5 节）。

#### W1：256 MiB 不可压缩数据

| 指标 | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| 缓存写吞吐 (MiB/s) | 1,864.6 | 2,148.8 | **2,199.8** |
| 同步写吞吐（含 `FlushFileBuffers`，MiB/s） | 473.7 | **517.2** | 515.1 |
| `NO_BUFFERING` 直读吞吐 (MiB/s) | 814.7 | **946.0** | 844.6 |
| 4 KiB 熵探针跳过率 | **100%**（跳过 2,048 / 尝试 0） | **100%**（跳过 2,048 / 尝试 0） | **100%**（跳过 2,048 / 尝试 0） |
| 数据区写调用次数（`w1_data_write_calls`） | **33** | 261 | 34 |
| 提交次数 / VHDX `sync` 次数 | 5 / 6 | **4 / 5** | 5 / 9 |
| 全量 SHA-256 读回校验 | ✅ 通过 | ✅ 通过 | ✅ 通过 |

#### W2：256 MiB 高可压缩数据（`-compress zstd`）

| 指标 | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| 缓存写吞吐 (MiB/s) | 2,416.2 | **2,785.7** | 2,483.5 |
| 同步写吞吐（含 `FlushFileBuffers`，MiB/s） | 954.3 | **1,174.2** | 1,033.0 |
| `NO_BUFFERING` 直读吞吐 (MiB/s) | 819.7 | **918.8** | 865.7 |
| 压缩比（`268,435,456 B` → `8,388,608 B`） | **32.0×** | **32.0×** | **32.0×** |
| 压缩 CPU 耗时（`w2_compress_us`） | 19.8 ms（`19,776 µs`） | **17.7 ms**（`17,733 µs`） | 28.4 ms（`28,432 µs`） |
| 数据区写调用次数（`w2_data_write_calls`） | **8** | 40 | **8** |
| 全量 SHA-256 读回校验 | ✅ 通过 | ✅ 通过 | ✅ 通过 |

三套引擎在 W1 不可压缩载荷上的 4 KiB 熵探针均实现 100% 跳过、零无效 zstd 尝试；在 W2 上落盘物理字节数严格一致（均为 `8,388,608 B`，`32.0×`）。

### 2.4 并发混合竞争与小文件（W3 & W4）

| 指标 | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| **W3**：4 线程聚合写吞吐 (MiB/s) | 523.3 | **607.3** | 521.0 |
| **W3**：并发元数据延迟 P50（400 轮，ms） | 2.71 | **2.46** | 2.66 |
| **W3**：并发元数据延迟 P99（400 轮，ms） | 34.97 | 159.75 | **19.33** |
| **W3**：并发元数据延迟 Max（400 轮，ms） | 59.04 | 163.14 | **36.49** |
| **W4**：2,000 小文件创建墙钟耗时 / 速率 | 3.18 s（628.1 f/s） | **2.93 s（682.4 f/s）** | 3.04 s（656.9 f/s） |
| **W4**：2,000 小文件合并 COW 提交次数 | 3 | **2** | **2** |
| **W4**：1,000 次大小写不敏感 `Stat` 耗时 (ms) | 111.2（✅） | **80.3**（✅） | 93.6（✅） |
| **W4**：`WinFspDirCaseCache` 命中次数 / 目录扫描次数 | 8,002 / **1** | 8,328 / **1** | 6,001 / **1** |

### 2.5 持久性策略开销权衡（`-post-sb-sync` 与 `-vhdx-log`）

`btrfs-win` 将两层正交持久性策略开放给用户按介质按需选择：

1. **Btrfs 超级块刷盘策略（`-post-sb-sync always|on-flush`，默认 `always`）**：每次提交写超级块前均强制执行 `pre_sb_sync` 屏障。`always` 会在每次中间后台提交写完超级块后追加一次 `FlushFileBuffers`；`on-flush` 将该额外屏障推迟至显式 `FlushFileBuffers`、`Sync()`、卸载或热升级交接。以下为物理机 NVMe 上 256 MiB W1 不可压缩载荷 A/B 实测：

| 引擎 | `-post-sb-sync` 策略 | W1 缓存写 (MiB/s) | W1 同步写 (MiB/s) | 提交次数 | `pre_sb_sync` (µs) | `post_sb_sync` (µs) | VHDX `sync` 次数 | SHA-256 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| Go | `always`（默认） | 1,897.2 | 467.4 | 6 | 168,659 | 7,030 | 12 | ✅ |
| Go | `on-flush` | 1,864.6 | 473.7 | 5 | 158,395 | 797 | 6 | ✅ |
| C# NativeAOT | `always`（默认） | 2,170.0 | 488.0 | 6 | 161,952 | 4,975 | 12 | ✅ |
| C# NativeAOT | `on-flush` | 2,148.8 | 517.2 | 4 | 146,609 | 0 | 5 | ✅ |
| Zig | `always`（默认） | 1,928.5 | 487.3 | 5 | 154,300 | 4,117 | 10 | ✅ |
| Zig | `on-flush` | 2,199.8 | 515.1 | 5 | 145,196 | 841 | 9 | ✅ |

在本地 NVMe 上，`always` 整轮 256 MiB 写入仅增加 `4.1–7.0 ms` 的累计 `post_sb_sync` 耗时，几乎零代价获得逐事务超级块持久化；而在高延迟 HDD 或远端存储上，`on-flush` 可将 VHDX `sync` 次数最高减半。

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
| 交接载荷体积（bytes） | 482,192 | 434,110 | 514,388 |
| 排空自定义 OVERLAPPED 分发器（`drain_ms`） | **2.30 ms** | 4.59 ms | 6.93 ms |
| 旧引擎刷盘关闭（`flush_close_ms`） | **0.00 ms** | 0.16 ms | 3.49 ms |
| 导出句柄 + 序列化 + 管道发送 | 4.70 ms | **2.11 ms** | 3.02 ms |
| 备进程接管（`takeover_ms`） | 18.39 ms | 12.22 ms | **8.35 ms** |
| **端到端 I/O 交接停顿（`total_ms`）** | 20.70 ms | **17.07 ms** | 21.46 ms |
| 含进程拉起的 CLI 墙钟总耗时 | **183.8 ms** | 212.4 ms | 239.5 ms |
| 注入失败自动回滚（`-simulate-fail`） | ✅（`123.2 ms`） | ✅（`208.9 ms`） | ✅（`174.5 ms`） |

#### 跨引擎闭环热升级（`csharp -> go -> zig -> csharp`，同文件双活句柄 + 辅助活句柄）

| 跳转方向 | 动态覆盖参数（`profile` / `post_sb_sync`） | 排空 / 刷盘关闭 | 备进程接管 | I/O 总停顿（`total_ms`） | CLI 墙钟耗时 | 活句柄连续读写核验 |
| --- | --- | ---: | ---: | ---: | ---: | :---: |
| `csharp -> go` | `hdd` / `on-flush` | 11.50 ms / 0.34 ms | 7.05 ms | 19.02 ms | 156.99 ms | ✅ 通过 |
| `go -> zig` | `ssd` / `always` | 2.49 ms / 1.02 ms | 5.98 ms | **9.48 ms** | 103.88 ms | ✅ 通过 |
| `zig -> csharp` | `hdd` / `on-flush` | 14.54 ms / 5.08 ms | 5.93 ms | 25.70 ms | 248.04 ms | ✅ 通过 |

三引擎闭环热切完成并卸载后，全部三套引擎离线执行 `check -data` 均返回 0 错误（C# `60.78 ms`、Go `56.70 ms`、Zig `49.93 ms`）。

#### 3×3 跨引擎离线 `check -data` 矩阵（压测后 2 GiB VHDX，100,352 个 BLAKE2b 扇区）

| 校验引擎 \ 镜像产出引擎 | C# NativeAOT VHDX | Go VHDX | Zig VHDX |
| --- | ---: | ---: | ---: |
| **Zig `check -data`** | ✅ 0 错误（**389.4 ms**） | ✅ 0 错误（**403.8 ms**） | ✅ 0 错误（**393.5 ms**） |
| **C# NativeAOT `check -data`** | ✅ 0 错误（406.9 ms） | ✅ 0 错误（428.6 ms） | ✅ 0 错误（413.6 ms） |
| **Go `check -data`** | ✅ 0 错误（436.1 ms） | ✅ 0 错误（444.2 ms） | ✅ 0 错误（441.9 ms） |

### 2.7 瓶颈与系统天花板剖析

为明确区分引擎 CPU 开销与宿主 NVMe、动态 VHDX 及 WinFsp 自身的系统天花板，在同一 NVMe 分区上另行采集了裸 NTFS 读写基线、三套引擎的 `metrics.json` 子阶段时间账本以及连续 3 轮 W3 并发稳定性数据：

| 参照项 / 子阶段时间账本（同 NVMe 宿主机） | 宿主机裸 NTFS | Go（`v0.3.3`） | C# NativeAOT（`v0.3.3`） | Zig（`v0.3.3`） |
| --- | ---: | ---: | ---: | ---: |
| 256 MiB 不可压缩 缓存写 / 同步写 (MiB/s) | 2,150.9 / **993.7** | 1,864.6 / 482.4 | 2,148.8 / 480.3 | 2,199.8 / 487.9 |
| 256 MiB 不可压缩 `NO_BUFFERING` 直读 (MiB/s) | **1,905.3** | 814.7 | 946.0 | 844.6 |
| W1 引擎耗时拆分：`csum` / `data_write` / `pre_sb_sync` (ms) | — | 30.1 / 147.9 / 168.3 | 32.8 / 153.2 / 166.8 | 29.4 / 155.9 / 155.7 |
| W1 WinFsp `cb_write` / `wb_lock_wait` / `flushing_wait` (ms) | — | 234.4 / 0.0 / 225.5 | 230.9 / 0.6 / 258.0 | 187.3 / 0.0 / 101.2 |
| W2 引擎耗时拆分：`cb_write` / `compress` / `data_write` / `pre_sb_sync` (ms) | — | 65.2 / 15.7 / 5.4 / 25.7 | 44.5 / 17.6 / 6.2 / 29.9 | 63.8 / 28.9 / 4.1 / 25.1 |
| W3 连续 3 轮稳定性：元数据 P99 (ms) | — | `23.92` / `38.50` / `30.54` | `14.44` / `44.00` / `44.28` | `19.86` / `24.41` / `30.77` |
| W3 连续 3 轮稳定性：元数据 Max (ms) | — | `42.42` / `45.41` / `50.53` | `14.74` / `44.62` / `44.75` | `34.11` / `38.48` / `37.66` |

**当前剩余耗时构成与系统边界：**

- **W1 不可压缩同步写（`~480–517 MiB/s`，墙钟约 `500–530 ms`）**：三套引擎 65,536 个扇区的多核 SIMD BLAKE2b 计算已统一压缩至 **`29.4–32.8 ms`**（仅占总耗时约 6%）；超过 **60%** 的墙钟耗时（`311.6–320.0 ms`）落在底层 OS/NVMe 硬件路径——包括动态 VHDX 新块扩展与 256 MiB 数据写入（`data_write = 147.9–155.9 ms`）及数据区+BAT 发布的强制落盘屏障（`pre_sb_sync = 155.7–168.3 ms`）。对比同盘裸 NTFS（`993.7 MiB/s`，单次刷盘、无 COW、无 VHDX BAT 分配、无 WinFsp IPC），三套引擎在动态 VHDX + 全扇区 BLAKE2b 下已逼近存储栈硬件底线。
- **W2 `zstd` 可压缩同步写（`954–1,174 MiB/s`）**：32× 压缩将落盘数据缩减至 8 MiB 后，`data_write` 降至 `4.1–6.2 ms`、`pre_sb_sync` 降至 `25.1–29.9 ms`，并行 `zstd` 仅耗 `15.7–28.9 ms`，WinFsp `cb_write` 占 `44.5–65.2 ms`；C# 与 Zig 均在全扇区校验下直接超过裸 NTFS 未压缩同步写（`993.7 MiB/s`）。
- **W1/W2 `NO_BUFFERING` 直读（`815–946 MiB/s`）**：约为同盘裸 NTFS `NO_BUFFERING`（`1,905.3 MiB/s`）的 `43–50%`，主要受限于 WinFsp 内核/用户态 IPC 缓冲拷贝与每扇区校验边界。
- **W3 并发元数据尾延迟（连续 3 轮 P99 `14.4–44.3 ms`）**：引入小文件背压隔离（anti-starvation headroom）后，4 KiB 元数据写不再被 4 MiB 批量写背压阻塞，C# `wb_lock_wait` 降至 `0.0–0.2 ms`，三套引擎剩余尾延迟已收敛至 Windows/WinFsp 线程调度与短事务提交窗口本身。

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
    "csharp=C:\opt\btrfs-win\releases\v0.3.3\btrfs-win-csharp-windows-amd64.exe",
    "go=C:\opt\btrfs-win\releases\v0.3.3\btrfs-win-go-windows-amd64.exe",
    "zig=C:\opt\btrfs-win\releases\v0.3.3\btrfs-win-zig-windows-amd64.exe"
  ) `
  -JsonOut .\bench_v033.json

# 2. 全量 7 场景黑盒契约验收（含同引擎与三引擎闭环活句柄热升级）
.\tests\contract\Run-ContractSuite.ps1 `
  -RequireWinFsp `
  -Engines @(
    "csharp=C:\opt\btrfs-win\releases\v0.3.3\btrfs-win-csharp-windows-amd64.exe",
    "go=C:\opt\btrfs-win\releases\v0.3.3\btrfs-win-go-windows-amd64.exe",
    "zig=C:\opt\btrfs-win\releases\v0.3.3\btrfs-win-zig-windows-amd64.exe"
  ) `
  -JsonOut .\contract_v033.json

# 3. 10 目标 Hyper-V 跨文件系统对比基准（btrfs-win vs NTFS / ReFS / ReFS Integrity / ReFS DevDrive）
.\tests\bench_fs_compare.ps1
```
