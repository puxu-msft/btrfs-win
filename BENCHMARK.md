English | [简体中文](BENCHMARK.zh.md) | [README](README.md)

# btrfs-win Benchmarks

This document provides the consolidated performance, memory, durability, live-upgrade, and cross-filesystem benchmark reference for `btrfs-win` across its three user-mode WinFsp 2.2 engines (**Go 1.27.4**, **C# .NET 11.0.100 NativeAOT**, and **Zig 0.17.1 `ReleaseFast`**). Every figure below comes directly from automated benchmark JSON artifacts; different test environments and measurement boundaries are explicitly separated.

---

## 1. Summary & Engine Selection

### Official `v0.3.4` Three-Language Snapshot (Bare-Metal Windows Server 2025, NVMe SSD, 2 GiB Dynamic VHDX, `-csum blake2 -profile ssd -compress zstd`, Temporary Benchmark-Only Defender Exclusion)

| Dimension | Go (`10.17 MiB`) | C# NativeAOT (`9.33 MiB`) | Zig (`4.19 MiB`) |
| --- | ---: | ---: | ---: |
| W1 256 MiB Incompressible Sync Write / Direct Read (MiB/s) | 518.5 / 904.5 | 516.9 / 969.0 | **546.7** / **1,029.4** |
| W2 256 MiB Compressible `zstd` Sync Write / Direct Read (MiB/s) | 1,084.7 / 1,034.3 | **1,211.0** / 922.5 | 1,164.8 / **1,044.9** |
| W3 4T Concurrent Write / Concurrent Metadata P99 (MiB/s / ms) | 558.9 / 29.66 | **576.5** / 178.01* | 563.9 / **17.44** |
| W4 2,000 Small Files / 1,000 Case-Insensitive `Stat` | 719.0 f/s / 81.1 ms | 703.3 f/s / 84.9 ms | **719.6 f/s** / **78.7 ms** |
| Option D Live Upgrade Pause (2,007 Active Handles, `total_ms`) | **13.62 ms** | 24.43 ms | 50.56 ms |
| Offline 7-Dimension `check -data` (ms, 100,352 BLAKE2b Sectors) | 392.2–404.6 | 358.9–372.1 | **310.5–324.1** |
| Idle Working Set / Private Memory (MiB) | 18.2 / 53.7 | 15.4 / **7.1** | **11.3** / 41.9 |
| Peak / Post-Stress Working Set (MiB) | 450.9 / 450.9 | 441.9 / 403.3 | **336.8** / **266.4** |

*\* To isolate engine behavior from external AV scanning, the main Section 2 run passed `-ExcludeBenchmarkDriveFromDefender` for the temporary test drive (`S:\`) and workspace only, automatically restoring Defender exclusions on exit. In the paired default-Defender control run (Section 2.7), C# W3 metadata P99 dropped to **`7.82 ms` / Max `12.23 ms`** (Go `41.78 ms`, Zig `23.12 ms`).*

**Key Takeaways:**

- **Zig (`btrfs-win-zig.exe`)** ships the smallest standalone binary (`4.19 MiB` `amd64` / `3.44 MiB` `arm64`), maintains the lowest working set across idle, peak, and post-stress phases (`11.3 / 336.8 / 266.4 MiB`), leads incompressible sync writes (`546.7 MiB/s`), both W1/W2 `NO_BUFFERING` direct reads (`1,029.4 / 1,044.9 MiB/s`), concurrent metadata P99 (`17.44 ms` / Max `19.40 ms`), 2,000 small files (`719.6 f/s`), 1,000 CI `Stat` (`78.7 ms`), offline `check -data` (`310.5–324.1 ms`), and cross-engine takeover (`6.44 ms` on `go -> zig`).
- **C# NativeAOT (`btrfs-win-csharp.exe`)** leads `zstd` compressed sync writes (`1,211.0 MiB/s`), 4-thread mixed writes (`576.5 MiB/s`), and idle private memory (`7.1 MiB`), reaches `969.0 MiB/s` W1 direct read and `7.82 ms` W3 P99 in the control pass, checks 100,352 BLAKE2b sectors in `358.9–372.1 ms`, runs 2,007-handle live upgrade in `24.43 ms`, and bundles the REST API control plane (`ui`).
- **Go (`btrfs-win-go.exe`)** delivers the shortest same-engine 2,007-handle live-upgrade pause (`13.62 ms`), fastest rollback (`95.5 ms`), fastest `zstd` compression CPU time (`13.1 ms`), consistently low W3 metadata tail latency (`29.66 ms` P99), `1,084.7 / 1,034.3 MiB/s` W2 write/read, zero-CGO static builds, and the built-in REST API control plane (`ui`).
- **Where the External Ceilings Sit**: All three engines surpass bare host NTFS uncompressed sync write (`993.7 MiB/s`) under `zstd` (`1,084.7–1,211.0 MiB/s`) and reach `52–55%` of bare NTFS on incompressible data (`516.9–546.7 MiB/s`) despite full BLAKE2b checksums + COW + dynamic VHDX double barriers. Even with Defender temporarily excluded, **`78.4–85.7%`** of W4 small-file wall time and **`24.3–27.9%`** of W1 direct-read wall time sit outside the Btrfs engines in WinFsp kernel/user IPC and Windows I/O Manager (Section 2.7). For heavy local tiny-file build caches, **ReFS DevDrive** remains faster (Section 3).

---

## 2. Three-Language Engine Benchmarks (`v0.3.4` Official Binaries, Bare-Metal NVMe)

### 2.1 Test Environment & Methodology

| Item | Bare-Metal Host Specification |
| --- | --- |
| CPU | Intel Core i9-10900X @ 3.70 GHz (10 cores / 20 logical processors; SSE4.2, PCLMULQDQ, POPCNT, BMI1, BMI2, AVX2, FMA, ERMS, AVX-512F/CD/DQ/BW/VL/VNNI) |
| Memory | 223.7 GiB physical RAM |
| OS | Microsoft Windows Server 2025 Standard (`10.0.26100` / Build 26100) |
| Host Storage | KIOXIA KXG60ZNV1T02 1 TB NVMe SSD (GPT) |
| WinFsp | WinFsp 2.2 (`2.2.26323.ada6de1`) |
| Tested Binaries | Official GitHub Release `v0.3.4` Windows `amd64` executables (Go 1.27.4, C# .NET 11.0.100 NativeAOT, Zig 0.17.1 `ReleaseFast`; default `oss` codec/hash backend) |
| Volume & Mount Config | Fresh 2 GiB dynamic VHDX per engine mounted on `S:`; `-csum blake2`, `-profile ssd`, `-compress zstd`, Option D custom OVERLAPPED dispatcher active, default NTFS ADS streams enabled |
| Defender Measurement Mode | Main run (`Sections 2.2–2.6`): explicit opt-in `-ExcludeBenchmarkDriveFromDefender` (temporarily excludes only `S:\` and the scratch folder, auto-removed and verified identical to baseline on exit). Paired control run (`Section 2.7`): Windows Defender real-time protection ON with zero benchmark exclusions. |

**Workload Definitions (`tests/benchmarks/Run-UnifiedBenchmark.ps1`):**

- **Timing isolation**: All sequential throughput figures use binary `MiB/s` (`2^20 B/s`). Expected SHA-256 digests are precomputed outside the write timer, and `DirectReadSha256` times only the Win32 `ReadFile` (`FILE_FLAG_NO_BUFFERING`) syscalls while still computing a full byte-for-byte SHA-256 verification on every read chunk.
- **W1 (256 MiB Incompressible)**: 64 × 4 MiB high-entropy blocks written via `WriteFile` (buffered rate) + `FlushFileBuffers` (sync rate), followed by `FILE_FLAG_NO_BUFFERING` direct read and SHA-256 verification. Run under `-post-sb-sync on-flush` in the main pass and repeated under `-post-sb-sync always` on a fresh 2 GiB VHDX for A/B durability comparison.
- **W2 (256 MiB Compressible)**: 64 × 4 MiB structured JSON log payload under `-compress zstd`; buffered write + `FlushFileBuffers` sync write + `NO_BUFFERING` direct read + SHA-256 verification.
- **W3 (8-Thread Mixed Contention)**: 4 writer threads writing 4 × 32 MiB (`128 MiB` total) concurrently against 4 metadata threads executing 100 rounds each (`400` rounds total: Create + 4 KiB write + Stat + Rename + Delete) with P50 / P99 / Max latency tracking.
- **W4 (Small Files & Case-Insensitive `Stat`)**: Create and write 2,000 × 2 KiB files in one directory, followed by 1,000 case-insensitive `Stat` lookups exercising `WinFspDirCaseCache`, with automatic `metrics.json` attribution separating engine callbacks (`w4_engine_total_cb_ms`) from external OS + WinFsp + Defender time.
- **Live Upgrade & 3×3 Interop**: Open an active handle after W4 (with 2,007 tracked handles), verify `-simulate-fail` automatic rollback, perform a zero-disconnect live upgrade (`-profile hdd -post-sb-sync always`) while keeping the handle open, unmount, and run a 3×3 cross-engine offline `check -data` matrix. Separately, `tests/contract/Run-ContractSuite.ps1 -Scenarios winfsp-cross-engine-upgrade` measures a closed three-engine live-upgrade ring (`csharp -> go -> zig -> csharp`) with two concurrent handles open on the same file.

### 2.2 Binary Size, Cold Lifecycle & Memory Footprint

| Metric | Go 1.27.4 | C# NativeAOT | Zig 0.17.1 (`ReleaseFast`) |
| --- | ---: | ---: | ---: |
| Official `windows-amd64` binary size | 10.17 MiB (`10,659,840 B`) | 9.33 MiB (`9,779,200 B`) | **4.19 MiB** (`4,391,424 B`) |
| Official `windows-arm64` binary size | 9.07 MiB (`9,510,400 B`) | 9.26 MiB (`9,708,544 B`) | **3.44 MiB** (`3,607,552 B`) |
| `mkfs -vhdx -size 2G -csum blake2` (ms) | 98.7 | 117.2 | **93.7** |
| Cold `mount` to ready (ms) | 141.6 | 1,039.7* | **135.9** |
| `unmount` (ms) | 284.3 | 228.5 | **202.9** |
| Idle Working Set / Private (MiB) | 18.2 / 53.7 | 15.4 / **7.1** | **11.3** / 41.9 |
| Peak Working Set under stress (MiB) | 450.9 | 441.9 | **336.8** |
| Post-stress Working Set / Private (MiB) | 450.9 / 508.2 | 403.3 / 436.2 | **266.4** / **310.7** |
| Post-live-upgrade Working Set / Private (MiB) | 22.7 / 57.9 | 38.1 / **28.9** | **15.0** / 52.1 |

*\* First-ever cold launch of the freshly downloaded C# binary on the main run included OS image verification (`1,039.7 ms`); on the warm control run immediately after, C# `mount` took `148.9 ms` (Go `136.6 ms`, Zig `141.7 ms`).*

### 2.3 Sequential Write, Transparent Compression & Direct Read (W1 & W2)

Measured under `-csum blake2 -profile ssd -compress zstd` (main pass with `-post-sb-sync on-flush` and temporary benchmark-only Defender exclusion; see Section 2.5 for `-post-sb-sync always` A/B and Section 2.7 for default-Defender comparison).

#### W1: 256 MiB Incompressible Data

| Metric | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| Buffered write (MiB/s) | 2,078.5 | 2,094.0 | **2,217.8** |
| Sync write (`FlushFileBuffers`, MiB/s) | 518.5 | 516.9 | **546.7** |
| `NO_BUFFERING` direct read (MiB/s) | 904.5 | 969.0 | **1,029.4** |
| Direct read breakdown: `wall` = `cb_read` + `winfsp_ipc` (ms) | 283.0 = 214.2 + 68.8 | 264.2 = 197.8 + **66.4** | **248.7** = **179.3** + 69.4 |
| 4 KiB entropy micro-probe skip rate | **100%** (2,048 skips / 0 tries) | **100%** (2,048 skips / 0 tries) | **100%** (2,048 skips / 0 tries) |
| Data extent write calls (`w1_data_write_calls`) | **33** | 260 | **33** |
| Commits / VHDX `sync` calls | 5 / 6 | 5 / 6 | 5 / 10 |
| Full SHA-256 readback verification | ✅ PASS | ✅ PASS | ✅ PASS |

#### W2: 256 MiB Compressible Data (`-compress zstd`)

| Metric | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| Buffered write (MiB/s) | 2,536.0 | 2,686.6 | **2,739.7** |
| Sync write (`FlushFileBuffers`, MiB/s) | 1,084.7 | **1,211.0** | 1,164.8 |
| `NO_BUFFERING` direct read (MiB/s) | 1,034.3 | 922.5 | **1,044.9** |
| Compression ratio (`268,435,456 B` → `8,388,608 B`) | **32.0×** | **32.0×** | **32.0×** |
| Compression CPU time (`w2_compress_us`) | **13.1 ms** (`13,063 µs`) | 19.5 ms (`19,452 µs`) | 20.3 ms (`20,315 µs`) |
| Data extent write calls (`w2_data_write_calls`) | **8** | 40 | 10 |
| Full SHA-256 readback verification | ✅ PASS | ✅ PASS | ✅ PASS |

All three engines skip 100% of incompressible W1 extents at the 4 KiB entropy micro-probe without invoking `zstd`, compress W2 to the exact same byte-for-byte physical output (`8,388,608 B`, `32.0×`), and exceed `1,084 MiB/s` on `zstd` sync writes.

### 2.4 Concurrent Mixed Contention & Small Files (W3 & W4)

| Metric | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| **W3**: 4-thread aggregate write throughput (MiB/s) | 558.9 | **576.5** | 563.9 |
| **W3**: Concurrent metadata latency P50 (400 rounds, ms) | 2.39 | **2.28** | 2.39 |
| **W3**: Concurrent metadata latency P99 (400 rounds, ms) | 29.66 | 178.01* (`7.82` control) | **17.44** |
| **W3**: Concurrent metadata latency Max (400 rounds, ms) | 49.96 | 183.29* (`12.23` control) | **19.40** |
| **W4**: 2,000 small files wall time / creation rate | 2.78 s (719.0 f/s) | 2.84 s (703.3 f/s) | **2.78 s (719.6 f/s)** |
| **W4**: Coalesced COW commits during 2,000 small files | 2 | **1** | **1** |
| **W4**: 1,000 case-insensitive `Stat` lookups (ms) | 81.1 (✅) | 84.9 (✅) | **78.7** (✅) |
| **W4**: Engine callbacks (`w4_engine_total_cb_ms`) / External OS+WinFsp (`%`) | 617.8 ms / 2,244.8 ms (`78.4%`) | **418.9 ms** / 2,509.8 ms (`85.7%`) | 467.3 ms / 2,390.9 ms (`83.6%`) |
| **W4**: `WinFspDirCaseCache` hits / directory scans | 8,002 / **1** | 8,334 / **1** | 6,001 / **1** |

### 2.5 Durability Controls & Overhead (`-post-sb-sync` & `-vhdx-log`)

`btrfs-win` separates two orthogonal durability layers so users can pick the exact safety/throughput balance for their storage medium:

1. **Btrfs superblock flush policy (`-post-sb-sync always|on-flush`, default `always`)**: Every commit always performs a mandatory `pre_sb_sync` barrier before writing superblocks. `-post-sb-sync always` also forces a post-superblock `FlushFileBuffers` on every intermediate background commit; `-post-sb-sync on-flush` defers that extra barrier until an explicit `FlushFileBuffers`, `Sync()`, unmount, or live-upgrade handoff. Measured on 256 MiB W1 incompressible transfers on the bare-metal NVMe host:

| Engine | `-post-sb-sync` | W1 Buffered (MiB/s) | W1 Sync (MiB/s) | Commits | `pre_sb_sync` (µs) | `post_sb_sync` (µs) | VHDX `sync` Calls | SHA-256 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| Go | `always` (default) | 2,244.3 | 532.9 | 5 | 151,753 | 4,497 | 10 | ✅ |
| Go | `on-flush` | 2,078.5 | 518.5 | 5 | 147,535 | 590 | 6 | ✅ |
| C# NativeAOT | `always` (default) | 2,148.1 | 524.8 | 4 | 150,393 | 4,414 | 8 | ✅ |
| C# NativeAOT | `on-flush` | 2,094.0 | 516.9 | 5 | 146,066 | 0 | 6 | ✅ |
| Zig | `always` (default) | 2,107.3 | 533.2 | 5 | 150,498 | 4,156 | 10 | ✅ |
| Zig | `on-flush` | 2,217.8 | 546.7 | 5 | 151,109 | 757 | 10 | ✅ |

On local NVMe, `always` adds only `4.2–4.5 ms` of cumulative `post_sb_sync` time across a 256 MiB transfer, keeping strict per-commit superblock durability essentially free while `on-flush` cuts VHDX `sync` calls on high-latency HDDs or remote storage.

2. **VHDX metadata BAT journaling (`-vhdx-log`, default off on `mount`, default on in `vhdx compact`)**: Enabling `[MS-VHDX]` circular-log journaling on dynamic block allocation adds header `LogGuid` switches and journal flush barriers whenever a brand-new VHDX block is allocated (steady-state overwrites to already-allocated blocks do not touch the BAT and incur ~0% overhead). Measured in dedicated new-block allocation microbenchmarks:

| Engine | New-Block Allocation Microbenchmark | `-vhdx-log` Off (Default) | `-vhdx-log` On | Relative Latency |
| --- | --- | ---: | ---: | ---: |
| Go (`go/pkg/vhdx`) | 16 × new 2 MiB BAT allocations + `Sync` | 39.01 ms/op | 237.96 ms/op | **6.10×** |
| C# (`BtrfsWin.Core`) | Dynamic / differencing new-block allocation | 1.00× baseline | Dynamic **2.21×** / Diff **11.3×** | **2.21× / 11.3×** |
| Zig (`zig/src/vhdx.zig`) | 32 × new-block BAT allocations | 1.00× baseline | **2.06×** | **2.06×** |

### 2.6 Option D Live Upgrade & 3×3 Cross-Engine Integrity

#### Same-Engine Live Upgrade (2,007 Active Handles, `-profile hdd -post-sb-sync always`) & Rollback

| Metric | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| Active handles transferred | 2,007 | 2,007 | 2,007 |
| Handoff payload size (bytes) | 482,577 | 434,502 | 514,784 |
| Drain custom OVERLAPPED dispatcher (`drain_ms`) | **2.63 ms** | 14.32 ms | 15.42 ms |
| Flush & close old FS (`flush_close_ms`) | **0.00 ms** | 0.16 ms | 24.90 ms |
| Export + serialize + pipe send | 2.56 ms | **1.48 ms** | 2.84 ms |
| Standby takeover (`takeover_ms`) | 10.99 ms | 9.87 ms | **7.70 ms** |
| **Total I/O handoff pause (`total_ms`)** | **13.62 ms** | 24.43 ms | 50.56 ms |
| End-to-end CLI wall time incl. process spawn | **130.1 ms** | 196.3 ms | 187.7 ms |
| Simulated-failure automatic rollback (`-simulate-fail`) | ✅ (`95.5 ms`) | ✅ (`154.3 ms`) | ✅ (`148.4 ms`) |

#### Cross-Engine Live-Upgrade Ring (`csharp -> go -> zig -> csharp`, 2 Concurrent Handles on Same File + Auxiliary Handle)

| Hop | Profile / `-post-sb-sync` Override | Drain / Flush-Close | Standby Takeover | Total I/O Pause (`total_ms`) | CLI Wall Time | Data Integrity |
| --- | --- | ---: | ---: | ---: | ---: | :---: |
| `csharp -> go` | `hdd` / `on-flush` | 2.46 ms / 0.33 ms | 6.26 ms | **9.16 ms** | 147.09 ms | ✅ PASS |
| `go -> zig` | `ssd` / `always` | 2.01 ms / 0.00 ms | 4.43 ms | **6.44 ms** | 89.62 ms | ✅ PASS |
| `zig -> csharp` | `hdd` / `on-flush` | 14.58 ms / 4.04 ms | 5.04 ms | **23.81 ms** | 157.97 ms | ✅ PASS |

After completing the closed three-engine ring and unmounting, all three engines verified the resulting VHDX with `check -data` (0 errors: C# `55.61 ms`, Go `48.90 ms`, Zig `41.72 ms`).

#### 3×3 Cross-Engine Offline `check -data` Matrix (Post-Stress 2 GiB VHDX, 100,352 BLAKE2b Sectors)

| Checker \ Image Producer | C# NativeAOT VHDX | Go VHDX | Zig VHDX |
| --- | ---: | ---: | ---: |
| **Zig `check -data`** | ✅ 0 errors (**310.5 ms**) | ✅ 0 errors (**324.1 ms**) | ✅ 0 errors (**322.2 ms**) |
| **C# NativeAOT `check -data`** | ✅ 0 errors (358.9 ms) | ✅ 0 errors (368.6 ms) | ✅ 0 errors (372.1 ms) |
| **Go `check -data`** | ✅ 0 errors (392.2 ms) | ✅ 0 errors (404.6 ms) | ✅ 0 errors (402.8 ms) |

### 2.7 Bottlenecks & System Ceilings (External vs Engine Attribution)

To separate engine-internal work from external Windows, WinFsp, VHDX, NVMe, and Defender ceilings, we ran paired A/B measurements on the exact same `v0.3.4` official binaries with Windows Defender real-time protection active (default) versus temporary benchmark-only exclusions (`-ExcludeBenchmarkDriveFromDefender`), alongside bare host NTFS on the same NVMe drive.

#### A. External Bottleneck #1 — W4 Small Files: Defender Real-Time Scan + WinFsp Kernel/User IPC

| Engine (`v0.3.4`) | Defender Mode | W4 2,000 Files Rate / Wall | W4 Total Wall (`+1k Stat`, ms) | Engine All-8 Callbacks (`w4_engine_total_cb_ms`) | External OS + WinFsp + Defender (`ms` / `%`) |
| --- | --- | ---: | ---: | ---: | ---: |
| **Go** | Default ON (no exclusion) | 660.0 f/s (`3.03 s`) | 3,117.7 | 699.9 ms (`create=178.0`, `write=87.9`) | 2,417.8 ms (**`77.6%`**) |
| **Go** | Temp test exclusion (`+8.9%`) | **719.0 f/s** (`2.78 s`) | 2,862.7 | 617.8 ms (`create=139.9`, `write=54.2`) | 2,244.8 ms (**`78.4%`**) |
| **C# NativeAOT** | Default ON (no exclusion) | 678.0 f/s (`2.95 s`) | 3,022.3 | 552.7 ms (`create=123.5`, `write=14.1`) | 2,469.6 ms (**`81.7%`**) |
| **C# NativeAOT** | Temp test exclusion (`+3.7%`) | **703.3 f/s** (`2.84 s`) | 2,928.8 | **418.9 ms** (`create=117.5`, `write=13.7`) | 2,509.8 ms (**`85.7%`**) |
| **Zig** | Default ON (no exclusion) | 683.5 f/s (`2.93 s`) | 3,010.4 | 523.4 ms (`create=177.9`, `write=162.4`) | 2,486.9 ms (**`82.6%`**) |
| **Zig** | Temp test exclusion (`+5.3%`) | **719.6 f/s** (`2.78 s`) | 2,858.2 | 467.3 ms (`create=169.3`, `write=111.4`) | 2,390.9 ms (**`83.6%`**) |

- **Quantified evidence**: Temporarily excluding the test drive removes `93–255 ms` (`+3.7%` to `+8.9%`) of steady-state `.dat` Defender scanning overhead. Crucially, **even after Defender is excluded**, all 8 Btrfs WinFsp callbacks combined (`create`/`write`/`open`/`close`/`cleanup`/`set_file_size`/`set_basic_info`/`get_sec_by_name`) account for only **`14.3–21.6%`** of total W4 wall time (`418.9–617.8 ms`); the remaining **`78.4–85.7%` (`2,244.8–2,509.8 ms`)** is external Windows I/O Manager + WinFsp kernel/user IPC round-trip overhead per file.

#### B. External Bottleneck #2 — W1 Incompressible Sync Write: Dynamic VHDX + Host NVMe Flush Barriers

- **Bare host NTFS on the exact same NVMe drive**: `2,150.9 MiB/s` buffered write, **`993.7 MiB/s`** sync write (`WriteFile` + single `FlushFileBuffers`, zero COW, zero data checksums, zero VHDX BAT allocation, zero WinFsp IPC).
- **Per-phase engine ledger on 256 MiB W1**: Multi-core SIMD BLAKE2b across 65,536 sectors takes only **`29.4–32.8 ms`** (~6% of wall time: Go `30.1 ms`, C# `32.8 ms`, Zig `29.4 ms`). Over **60%** of wall time sits in external storage/VHDX I/O: writing and growing 256 MiB of dynamic VHDX blocks (`data_write = 147.9–155.9 ms`) plus the mandatory payload + BAT flush barriers (`pre_sb_sync = 146.1–151.1 ms` in `v0.3.4`). Achieving `516.9–546.7 MiB/s` (`52–55%` of bare NTFS) with full BLAKE2b + COW + dynamic VHDX puts all three engines near the dynamic-VHDX hardware floor; once `zstd` compresses 256 MiB to 8 MiB in W2, all three engines surpass bare uncompressed NTFS (`1,084.7–1,211.0 MiB/s`).

#### C. External Bottleneck #3 — W1 `NO_BUFFERING` Direct Read: WinFsp IPC Copy Boundary

| Metric (256 MiB W1 `NO_BUFFERING` Direct Read) | Bare Host NTFS | Go (`v0.3.4`) | C# NativeAOT (`v0.3.4`) | Zig (`v0.3.4`) |
| --- | ---: | ---: | ---: | ---: |
| Direct read throughput (Defender excluded / default, MiB/s) | **1,905.3** | 904.5 / 963.0 | 969.0 / 929.7 | **1,029.4** / 979.0 |
| Total `ReadFile` wall time (excluded, ms) | 134.4 | 283.0 | 264.2 | **248.7** |
| Engine `cb_read_ms` inside Btrfs (`%` of wall) | — | 214.2 ms (`75.7%`) | 197.8 ms (`74.9%`) | **179.3 ms** (`72.1%`) |
| External `winfsp_ipc_ms` outside engine (`%` of wall) | — | 68.8 ms (**`24.3%`**) | **66.4 ms** (**`25.1%`**) | 69.4 ms (**`27.9%`**) |

All three engines pay a near-identical **`66.4–69.4 ms` (`24.3–27.9%`)** fixed external WinFsp kernel/user IPC & buffer-copy tax on 256 MiB `NO_BUFFERING` direct reads (before counting host NTFS/VHDX backing reads and BLAKE2b verification inside `cb_read`).

#### D. W3 Concurrent Metadata Tail Latency (Async 1× Staged Metadata + Anti-Starvation Backpressure)

| Engine (`v0.3.4`) | Defender-Excluded Main Run (4T Write / P50 / P99 / Max) | Default-Defender Control Run (4T Write / P50 / P99 / Max) |
| --- | --- | --- |
| **Go** | `558.9 MiB/s` / `2.39 ms` / `29.66 ms` / `49.96 ms` | **`582.6 MiB/s`** / `2.58 ms` / `41.78 ms` / `50.59 ms` |
| **C# NativeAOT** | **`576.5 MiB/s`** / **`2.28 ms`** / `178.01 ms` / `183.29 ms` | `554.6 MiB/s` / **`2.36 ms`** / **`7.82 ms`** / **`12.23 ms`** |
| **Zig** | `563.9 MiB/s` / `2.39 ms` / **`17.44 ms`** / **`19.40 ms`** | `516.8 MiB/s` / `2.52 ms` / `23.12 ms` / `37.87 ms` |

With small-write anti-starvation headroom across all three engines and C#'s async 1× staged-metadata flush wake-up, C# reached **`7.82 ms` P99 / `12.23 ms` Max** on the default-Defender run (while an occasional synchronous commit boundary hit `178.01 ms` in the main pass), Zig held **`17.44–23.12 ms` P99**, and Go held **`29.66–41.78 ms` P99**.

---

## 3. Cross-Filesystem Reference: `btrfs-win` vs NTFS / ReFS / ReFS DevDrive

To evaluate how user-mode WinFsp Btrfs compares against native Windows kernel filesystems, a separate 10-target suite was executed on a **Hyper-V Windows Server 2025 VM** (Build 26100, 2 vCPU / 4 GiB RAM on Intel Core i9-10900X host, Windows Defender real-time protection ON, WinFsp `2.2.26323.ada6de1`). Each target used a fresh dynamic VHDX mounted on `Z:` (2 GiB for NTFS/ReFS/ReFS Integrity/Btrfs; 50 GiB minimum volume for ReFS DevDrive; Btrfs formatted with `crc32c`, `DATA|SINGLE`, `METADATA|DUP`).

**Four Essential Measurement Boundaries (Do Not Mix with Section 2):**

1. **Binary `MiB/s` (`2^20 B/s`)**: All throughput figures in Sections 3.1 and 3.2 use `bytes / 1,048,576 / seconds`.
2. **`NO_BUFFERING` direct-read path (`*`)**: On native kernel filesystems (NTFS / ReFS / DevDrive), `FILE_FLAG_NO_BUFFERING` bypasses all VM caching and hits `vhdmp.sys` + virtual SCSI (`205–218 MiB/s`, `4.9k–5.0k IOPS`). On user-mode `btrfs-win`, `NO_BUFFERING` bypasses WinFsp's Cache Manager while the engine's backing `.vhdx` handle still reads through VM NTFS page cache + B-tree LRU cache — thus measuring WinFsp IPC + B-tree lookup + checksum/decompression throughput rather than raw physical disk throughput.
3. **`RandR4K_Cached` eviction (`*`)**: Because this suite runs `RandRead4KCached` immediately after `NO_BUFFERING` reads, native NTFS/ReFS flush and invalidate their Cache Manager mapping (`5.0k–6.0k IOPS`; without prior `NO_BUFFERING` eviction, same-VM NTFS reaches `207,749 IOPS` and WinFsp `memfs` reaches `220,953 IOPS`), whereas WinFsp retains its cached pages (`231k–246k IOPS`).
4. **Online vs offline space accounting**: Clone space deltas (Section 3.2) are measured online via `GetDiskFreeSpaceExW` before and after cloning (ReFS completes `FSCTL_DUPLICATE_EXTENTS_TO_FILE` in `2.96–7.11 ms` while immediate volume-free reporting still reflects ~32 MiB; Btrfs reports `0 B` on 5 of 6 samples and `32,768 B` on `btrfs_zig_zstd`). Compressible-write space occupancy (Section 3.2) for Btrfs is measured offline from exact superblock `BytesUsed` delta (`2,195,456 B` across all three engines).

### 3.1 Sequential, Random & 4-Thread Read Throughput + 500×1 KiB Metadata

`SeqW`: 32 MiB incompressible write + `Flush(true)`; `ColdR`: remounted/dismounted cold read; `CacheR`: hot sequential read; `DirR`: `NO_BUFFERING` 64 KiB read; `RandR4K`: 4,000 × 4 KiB random reads; `RandW4K`: 2,000 × 4 KiB random overwrites + `Flush(true)`; `Conc4T`: 4 threads × 32 MiB concurrent read.

| Target | SeqW (MiB/s) | ColdR (MiB/s) | CacheR (MiB/s) | DirR* (MiB/s) | RandW4K (IOPS) | Conc4T Cch / Dir* (MiB/s) | 500×1K Create / Read / Del (ops/s) |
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

### 3.2 Transparent Compression & Reflink Block Cloning (32 MiB)

| Target | 32 MiB Compressible Write (MiB/s) | Physical Bytes Used / Ratio | 32 MiB Clone Mechanism & Time | Online Clone Vol Delta |
| --- | ---: | ---: | --- | ---: |
| `ntfs` (default) | **863.77** | 32.00 MiB / 1.00× | `File.Copy` (45.42 ms) | +32.00 MiB |
| `ntfs` (`compact /c` LZNT1) | 92.69 | 6.00 MiB / 5.33× | — | — |
| `refs` | 534.58 | 32.00 MiB / 1.00× | `FSCTL_DUPLICATE_EXTENTS` (**2.96 ms**) | ~32 MiB (see boundary #4) |
| `refs_integrity` | 505.04 | 32.00 MiB / 1.00× | `FSCTL_DUPLICATE_EXTENTS` (4.96 ms) | ~32 MiB (see boundary #4) |
| `refs_devdrive` | 557.82 | 32.00 MiB / 1.00× | `FSCTL_DUPLICATE_EXTENTS` (7.11 ms) | ~32 MiB (see boundary #4) |
| `btrfs_go` (`-compress zstd`) | 220.09 | **2.09 MiB / 15.28×** (`2,195,456 B`) | `IOCTL_BTRFS_CLONE_RANGE` (11.29 ms) | **0 B** |
| `btrfs_csharp` (`-compress zstd`) | 245.78 | **2.09 MiB / 15.28×** (`2,195,456 B`) | `IOCTL_BTRFS_CLONE_RANGE` (13.41 ms) | **0 B** |
| `btrfs_zig` (`-compress zstd`) | **252.10** | **2.09 MiB / 15.28×** (`2,195,456 B`) | `IOCTL_BTRFS_CLONE_RANGE` (41.84 ms) | 32,768 B |

`btrfs-win` with `-compress zstd` writes compressible text/log data **2.4–2.7× faster** than NTFS `compact /c` while using **65% less space** (`2.09 MiB` vs `6.00 MiB`; ReFS/DevDrive have no transparent compression and consume the full `32.00 MiB`).

### 3.3 Windows Defender Real-Time Protection vs Opt-In Exclusions

`btrfs-win` never modifies Windows Defender policy automatically; exclusions are strictly opt-in via `defender add -confirm` and reversible via `defender remove`. Measured on the Hyper-V VM with `btrfs-win-go.exe` (32 MiB sequential + 500 × 1 KiB small files):

| State & Exclusion Policy | 32 MiB SeqW (MiB/s) | 32 MiB HotR (MiB/s) | 500×1K Create (ops/s / ms) | 500×1K Read (ops/s) | 500×1K Delete (ops/s) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cold boot first run — Default (no exclusions) | 244.69 | 3,074.47 | 148.9 / 3,357.1 ms | 6,729.5 | 6,382.9 |
| Cold boot first run — Exclude `Z:\` | 215.39 | 2,872.22 | 612.1 / 816.9 ms | 6,894.7 | 6,837.0 |
| Cold boot first run — Exclude `btrfs-win-go.exe` | 232.37 | 2,881.61 | **772.5** / **647.2 ms** | 5,568.0 | 6,756.0 |
| Cold boot first run — Exclude `Z:\` + process | 240.74 | 3,156.85 | 764.7 / 653.8 ms | **7,878.5** | 6,500.4 |
| Warm steady state — Default (no exclusions) | 239.88 | 3,023.23 | 701.8 / 712.5 ms | 6,993.8 | 6,512.2 |
| Warm steady state — Exclude `Z:\` | 219.40 | **3,135.56** | **780.3** / **640.8 ms** | 7,153.9 | **6,870.3** |
| Warm steady state — Exclude `btrfs-win-go.exe` | **247.46** | 2,874.49 | 765.2 / 653.4 ms | 5,711.8 | 6,488.2 |
| Warm steady state — Exclude `Z:\` + process | 228.43 | 3,045.47 | 715.6 / 698.8 ms | **7,650.7** | 6,429.9 |

Opt-in exclusions remove **4.1–5.2×** cold-boot scan spikes during initial binary/file bursts; in warm steady state, WinFsp IPC dominates and default Defender real-time protection remains within ~11% of excluded create speed.

### 3.4 Architecture Ceiling: WinFsp `memfs` vs Native Kernel Read-Only Prototype (`kernel/btrfskm.sys`)

1. **WinFsp official in-memory `memfs` (same 2 vCPU / 4 GiB VM, zero disk I/O, zero checksums)**: `DirR = 599.28 MiB/s`, `CacheR = 3,410.75 MiB/s`, `RandR4K Dir = 11,486 IOPS`, `RandR4K Cch = 220,953 IOPS`, `500×1K Create = 671.5 ops/s`. `btrfs-win` matches or exceeds `memfs` on reads and small-file creation even with real B-trees and CRC32C checksums, confirming that the remaining user-mode ceiling is the WinFsp kernel/user IPC boundary.
2. **Native Windows kernel-mode read-only prototype (`kernel/btrfskm.sys`, 4 vCPU / 8 GiB Windows Server 2025 VM with `CcCopyRead` / `FsRtlCopyRead` FastIo)**:

| Metric (4 vCPU / 8 GiB VM) | `kernel/btrfskm.sys` | Relative to Same-VM NTFS | Notes |
| --- | ---: | ---: | --- |
| Sequential hot read | 4,832 MiB/s | **104%** | 511/511 files SHA-256 verified, 0 BSOD |
| 4-thread concurrent hot read | 12,441 MiB/s | **105%** | Shared-lock B-tree LRU hot path |
| 4K random FastIo read | 285.6k IOPS | **96.7%** | Direct `FsRtlCopyRead`, zero user-mode switch |

3. **Live native Btrfs DevDrive validation (`kernel/btrfskm.sys`, opt-in and disabled by default)**: Verified on Windows Server 2025 Build 26100 that `FltMgr` and `fsutil devdrv` natively accept `FileSystemName = "Btrfs"` as a `Trusted DevDrive` (detaching non-AV `FileInfo` filters). Cold-mount A/B/A/B timing across 500 small files:

| 500 Small Files (Cold Mount A/B/A/B) | Standard Btrfs Volume (A) | Native Btrfs DevDrive (B) | Measured Speedup |
| --- | ---: | ---: | ---: |
| `GetFileAttributesExW` (`Stat`) | 5.58 ms / 5.22 ms | **3.21 ms / 3.29 ms** | **+58.9% to +73.5%** |
| `CreateFile + ReadFile` | 24.27 ms / 22.28 ms | **17.16 ms / 18.83 ms** | **+18.3% to +41.4%** |

### 3.5 Capability Boundary Summary

| Dimension | `btrfs-win` (User-Mode WinFsp) | NTFS | ReFS / ReFS DevDrive |
| --- | --- | --- | --- |
| Integrity protection | Full data + metadata checksums by default (4 algorithms) + online `scrub` | Metadata journaling only | Metadata default; data Integrity opt-in (disabled by default on DevDrive) |
| Compression & snapshots | Transparent `zstd`/`zlib`/`lzo` + subvolumes & O(1) RW/RO snapshots | LZNT1 / WOF only; volume VSS only | No transparent compression; no subvolumes |
| Linux interoperability | Native byte-for-byte Linux 6.18 bidirectional compatibility + `send`/`receive` | Basic RW via `ntfs3`/`ntfs-3g` | Not supported on Linux |
| Best-fit role on Windows | Portable/VHDX data volumes, BitLocker-backed Btrfs containers, Linux/Windows exchange, compressed archives, live-upgradable mounts | OS boot volume & general Windows system drive | High-frequency local tiny-file build caches (DevDrive) |

---

## 4. Reproduction

All commands run from the repository root on Windows (never target a production drive):

```powershell
# 1. Unified 3-language host benchmark (default Defender policy; add -ExcludeBenchmarkDriveFromDefender in an elevated shell to temporarily exclude only the test drive & scratch dir with automatic cleanup)
.\tests\benchmarks\Run-UnifiedBenchmark.ps1 `
  -Engines @(
    "csharp=C:\opt\btrfs-win\releases\v0.3.4\btrfs-win-csharp-windows-amd64.exe",
    "go=C:\opt\btrfs-win\releases\v0.3.4\btrfs-win-go-windows-amd64.exe",
    "zig=C:\opt\btrfs-win\releases\v0.3.4\btrfs-win-zig-windows-amd64.exe"
  ) `
  -JsonOut .\bench_v034.json

# Optional (elevated PowerShell): opt-in temporary Defender exclusion for test drive + scratch dir (auto-removed in finally)
.\tests\benchmarks\Run-UnifiedBenchmark.ps1 -ExcludeBenchmarkDriveFromDefender `
  -Engines @(
    "csharp=C:\opt\btrfs-win\releases\v0.3.4\btrfs-win-csharp-windows-amd64.exe",
    "go=C:\opt\btrfs-win\releases\v0.3.4\btrfs-win-go-windows-amd64.exe",
    "zig=C:\opt\btrfs-win\releases\v0.3.4\btrfs-win-zig-windows-amd64.exe"
  ) `
  -JsonOut .\bench_v034_excl.json

# 2. Full 7-scenario contract suite (including same-engine & 3-engine cross-engine live-upgrade rings)
.\tests\contract\Run-ContractSuite.ps1 `
  -RequireWinFsp `
  -Engines @(
    "csharp=C:\opt\btrfs-win\releases\v0.3.4\btrfs-win-csharp-windows-amd64.exe",
    "go=C:\opt\btrfs-win\releases\v0.3.4\btrfs-win-go-windows-amd64.exe",
    "zig=C:\opt\btrfs-win\releases\v0.3.4\btrfs-win-zig-windows-amd64.exe"
  ) `
  -JsonOut .\contract_v034.json

# 3. 10-target Hyper-V cross-filesystem benchmark (btrfs-win vs NTFS / ReFS / ReFS Integrity / ReFS DevDrive)
.\tests\bench_fs_compare.ps1
```
