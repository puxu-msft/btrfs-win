[English](BENCHMARK.md) | 简体中文 | [README](README.zh.md)

# btrfs-win 性能基准报告

本文记录 `btrfs-win` 三套用户态 WinFsp 引擎（**Go 1.27.4**、**C# .NET 11.0.100**、**Zig 0.17.1**）在吞吐、延迟、内存、持久性策略、方案 D 活句柄热升级及 3×3 跨引擎一致性校验上的实测数据。文中所有数字均直接取自自动化基准产出的原始 JSON，不做估算、平滑或跨环境混用。

## 基准批次与口径边界

仓库内包含两个独立基准批次，阅读时请严格区分其硬件与方法学边界：

1. **v0.3.0 宿主机三语言统一黑盒测评（`2026-12-09`，本文主体）**：在物理宿主机 Windows Server 2025（10 核 20 线程 Intel Core i9-10900X、223.7 GiB 内存、NVMe SSD、WinFsp `2.2.26323.ada6de1`）上直接运行。三套引擎使用完全一致的 2 GiB 动态 VHDX 参数（`-csum blake2 -profile ssd -compress zstd`），完整覆盖顺序同步写、`NO_BUFFERING` 直读与 SHA-256 核验、8 线程混合写+元数据尾延迟、2,000 小文件与 1,000 次大小写不敏感 `Stat`、`-post-sb-sync always` vs `on-flush` 持久性 A/B 实测、方案 D 活句柄热升级停顿与失败自动回滚、3×3 跨引擎离线 `check -data`，以及进程内存占用。
2. **历史跨文件系统虚拟机对比（`2026-12-05`，详见 [`docs/benchmark-report.md`](docs/benchmark-report.md)）**：在 2 vCPU / 4 GiB Hyper-V Windows Server 2025 虚拟机内执行，横向对比 `btrfs-win` 与 Windows 原生内核态文件系统（NTFS、NTFS `compact /c`、ReFS、ReFS Integrity Streams、ReFS DevDrive），并附带内核态只读原型（`kernel/btrfskm.sys`）与 WinFsp `memfs` 架构基线。文末[历史跨文件系统对比索引](#历史跨文件系统对比索引2026-12-05-hyper-v-虚拟机)提供简明导览。

> **关于 C# 本地测评二进制的透明说明**：因本次宿主机未安装 MSVC BuildTools，`2026-12-09` 宿主机批次所测 C# 可执行文件（`16.13 MiB`）为 `.NET 11.0.100` 框架依赖单文件 JIT 构建（启动时加载 `hostfxr` / CoreCLR）。这会直接拉高其冷启动耗时（`mkfs`、`mount` 与热升级备进程接管）及工作集内存；GitHub Releases 中发布的 `win-x64` / `win-arm64` 产物均为 CI 链接的 NativeAOT 单文件。

---

## 1. v0.3.0 宿主机测试环境与方法学

| 项目 | 实测规格（`2026-12-09T20:16–20:17 UTC`） |
| --- | --- |
| CPU | Intel Core i9-10900X @ 3.70 GHz（10 核 / 20 逻辑处理器；支持 SSE4.2、PCLMULQDQ、POPCNT、BMI1、BMI2、AVX2、FMA、ERMS、AVX-512F/CD/DQ/BW/VL/VNNI） |
| 内存 | 223.7 GiB 物理内存 |
| 操作系统 | Microsoft Windows Server 2025 Standard（`10.0.26100` / Build 26100） |
| 宿主存储（`C:\Temp`） | KIOXIA KXG60ZNV1T02 1 TB NVMe SSD（GPT） |
| WinFsp 版本 | WinFsp 2.2（`2.2.26323.ada6de1`） |
| 卷与挂载配置 | 每引擎独立创建全新 2 GiB 动态 VHDX 并挂载为 `S:`；`-csum blake2`、`-profile ssd`、`-compress zstd`、默认 `oss` 编解码/哈希后端、启用方案 D 自定义 OVERLAPPED 分发器、默认开启 NTFS ADS 流 |

**每套引擎均通过 `S:` 盘执行完全一致的黑盒测试流水线：**

- **W1（256 MiB 不可压缩随机载荷）**：缓存写 + `FlushFileBuffers` 同步落盘写 + `FILE_FLAG_NO_BUFFERING` 直读 + 全量 SHA-256 校验；分别在 `-post-sb-sync on-flush`（主流程）与 `-post-sb-sync always`（专项 A/B 对照）下各跑一轮。
- **W2（256 MiB 高可压缩载荷）**：启用 `-compress zstd`，执行缓存写 + `FlushFileBuffers` 同步落盘写 + `FILE_FLAG_NO_BUFFERING` 直读 + 全量 SHA-256 校验。
- **W3（8 线程混合竞争负载）**：4 个写线程持续写入的同时，并发元数据线程执行 400 轮元数据操作并统计 P50 / P99 / Max 延迟。
- **W4（2,000 小文件与 1,000 次大小写不敏感 `Stat`）**：同目录创建并写入 2,000 个小文件，随后执行 1,000 次大小写不敏感 `Stat` 压测 `WinFspDirCaseCache`。
- **E1–E5（边界语义、活句柄热升级与可观测性）**：NTFS ADS 流读写（`E1`）、改名/删除下的大小写缓存一致性（`E2`）、截断与打洞（`E3`）、注入失败自动回滚 + 持活文件句柄跨 PID 执行方案 D 热升级并动态覆盖 `-profile hdd -post-sb-sync always`（`E4`）、校验 `metrics.json` 与 `events.jsonl` 完整事件流（`E5`）。
- **E6（3×3 跨引擎离线体检）**：卸载后，三套引擎两两交叉对全部三个压测后 VHDX 执行 `check -data`（共 9 组）。

---

## 2. 二进制体积、冷启停与内存占用

| 指标 | Go 1.27.4 | C#（.NET 11 单文件 JIT）* | Zig 0.17.1（`ReleaseFast`） |
| --- | ---: | ---: | ---: |
| 实测二进制体积 (MiB) | 10.12 | 16.13* | **4.06** |
| `mkfs -vhdx -size 2G -csum blake2` (ms) | 87.5 | 377.3 | **77.3** |
| 冷挂载至就绪 `mount` (ms) | **62.9** | 395.9 | 63.2 |
| 卸载 `unmount` (ms) | **203.6** | 266.2 | 253.5 |
| 空闲工作集 WS / 私有内存 Private (MiB) | 18.7 / 54.0 | 40.4 / **21.3** | **11.4** / 42.6 |
| 压测峰值工作集 WS (MiB) | 398.8 | 469.6 | **296.8** |
| 压测后 WS / Private (MiB) | 398.8 / 434.2 | 463.6 / 531.8 | **103.7 / 136.7** |
| 活句柄热升级后 WS / Private (MiB) | 23.3 / 59.3 | 48.0 / **26.1** | **15.4** / 45.4 |

与同宿主机同套脚本优化前基线对比，C# 峰值工作集由 `607.4 MiB` 降至 `469.6 MiB`（`-22.7%`），压测后私有内存由 `685.0 MiB` 降至 `531.8 MiB`（`-22.4%`）；Zig 空闲私有内存由 `309.6 MiB` 降至 `42.6 MiB`（`-86.2%`），压测后私有内存由 `403.7 MiB` 降至 `136.7 MiB`（`-66.1%`）。

---

## 3. 顺序写、透明压缩与直读（W1 & W2）

均在 `-csum blake2 -profile ssd -compress zstd` 下采集（本节主流程为 `-post-sb-sync on-flush`，`-post-sb-sync always` 对照数据见第 4 节）。

### W1：256 MiB 不可压缩数据

| 指标 | Go | C# | Zig |
| --- | ---: | ---: | ---: |
| 缓存写吞吐 (MiB/s) | **1,869.7** | 1,309.8 | 1,824.1 |
| 同步写吞吐（含 `FlushFileBuffers`，MiB/s） | **467.3** | 313.9 | 363.2 |
| `NO_BUFFERING` 直读吞吐 (MiB/s) | 222.9 | **224.1** | 206.1 |
| 4 KiB 熵探针跳过率 | **100%**（跳过 2,048 / 尝试 0） | **100%**（跳过 2,048 / 尝试 0） | **100%**（跳过 2,048 / 尝试 0） |
| 数据区写调用次数（`w1_data_write_calls`） | **33** | 258 | 34 |
| 事务提交数 / VHDX `sync` 次数 | 5 / 6 | 4 / 5 | 5 / 6 |
| 全量 SHA-256 读回校验 | ✅ 通过 | ✅ 通过 | ✅ 通过 |

### W2：256 MiB 高可压缩数据（`-compress zstd`）

| 指标 | Go | C# | Zig |
| --- | ---: | ---: | ---: |
| 缓存写吞吐 (MiB/s) | 2,377.8 | **2,462.5** | 2,395.9 |
| 同步写吞吐（含 `FlushFileBuffers`，MiB/s） | **931.5** | 891.2 | 626.4 |
| `NO_BUFFERING` 直读吞吐 (MiB/s) | **278.8** | 261.3 | 276.4 |
| 压缩比（268,435,456 B → 8,388,608 B） | **32.0×** | **32.0×** | **32.0×** |
| 压缩耗时（`w2_compress_us`） | **29.3 ms**（`29,346 µs`） | 77.2 ms（`77,182 µs`） | 60.1 ms（`60,056 µs`） |
| 数据区写调用次数（`w2_data_write_calls`） | **8** | 39 | **8** |
| 全量 SHA-256 读回校验 | ✅ 通过 | ✅ 通过 | ✅ 通过 |

**相对优化前基线的实测提升（同机同脚本）**：Go W1 同步写由 `338.8` 提升至 `467.3 MiB/s`（`+37.9%`），W2 同步写由 `589.5` 提升至 `931.5 MiB/s`（`+58.0%`）；C# W2 同步写由 `750.3` 提升至 `891.2 MiB/s`（`+18.8%`）；Zig W2 同步写由 `583.8` 提升至 `626.4 MiB/s`（`+7.3%`）。三套引擎在 W1 不可压缩载荷上的 4 KiB 熵探针均实现 100% 精准跳过，零无效 zstd 压缩尝试。

---

## 4. 持久性策略 A/B 实测（`-post-sb-sync always` vs `on-flush`）

每次 Btrfs 事务提交在写超级块之前都会强制执行 `pre_sb_sync` 屏障，保证树块与数据区先于超级块落盘。`-post-sb-sync` 控制中间后台提交在写完超级块后是否再追加一次 `FlushFileBuffers`：`always`（默认）每次提交都立即持久化超级块；`on-flush` 将中间提交的超级块刷盘延迟至显式 `FlushFileBuffers` / `Sync()` / `unmount` 或热升级交接时统一落盘。

| 引擎 | `-post-sb-sync` 策略 | W1 缓存写 (MiB/s) | W1 同步写 (MiB/s) | 提交次数 | `pre_sb_sync` (µs) | `post_sb_sync` (µs) | VHDX `sync` 次数 | SHA-256 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| Go | `always`（默认） | 1,926.7 | 475.9 | 5 | 148,222 | 3,822 | 10 | ✅ |
| Go | `on-flush` | 1,869.7 | 467.3 | 5 | 157,931 | 1,073 | 6 | ✅ |
| C# | `always`（默认） | 1,291.9 | 329.2 | 4 | 161,552 | 3,174 | 8 | ✅ |
| C# | `on-flush` | 1,309.8 | 313.9 | 4 | 174,210 | 0 | 5 | ✅ |
| Zig | `always`（默认） | 1,843.4 | 362.7 | 5 | 155,692 | 5,252 | 10 | ✅ |
| Zig | `on-flush` | 1,824.1 | 363.2 | 5 | 155,819 | 747 | 6 | ✅ |

**实测结论**：`on-flush` 将 VHDX `sync` 屏障次数几乎减半（Go/Zig `10 → 6`，C# `8 → 5`），并将 `post_sb_sync` 累计耗时降至 `0–1.07 ms`（`always` 为 `3.17–5.25 ms`）。在本地 NVMe SSD 上，3–5 ms 在整轮 256 MiB 写入中占比极小，因此默认的 `always` 几乎不损失吞吐即可获得逐事务超级块持久性；在机械硬盘（HDD）或高延迟存储上，`-post-sb-sync on-flush` 可显著减少额外刷盘屏障。

---

## 5. 并发混合竞争与小文件（W3 & W4）

| 指标 | Go | C# | Zig |
| --- | ---: | ---: | ---: |
| **W3**：4 线程聚合写吞吐 (MiB/s) | **530.5** | 460.3 | 367.7 |
| **W3**：并发元数据延迟 P50（400 轮，ms） | 2.77 | 3.24 | **2.64** |
| **W3**：并发元数据延迟 P99（400 轮，ms） | **38.52** | 62.83 | 98.62 |
| **W3**：并发元数据延迟 Max（400 轮，ms） | **52.41** | 64.06 | 120.99 |
| **W4**：2,000 小文件创建总耗时 / 速率 | **2.99 s（668.4 files/s）** | 3.00 s（665.9 files/s） | 3.13 s（638.1 files/s） |
| **W4**：引擎侧 create / write 耗时 (ms) | 188.1 / 91.3 | **132.0 / 54.0** | 185.6 / 194.5 |
| **W4**：2,000 小文件合并提交次数 | **3** | **3** | 4 |
| **W4**：1,000 次大小写不敏感 `Stat` 总耗时 (ms) | 96.0（✅） | **83.1**（✅） | 86.1（✅） |
| **W4**：`WinFspDirCaseCache` 命中次数 / 目录扫描次数 | 8,001 / **1** | 8,001 / **1** | 6,000 / **1** |

通过拆分提交锁/元数据锁与并发读租约优化，同机基线对比提升显著：Go W3 4T 写由 `405.2` 升至 `530.5 MiB/s`（`+30.9%`），并发元数据 P99 由 `277.41 ms` 骤降至 `38.52 ms`（`-86.1%`，提速 7.2×），Max 由 `278.48 ms` 降至 `52.41 ms`（`-81.2%`）；Zig W3 元数据 P99 由 `270.14 ms` 降至 `98.62 ms`（`-63.5%`），W4 引擎侧 write 耗时由 `562.6 ms` 降至 `194.5 ms`（`-65.4%`）。在 W4 中，三套引擎都将 2,000 个小文件创建合并为仅 3–4 次 COW 事务，且仅扫描目录 1 次即命中全部 1,000 次大小写不敏感查询。

---

## 6. 方案 D 活句柄热升级、自动回滚与边界验证（E1–E5）

方案 D 活句柄热升级通过本机命名管道将内核 `VolumeHandle`、`MountHandle`、所有已打开 WinFsp 文件句柄状态以及运行期覆盖参数（如 `-profile hdd -post-sb-sync always`）无损交接给新进程，旧进程安全脱离而不断开 `S:` 盘，也不使应用已持有的文件句柄失效。

| 指标 | Go | C#（单文件 JIT）* | Zig |
| --- | ---: | ---: | ---: |
| 交接活句柄数（`handles_transferred`） | 2,013 | 2,013 | 2,015 |
| 交接载荷体积（bytes） | 483,801 | 435,572 | 630,188 |
| 排空自定义 OVERLAPPED 分发器（`drain_ms`） | **2.52 ms** | 9.86 ms | 5.01 ms |
| 旧引擎刷盘关闭（`flush_close_ms`） | **6.93 ms** | 9.65 ms | 10.69 ms |
| 句柄复制 + 序列化 + 管道发送 | 3.62 ms | 4.10 ms | **3.30 ms** |
| 备进程接管（`takeover_ms`：接收+解码+开盘+开 FS+导入句柄+启线程） | 13.62 ms | 152.12 ms* | **7.55 ms** |
| 旧进程脱离（`detach_ms`） | **0.00 ms** | 0.19 ms | 0.02 ms |
| **端到端 I/O 交接停顿（`total_ms`）** | **23.06 ms** | 178.88 ms* | **26.14 ms** |
| 含拉起新进程的 CLI 总墙钟耗时 | **146.0 ms** | 936.2 ms* | 206.1 ms |
| 注入失败自动回滚（`-simulate-fail`） | ✅（`105.9 ms`） | ✅（`909.4 ms`） | ✅（`141.0 ms`） |
| 跨 PID 切换后已打开文件句柄连续读写校验 | ✅ 通过 | ✅ 通过 | ✅ 通过 |
| E1 ADS 流 / E2 大小写缓存一致 / E3 截断打洞 | ✅ / ✅ / ✅ | ✅ / ✅ / ✅ | ✅ / ✅ / ✅ |
| E5 `metrics.json` 与 `events.jsonl`（7 类事件，FST 仅读 `1` 节点） | ✅ 通过 | ✅ 通过 | ✅ 通过 |

*\* C# 备进程接管耗时 `152.12 ms`（`standby_decode_ms=28.41`、`standby_vhdx_open_ms=58.75`、`standby_fs_open_ms=37.33`）受本机非 NativeAOT 单文件构建的 CoreCLR JIT 冷启动影响。*

---

## 7. 3×3 跨引擎离线 `check -data` 一致性矩阵（E6）

完成全部 W1–W4 与 E1–E5 压测并卸载 `S:` 后，三套引擎两两交叉对所有 3 份压测产物执行 7 维全数据校验（每份镜像均含 2 份超级块、9 个 chunk、9 个 Free Space Tree 块组、2,014 个 inode 与 100,354 个 BLAKE2b 校验数据扇区）：

| 校验引擎 \ 镜像产出引擎 | C# 产出 VHDX | Go 产出 VHDX | Zig 产出 VHDX |
| --- | ---: | ---: | ---: |
| **Go `check -data`** | ✅ 0 错误（**387.8 ms**） | ✅ 0 错误（**388.6 ms**） | ✅ 0 错误（**389.1 ms**） |
| **Zig `check -data`** | ✅ 0 错误（950.4 ms） | ✅ 0 错误（966.1 ms） | ✅ 0 错误（942.1 ms） |
| **C# `check -data`** | ✅ 0 错误（967.5 ms） | ✅ 0 错误（992.7 ms） | ✅ 0 错误（981.1 ms） |

Go `check -data` 相比基线（`1,251–1,275 ms`）提速 **3.2×** 至 `387.8–389.1 ms`；9 组跨引擎组合全部返回 `errors=0 repaired=0 remaining=0`。

---

## 历史跨文件系统对比索引（`2026-12-05` Hyper-V 虚拟机）

如需查看 `btrfs-win`（Go / C# NativeAOT / Zig 默认与 `-compress zstd`）与 Windows 原生内核态文件系统（**NTFS**、**NTFS `compact /c`**、**ReFS**、**ReFS Integrity Streams**、**ReFS DevDrive**）以及内核态只读原型（`kernel/btrfskm.sys`）、WinFsp `memfs` 的同机横向对比，请查阅专题报告：

- **[`docs/benchmark-report.md`](docs/benchmark-report.md)** —— 采样于 2 vCPU / 4 GiB Hyper-V Windows Server 2025 虚拟机（Build 26100，Defender 实时防护默认开启，WinFsp `2.2.26323.ada6de1`，`2026-12-05 20:02–20:04 UTC`），完整披露了 `NO_BUFFERING` 直读通路差异、页缓存失效现象与在线/离线空间采样边界。
- **该批次核心结论摘要**：启用 `-compress zstd` 时，`btrfs-win` 可压缩写速为 NTFS `compact /c` 的 2.4–2.7× 且物理压缩比达 `15.28×`（对比 NTFS `5.33×`，空间再省 65%），并在 4K 随机写、冷读与 Reflink 0 字节增量克隆上表现突出；而在本地高频小文件构建缓存场景下，受 WinFsp 用户态切换开销所限，**ReFS DevDrive** 仍是原生内核态最优选择；作为天花板参照，`kernel/btrfskm.sys` 在 4C/8G VM 上可达同机 NTFS 104% 顺序热读、105% 4T 并发读，并已实机证实可被 Windows `FltMgr` 与 `fsutil devdrv` 原生接纳为 `Trusted DevDrive`。
