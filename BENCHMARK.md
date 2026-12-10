English | [简体中文](BENCHMARK.zh.md) | [README](README.md)

# btrfs-win Benchmarks

This document provides the consolidated performance, memory, durability, live-upgrade, and cross-filesystem benchmark reference for `btrfs-win` across its three user-mode WinFsp 2.2 engines (**Go 1.27.4**, **C# .NET 11.0.100 NativeAOT**, and **Zig 0.17.1 `ReleaseFast`**). Every figure below comes directly from automated benchmark JSON artifacts; different test environments and measurement boundaries are explicitly separated.

---

## 1. Summary & Engine Selection

### Official `v0.3.3` Three-Language Snapshot (Bare-Metal Windows Server 2025, NVMe SSD, 2 GiB Dynamic VHDX, `-csum blake2 -profile ssd -compress zstd`)

| Dimension | Go (`10.17 MiB`) | C# NativeAOT (`9.30 MiB`) | Zig (`4.19 MiB`) |
| --- | ---: | ---: | ---: |
| W1 256 MiB Incompressible Sync Write / Direct Read (MiB/s) | 473.7 / 814.7 | **517.2** / **946.0** | 515.1 / 844.6 |
| W2 256 MiB Compressible `zstd` Sync Write / Direct Read (MiB/s) | 954.3 / 819.7 | **1,174.2** / **918.8** | 1,033.0 / 865.7 |
| W3 4T Concurrent Write / Concurrent Metadata P99 (MiB/s / ms) | 523.3 / 34.97 | **607.3** / 159.75* | 521.0 / **19.33** |
| W4 2,000 Small Files / 1,000 Case-Insensitive `Stat` | 628.1 f/s / 111.2 ms | **682.4 f/s** / **80.3 ms** | 656.9 f/s / 93.6 ms |
| Option D Live Upgrade Pause (2,007 Active Handles, `total_ms`) | 20.70 ms | **17.07 ms** | 21.46 ms |
| Offline 7-Dimension `check -data` (ms, 100,352 BLAKE2b Sectors) | 436.1–444.2 | 406.9–428.6 | **389.4–403.8** |
| Idle Working Set / Private Memory (MiB) | 18.8 / 55.1 | 15.4 / **7.2** | **11.5** / 42.7 |
| Peak / Post-Stress Working Set (MiB) | 533.6 / 533.3 | 449.8 / 431.1 | **322.0** / **237.2** |

*\* In a dedicated 3-round W3 stability pass (Section 2.7), all three engines stayed tightly bounded without backpressure starvation: C# P99 `14.44–44.28 ms`, Go `23.92–38.50 ms`, Zig `19.86–30.77 ms`.*

**Key Takeaways:**

- **C# NativeAOT (`btrfs-win-csharp.exe`)** leads sequential sync writes and `NO_BUFFERING` direct reads on both incompressible (`517.2 / 946.0 MiB/s`) and `zstd`-compressed (`1,174.2 / 918.8 MiB/s`) payloads, achieves the highest 4-thread mixed write throughput (`607.3 MiB/s`), fastest 2,000 small-file creation (`682.4 f/s`) and 1,000 case-insensitive `Stat` (`80.3 ms`), shortest same-engine 2,007-handle live-upgrade pause (`17.07 ms`), and lowest idle/post-upgrade private memory (`7.2 / 10.7 MiB`), while bundling the REST API control plane (`ui`).
- **Zig (`btrfs-win-zig.exe`)** ships the smallest standalone binary (`4.19 MiB` `amd64` / `3.44 MiB` `arm64`), keeps the lowest idle/peak/post-stress working set (`11.5 / 322.0 / 237.2 MiB`), delivers top-tier `zstd` (`1,033.0 MiB/s`) and incompressible (`515.1 MiB/s`) sync writes, leads concurrent metadata P99 (`19.33 ms` / Max `36.49 ms`), offline `check -data` (`389.4–403.8 ms`), and cross-engine live-upgrade takeover (`9.48 ms` on `go -> zig`).
- **Go (`btrfs-win-go.exe`)** provides consistently low concurrent metadata tail latency (`34.97 ms` P99 in the main suite; `23.92–38.50 ms` across 3 consecutive rounds), fast `zstd` compression CPU time (`19.8 ms`), `20.70 ms` 2,007-handle live upgrade, fastest rollback (`123.2 ms`), zero-CGO static builds, and the built-in REST API control plane (`ui`).
- **User-Mode WinFsp vs Native Windows Kernel Filesystems**: On the bare-metal NVMe host, all three `btrfs-win` engines already reach `48–52%` of bare host NTFS sync write (`993.7 MiB/s`) with full BLAKE2b checksums + COW + dynamic VHDX double barriers, and exceed bare NTFS uncomp write when `zstd` compression is active (`1,033–1,174 MiB/s`). In the Hyper-V cross-FS comparison (Section 3), `btrfs-win` excels in Linux 6.x interoperability, default data checksums, transparent compression (`2.4–2.7×` faster writes than NTFS `compact /c` with `65%` less space), snapshots, and Reflink cloning; for heavy local tiny-file build caches, **ReFS DevDrive** remains faster due to WinFsp per-syscall user/kernel IPC transitions.

---

## 2. Three-Language Engine Benchmarks (`v0.3.3` Official Binaries, Bare-Metal NVMe)

### 2.1 Test Environment & Methodology

| Item | Bare-Metal Host Specification |
| --- | --- |
| CPU | Intel Core i9-10900X @ 3.70 GHz (10 cores / 20 logical processors; SSE4.2, PCLMULQDQ, POPCNT, BMI1, BMI2, AVX2, FMA, ERMS, AVX-512F/CD/DQ/BW/VL/VNNI) |
| Memory | 223.7 GiB physical RAM |
| OS | Microsoft Windows Server 2025 Standard (`10.0.26100` / Build 26100) |
| Host Storage | KIOXIA KXG60ZNV1T02 1 TB NVMe SSD (GPT) |
| WinFsp | WinFsp 2.2 (`2.2.26323.ada6de1`) |
| Tested Binaries | Official GitHub Release `v0.3.3` Windows `amd64` executables (Go 1.27.4, C# .NET 11.0.100 NativeAOT, Zig 0.17.1 `ReleaseFast`; default `oss` codec/hash backend) |
| Volume & Mount Config | Fresh 2 GiB dynamic VHDX per engine mounted on `S:`; `-csum blake2`, `-profile ssd`, `-compress zstd`, Option D custom OVERLAPPED dispatcher active, default NTFS ADS streams enabled |

**Workload Definitions (`tests/benchmarks/Run-UnifiedBenchmark.ps1`):**

- **Timing isolation**: All sequential throughput figures use binary `MiB/s` (`2^20 B/s`). Expected SHA-256 digests are precomputed outside the write timer, and `DirectReadSha256` times only the Win32 `ReadFile` (`FILE_FLAG_NO_BUFFERING`) syscalls while still computing a full byte-for-byte SHA-256 verification on every read chunk.
- **W1 (256 MiB Incompressible)**: 64 × 4 MiB high-entropy blocks written via `WriteFile` (buffered rate) + `FlushFileBuffers` (sync rate), followed by `FILE_FLAG_NO_BUFFERING` direct read and SHA-256 verification. Run under `-post-sb-sync on-flush` in the main pass and repeated under `-post-sb-sync always` on a fresh 2 GiB VHDX for A/B durability comparison.
- **W2 (256 MiB Compressible)**: 64 × 4 MiB structured JSON log payload under `-compress zstd`; buffered write + `FlushFileBuffers` sync write + `NO_BUFFERING` direct read + SHA-256 verification.
- **W3 (8-Thread Mixed Contention)**: 4 writer threads writing 4 × 32 MiB (`128 MiB` total) concurrently against 4 metadata threads executing 100 rounds each (`400` rounds total: Create + 4 KiB write + Stat + Rename + Delete) with P50 / P99 / Max latency tracking.
- **W4 (Small Files & Case-Insensitive `Stat`)**: Create and write 2,000 × 2 KiB files in one directory, followed by 1,000 case-insensitive `Stat` lookups exercising `WinFspDirCaseCache`.
- **Live Upgrade & 3×3 Interop**: Open an active handle after W4 (with 2,007 tracked handles), verify `-simulate-fail` automatic rollback, perform a zero-disconnect live upgrade (`-profile hdd -post-sb-sync always`) while keeping the handle open, unmount, and run a 3×3 cross-engine offline `check -data` matrix. Separately, `tests/contract/Run-ContractSuite.ps1 -Scenarios winfsp-cross-engine-upgrade` measures a closed three-engine live-upgrade ring (`csharp -> go -> zig -> csharp`) with two concurrent handles open on the same file.

### 2.2 Binary Size, Cold Lifecycle & Memory Footprint

| Metric | Go 1.27.4 | C# NativeAOT | Zig 0.17.1 (`ReleaseFast`) |
| --- | ---: | ---: | ---: |
| Official `windows-amd64` binary size | 10.17 MiB (`10,659,840 B`) | 9.30 MiB (`9,756,672 B`) | **4.19 MiB** (`4,391,424 B`) |
| Official `windows-arm64` binary size | 9.07 MiB (`9,510,400 B`) | 9.24 MiB (`9,685,504 B`) | **3.44 MiB** (`3,607,552 B`) |
| `mkfs -vhdx -size 2G -csum blake2` (ms) | 109.6 | 111.7 | **104.9** |
| Cold `mount` to ready (ms) | **128.0** | 163.3 | 143.8 |
| `unmount` (ms) | **249.3** | 251.3 | 254.4 |
| Idle Working Set / Private (MiB) | 18.8 / 55.1 | 15.4 / **7.2** | **11.5** / 42.7 |
| Peak Working Set under stress (MiB) | 533.6 | 449.8 | **322.0** |
| Post-stress Working Set / Private (MiB) | 533.3 / 580.5 | 431.1 / 464.3 | **237.2** / **279.0** |
| Post-live-upgrade Working Set / Private (MiB) | 23.1 / 58.3 | 20.7 / **10.7** | **15.0** / 52.0 |

### 2.3 Sequential Write, Transparent Compression & Direct Read (W1 & W2)

Measured under `-csum blake2 -profile ssd -compress zstd` (main pass with `-post-sb-sync on-flush`; see Section 2.5 for `-post-sb-sync always` A/B figures).

#### W1: 256 MiB Incompressible Data

| Metric | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| Buffered write (MiB/s) | 1,864.6 | 2,148.8 | **2,199.8** |
| Sync write (`FlushFileBuffers`, MiB/s) | 473.7 | **517.2** | 515.1 |
| `NO_BUFFERING` direct read (MiB/s) | 814.7 | **946.0** | 844.6 |
| 4 KiB entropy micro-probe skip rate | **100%** (2,048 skips / 0 tries) | **100%** (2,048 skips / 0 tries) | **100%** (2,048 skips / 0 tries) |
| Data extent write calls (`w1_data_write_calls`) | **33** | 261 | 34 |
| Commits / VHDX `sync` calls | 5 / 6 | **4 / 5** | 5 / 9 |
| Full SHA-256 readback verification | ✅ PASS | ✅ PASS | ✅ PASS |

#### W2: 256 MiB Compressible Data (`-compress zstd`)

| Metric | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| Buffered write (MiB/s) | 2,416.2 | **2,785.7** | 2,483.5 |
| Sync write (`FlushFileBuffers`, MiB/s) | 954.3 | **1,174.2** | 1,033.0 |
| `NO_BUFFERING` direct read (MiB/s) | 819.7 | **918.8** | 865.7 |
| Compression ratio (`268,435,456 B` → `8,388,608 B`) | **32.0×** | **32.0×** | **32.0×** |
| Compression CPU time (`w2_compress_us`) | 19.8 ms (`19,776 µs`) | **17.7 ms** (`17,733 µs`) | 28.4 ms (`28,432 µs`) |
| Data extent write calls (`w2_data_write_calls`) | **8** | 40 | **8** |
| Full SHA-256 readback verification | ✅ PASS | ✅ PASS | ✅ PASS |

All three engines skip 100% of incompressible W1 extents at the 4 KiB entropy micro-probe without invoking `zstd`, and compress W2 to the exact same byte-for-byte physical output (`8,388,608 B`, `32.0×`).

### 2.4 Concurrent Mixed Contention & Small Files (W3 & W4)

| Metric | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| **W3**: 4-thread aggregate write throughput (MiB/s) | 523.3 | **607.3** | 521.0 |
| **W3**: Concurrent metadata latency P50 (400 rounds, ms) | 2.71 | **2.46** | 2.66 |
| **W3**: Concurrent metadata latency P99 (400 rounds, ms) | 34.97 | 159.75 | **19.33** |
| **W3**: Concurrent metadata latency Max (400 rounds, ms) | 59.04 | 163.14 | **36.49** |
| **W4**: 2,000 small files wall time / creation rate | 3.18 s (628.1 f/s) | **2.93 s (682.4 f/s)** | 3.04 s (656.9 f/s) |
| **W4**: Coalesced COW commits during 2,000 small files | 3 | **2** | **2** |
| **W4**: 1,000 case-insensitive `Stat` lookups (ms) | 111.2 (✅) | **80.3** (✅) | 93.6 (✅) |
| **W4**: `WinFspDirCaseCache` hits / directory scans | 8,002 / **1** | 8,328 / **1** | 6,001 / **1** |

### 2.5 Durability Controls & Overhead (`-post-sb-sync` & `-vhdx-log`)

`btrfs-win` separates two orthogonal durability layers so users can pick the exact safety/throughput balance for their storage medium:

1. **Btrfs superblock flush policy (`-post-sb-sync always|on-flush`, default `always`)**: Every commit always performs a mandatory `pre_sb_sync` barrier before writing superblocks. `-post-sb-sync always` also forces a post-superblock `FlushFileBuffers` on every intermediate background commit; `-post-sb-sync on-flush` defers that extra barrier until an explicit `FlushFileBuffers`, `Sync()`, unmount, or live-upgrade handoff. Measured on 256 MiB W1 incompressible transfers on the bare-metal NVMe host:

| Engine | `-post-sb-sync` | W1 Buffered (MiB/s) | W1 Sync (MiB/s) | Commits | `pre_sb_sync` (µs) | `post_sb_sync` (µs) | VHDX `sync` Calls | SHA-256 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| Go | `always` (default) | 1,897.2 | 467.4 | 6 | 168,659 | 7,030 | 12 | ✅ |
| Go | `on-flush` | 1,864.6 | 473.7 | 5 | 158,395 | 797 | 6 | ✅ |
| C# NativeAOT | `always` (default) | 2,170.0 | 488.0 | 6 | 161,952 | 4,975 | 12 | ✅ |
| C# NativeAOT | `on-flush` | 2,148.8 | 517.2 | 4 | 146,609 | 0 | 5 | ✅ |
| Zig | `always` (default) | 1,928.5 | 487.3 | 5 | 154,300 | 4,117 | 10 | ✅ |
| Zig | `on-flush` | 2,199.8 | 515.1 | 5 | 145,196 | 841 | 9 | ✅ |

On local NVMe, `always` adds only `4.1–7.0 ms` of cumulative `post_sb_sync` time across a 256 MiB transfer, keeping strict per-commit superblock durability essentially free while `on-flush` cuts VHDX `sync` calls up to `2×` for high-latency HDDs or remote storage.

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
| Handoff payload size (bytes) | 482,192 | 434,110 | 514,388 |
| Drain custom OVERLAPPED dispatcher (`drain_ms`) | **2.30 ms** | 4.59 ms | 6.93 ms |
| Flush & close old FS (`flush_close_ms`) | **0.00 ms** | 0.16 ms | 3.49 ms |
| Export + serialize + pipe send | 4.70 ms | **2.11 ms** | 3.02 ms |
| Standby takeover (`takeover_ms`) | 18.39 ms | 12.22 ms | **8.35 ms** |
| **Total I/O handoff pause (`total_ms`)** | 20.70 ms | **17.07 ms** | 21.46 ms |
| End-to-end CLI wall time incl. process spawn | **183.8 ms** | 212.4 ms | 239.5 ms |
| Simulated-failure automatic rollback (`-simulate-fail`) | ✅ (`123.2 ms`) | ✅ (`208.9 ms`) | ✅ (`174.5 ms`) |

#### Cross-Engine Live-Upgrade Ring (`csharp -> go -> zig -> csharp`, 2 Concurrent Handles on Same File + Auxiliary Handle)

| Hop | Profile / `-post-sb-sync` Override | Drain / Flush-Close | Standby Takeover | Total I/O Pause (`total_ms`) | CLI Wall Time | Data Integrity |
| --- | --- | ---: | ---: | ---: | ---: | :---: |
| `csharp -> go` | `hdd` / `on-flush` | 11.50 ms / 0.34 ms | 7.05 ms | 19.02 ms | 156.99 ms | ✅ PASS |
| `go -> zig` | `ssd` / `always` | 2.49 ms / 1.02 ms | 5.98 ms | **9.48 ms** | 103.88 ms | ✅ PASS |
| `zig -> csharp` | `hdd` / `on-flush` | 14.54 ms / 5.08 ms | 5.93 ms | 25.70 ms | 248.04 ms | ✅ PASS |

After completing the closed three-engine ring and unmounting, all three engines verified the resulting VHDX with `check -data` (0 errors: C# `60.78 ms`, Go `56.70 ms`, Zig `49.93 ms`).

#### 3×3 Cross-Engine Offline `check -data` Matrix (Post-Stress 2 GiB VHDX, 100,352 BLAKE2b Sectors)

| Checker \ Image Producer | C# NativeAOT VHDX | Go VHDX | Zig VHDX |
| --- | ---: | ---: | ---: |
| **Zig `check -data`** | ✅ 0 errors (**389.4 ms**) | ✅ 0 errors (**403.8 ms**) | ✅ 0 errors (**393.5 ms**) |
| **C# NativeAOT `check -data`** | ✅ 0 errors (406.9 ms) | ✅ 0 errors (428.6 ms) | ✅ 0 errors (413.6 ms) |
| **Go `check -data`** | ✅ 0 errors (436.1 ms) | ✅ 0 errors (444.2 ms) | ✅ 0 errors (441.9 ms) |

### 2.7 Bottlenecks & System Ceilings

To distinguish engine CPU cost from host NVMe, VHDX, and WinFsp system ceilings, a dedicated ledger run measured bare host NTFS on the exact same NVMe drive alongside per-phase engine metrics (`metrics.json`) and 3 consecutive W3 contention rounds:

| Reference / Sub-Phase Metric (Same NVMe Host) | Bare Host NTFS | Go (`v0.3.3`) | C# NativeAOT (`v0.3.3`) | Zig (`v0.3.3`) |
| --- | ---: | ---: | ---: | ---: |
| 256 MiB Uncompressed Buffered / Sync Write (MiB/s) | 2,150.9 / **993.7** | 1,864.6 / 482.4 | 2,148.8 / 480.3 | 2,199.8 / 487.9 |
| 256 MiB Uncompressed `NO_BUFFERING` Direct Read (MiB/s) | **1,905.3** | 814.7 | 946.0 | 844.6 |
| W1 Engine Breakdown: `csum` / `data_write` / `pre_sb_sync` (ms) | — | 30.1 / 147.9 / 168.3 | 32.8 / 153.2 / 166.8 | 29.4 / 155.9 / 155.7 |
| W1 WinFsp `cb_write` / `wb_lock_wait` / `flushing_wait` (ms) | — | 234.4 / 0.0 / 225.5 | 230.9 / 0.6 / 258.0 | 187.3 / 0.0 / 101.2 |
| W2 Engine Breakdown: `cb_write` / `compress` / `data_write` / `pre_sb_sync` (ms) | — | 65.2 / 15.7 / 5.4 / 25.7 | 44.5 / 17.6 / 6.2 / 29.9 | 63.8 / 28.9 / 4.1 / 25.1 |
| W3 3-Round Stability: Metadata P99 (ms) | — | `23.92` / `38.50` / `30.54` | `14.44` / `44.00` / `44.28` | `19.86` / `24.41` / `30.77` |
| W3 3-Round Stability: Metadata Max (ms) | — | `42.42` / `45.41` / `50.53` | `14.74` / `44.62` / `44.75` | `34.11` / `38.48` / `37.66` |

**Where the remaining wall time goes:**

- **W1 incompressible sync write (`~480–517 MiB/s`, `~500–530 ms` wall)**: Multi-core SIMD BLAKE2b across 65,536 sectors now takes only **`29.4–32.8 ms`** (~6% of wall time). Over **60%** of total wall time (`311.6–320.0 ms`) sits inside OS/NVMe I/O: extending and writing 256 MiB into dynamic VHDX blocks (`data_write = 147.9–155.9 ms`) plus the two mandatory flush barriers for newly allocated VHDX payload + BAT publication (`pre_sb_sync = 155.7–168.3 ms`). Relative to bare host NTFS (`993.7 MiB/s`, single flush barrier, no COW, no VHDX BAT allocation, no WinFsp IPC), all three engines are operating near the dynamic-VHDX + COW hardware floor.
- **W2 compressible `zstd` sync write (`954–1,174 MiB/s`)**: Compressing 256 MiB down to 8 MiB drops disk I/O to `4.1–6.2 ms` (`data_write`) and `25.1–29.9 ms` (`pre_sb_sync`), with parallel `zstd` taking only `15.7–28.9 ms` and WinFsp `cb_write` taking `44.5–65.2 ms` — enabling C# and Zig to surpass bare uncompressed NTFS (`993.7 MiB/s`) while maintaining full BLAKE2b checksums.
- **W1/W2 `NO_BUFFERING` direct read (`815–946 MiB/s`)**: Roughly `43–50%` of bare host NTFS `NO_BUFFERING` (`1,905.3 MiB/s`), bounded primarily by WinFsp user/kernel IPC copies and per-sector checksum verification across the user-mode boundary.
- **W3 concurrent metadata latency (`14.4–44.3 ms` P99 across 3 rounds)**: With small-write anti-starvation headroom isolating 4 KiB metadata writes from 4 MiB bulk writer backpressure, `wb_lock_wait` stays sub-millisecond on C# (`0.0–0.2 ms`) and bounded across all three engines, leaving residual P99 bounded by Windows/WinFsp scheduling and short commit windows rather than bulk-writer stalls.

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
# 1. Unified 3-language host benchmark (256 MiB W1/W2, W3 8T mixed, W4 2k small files, -post-sb-sync A/B, Option D live upgrade, 3x3 check -data)
.\tests\benchmarks\Run-UnifiedBenchmark.ps1 `
  -Engines @(
    "csharp=C:\opt\btrfs-win\releases\v0.3.3\btrfs-win-csharp-windows-amd64.exe",
    "go=C:\opt\btrfs-win\releases\v0.3.3\btrfs-win-go-windows-amd64.exe",
    "zig=C:\opt\btrfs-win\releases\v0.3.3\btrfs-win-zig-windows-amd64.exe"
  ) `
  -JsonOut .\bench_v033.json

# 2. Full 7-scenario contract suite (including same-engine & 3-engine cross-engine live-upgrade rings)
.\tests\contract\Run-ContractSuite.ps1 `
  -RequireWinFsp `
  -Engines @(
    "csharp=C:\opt\btrfs-win\releases\v0.3.3\btrfs-win-csharp-windows-amd64.exe",
    "go=C:\opt\btrfs-win\releases\v0.3.3\btrfs-win-go-windows-amd64.exe",
    "zig=C:\opt\btrfs-win\releases\v0.3.3\btrfs-win-zig-windows-amd64.exe"
  ) `
  -JsonOut .\contract_v033.json

# 3. 10-target Hyper-V cross-filesystem benchmark (btrfs-win vs NTFS / ReFS / ReFS Integrity / ReFS DevDrive)
.\tests\bench_fs_compare.ps1
```
