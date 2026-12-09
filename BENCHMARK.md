English | [简体中文](BENCHMARK.zh.md) | [README](README.md)

# btrfs-win Benchmarks

This document presents verified performance, memory, durability, live-upgrade, and cross-engine consistency benchmarks for `btrfs-win` across all three user-mode engines (**Go 1.27.4**, **C# .NET 11.0.100**, and **Zig 0.17.1**). Every number below comes directly from automated benchmark JSON artifacts with no estimation or cross-environment mixing.

## Benchmark Batches & Scope Boundaries

Two independent benchmark batches exist in this repository and must never be conflated:

1. **v0.3.0 Unified 3-Language Host Black-Box Suite (`2026-12-09`, this document)**: Run directly on a bare-metal Windows Server 2025 host (10C/20T Intel Core i9-10900X, 223.7 GiB RAM, NVMe SSD, WinFsp `2.2.26323.ada6de1`). Evaluates Go, C#, and Zig side-by-side on identical 2 GiB dynamic VHDX volumes (`-csum blake2 -profile ssd -compress zstd`) covering sequential sync writes, `NO_BUFFERING` direct reads, 8-thread mixed write + metadata latency, 2,000 small files + 1,000 case-insensitive `Stat` lookups, `-post-sb-sync always` vs `on-flush` A/B durability overhead, Option D live-upgrade pause & automatic rollback, 3×3 cross-engine `check -data`, and memory footprints.
2. **Historical Cross-Filesystem VM Comparison (`2026-12-05`, [`docs/benchmark-report.md`](docs/benchmark-report.md))**: Run inside a 2 vCPU / 4 GiB Hyper-V Windows Server 2025 VM comparing `btrfs-win` against native Windows kernel filesystems (NTFS, NTFS `compact /c`, ReFS, ReFS Integrity Streams, ReFS DevDrive), the native kernel-mode read-only prototype (`kernel/btrfskm.sys`), and WinFsp `memfs`. See [Historical Cross-Filesystem Reference](#historical-cross-filesystem-reference-2026-12-05-hyper-v-vm) below for a summary index.

> **Transparent note on the C# local host binary**: Because the local benchmark host does not have MSVC BuildTools installed, the C# executable measured in the `2026-12-09` host batch (`16.13 MiB`) is a `.NET 11.0.100` framework-dependent single-file JIT build (`hostfxr` + CoreCLR). This directly affects cold-start latency (`mount`, `mkfs`, and live-upgrade standby startup) and process working set compared to CI-linked NativeAOT binaries (`win-x64` / `win-arm64`) shipped in GitHub Releases.

---

## 1. v0.3.0 Host Environment & Methodology

| Item | Measured Host Specification (`2026-12-09T20:16–20:17 UTC`) |
| --- | --- |
| CPU | Intel Core i9-10900X @ 3.70 GHz (10 cores / 20 logical processors; SSE4.2, PCLMULQDQ, POPCNT, BMI1, BMI2, AVX2, FMA, ERMS, AVX-512F/CD/DQ/BW/VL/VNNI) |
| Memory | 223.7 GiB physical RAM |
| OS | Microsoft Windows Server 2025 Standard (`10.0.26100` / Build 26100) |
| Host Storage (`C:\Temp`) | KIOXIA KXG60ZNV1T02 1 TB NVMe SSD (GPT) |
| WinFsp | WinFsp 2.2 (`2.2.26323.ada6de1`) |
| Volume & Mount Config | Fresh 2 GiB dynamic VHDX per engine mounted to `S:`; `-csum blake2`, `-profile ssd`, `-compress zstd`, default `oss` codec/hash backend, Option D custom OVERLAPPED dispatcher active, NTFS ADS streams enabled (default) |

**Workloads executed per engine (exact black-box flow through `S:`):**

- **W1 (Incompressible 256 MiB)**: Buffered write + `FlushFileBuffers` sync write + `FILE_FLAG_NO_BUFFERING` direct read + full SHA-256 verification. Executed in both `-post-sb-sync on-flush` (primary suite run) and `-post-sb-sync always` (dedicated A/B run).
- **W2 (Compressible 256 MiB)**: Highly compressible 256 MiB payload with `-compress zstd`; buffered write + `FlushFileBuffers` sync write + `FILE_FLAG_NO_BUFFERING` direct read + full SHA-256 verification.
- **W3 (8-Thread Mixed Contention)**: 4 writer threads running concurrently against metadata worker threads executing 400 metadata latency rounds (P50 / P99 / Max).
- **W4 (Small Files & Case-Insensitive Lookup)**: Create and write 2,000 small files in one directory, followed by 1,000 case-insensitive `Stat` lookups exercising `WinFspDirCaseCache`.
- **E1–E5 (Edge Cases, Live Upgrade & Observability)**: NTFS ADS read/write (`E1`), case cache coherence across renames/deletes (`E2`), truncate + hole punch (`E3`), simulated-failure automatic rollback + live Option D upgrade transferring all active handles across PID switch while overriding `-profile hdd -post-sb-sync always` (`E4`), and `metrics.json` + `events.jsonl` verification (`E5`).
- **E6 (3×3 Cross-Engine Integrity)**: After unmount, every engine runs offline `check -data` against the stressed VHDX produced by all three engines (9 combinations total).

---

## 2. Binary Size, Cold Lifecycle & Memory Footprint

| Metric | Go 1.27.4 | C# (.NET 11 Single-File JIT)* | Zig 0.17.1 (`ReleaseFast`) |
| --- | ---: | ---: | ---: |
| Benchmarked binary size (MiB) | 10.12 | 16.13* | **4.06** |
| `mkfs -vhdx -size 2G -csum blake2` (ms) | 87.5 | 377.3 | **77.3** |
| Cold `mount` to ready (ms) | **62.9** | 395.9 | 63.2 |
| `unmount` (ms) | **203.6** | 266.2 | 253.5 |
| Idle Working Set / Private (MiB) | 18.7 / 54.0 | 40.4 / **21.3** | **11.4** / 42.6 |
| Peak Working Set during stress (MiB) | 398.8 | 469.6 | **296.8** |
| Post-stress Working Set / Private (MiB) | 398.8 / 434.2 | 463.6 / 531.8 | **103.7 / 136.7** |
| Post-live-upgrade Working Set / Private (MiB) | 23.3 / 59.3 | 48.0 / **26.1** | **15.4** / 45.4 |

Compared against the pre-optimization v0.3.0 baseline on the same host and harness, C# peak Working Set dropped from `607.4 MiB` to `469.6 MiB` (`-22.7%`) and post-stress Private memory dropped from `685.0 MiB` to `531.8 MiB` (`-22.4%`); Zig idle Private memory dropped from `309.6 MiB` to `42.6 MiB` (`-86.2%`) and post-stress Private dropped from `403.7 MiB` to `136.7 MiB` (`-66.1%`).

---

## 3. Sequential Write, Transparent Compression & Direct Read (W1 & W2)

Measured under `-csum blake2 -profile ssd -compress zstd` (primary suite run with `-post-sb-sync on-flush`; see Section 4 for the `-post-sb-sync always` A/B numbers).

### W1: 256 MiB Incompressible Data

| Metric | Go | C# | Zig |
| --- | ---: | ---: | ---: |
| Buffered write (MiB/s) | **1,869.7** | 1,309.8 | 1,824.1 |
| Sync write (`FlushFileBuffers`, MiB/s) | **467.3** | 313.9 | 363.2 |
| `NO_BUFFERING` direct read (MiB/s) | 222.9 | **224.1** | 206.1 |
| 4 KiB entropy micro-probe skip rate | **100%** (2,048 skips / 0 zstd tries) | **100%** (2,048 skips / 0 zstd tries) | **100%** (2,048 skips / 0 zstd tries) |
| Data extent write calls (`w1_data_write_calls`) | **33** | 258 | 34 |
| Commits / VHDX `sync` calls | 5 / 6 | 4 / 5 | 5 / 6 |
| Full SHA-256 readback check | ✅ PASS | ✅ PASS | ✅ PASS |

### W2: 256 MiB Compressible Data (`-compress zstd`)

| Metric | Go | C# | Zig |
| --- | ---: | ---: | ---: |
| Buffered write (MiB/s) | 2,377.8 | **2,462.5** | 2,395.9 |
| Sync write (`FlushFileBuffers`, MiB/s) | **931.5** | 891.2 | 626.4 |
| `NO_BUFFERING` direct read (MiB/s) | **278.8** | 261.3 | 276.4 |
| Compression ratio (268,435,456 B → 8,388,608 B) | **32.0×** | **32.0×** | **32.0×** |
| Compression CPU time (`w2_compress_us`) | **29.3 ms** (`29,346 µs`) | 77.2 ms (`77,182 µs`) | 60.1 ms (`60,056 µs`) |
| Data extent write calls (`w2_data_write_calls`) | **8** | 39 | **8** |
| Full SHA-256 readback check | ✅ PASS | ✅ PASS | ✅ PASS |

**Verified gains over the pre-optimization baseline (same host & harness):** Go W1 sync write rose from `338.8` to `467.3 MiB/s` (`+37.9%`) and W2 sync write rose from `589.5` to `931.5 MiB/s` (`+58.0%`); C# W2 sync write rose from `750.3` to `891.2 MiB/s` (`+18.8%`); Zig W2 sync write rose from `583.8` to `626.4 MiB/s` (`+7.3%`). All three engines achieved a 100% entropy micro-probe skip rate on incompressible W1 data with zero wasted zstd attempts.

---

## 4. Durability Policy A/B Comparison (`-post-sb-sync always` vs `on-flush`)

Every Btrfs commit always executes a pre-superblock barrier (`pre_sb_sync`) before writing superblocks so on-disk trees and data extents are durable before the superblock points to them. `-post-sb-sync` controls whether intermediate background commits also force an extra post-superblock `FlushFileBuffers` (`always`, the default) or defer it until an explicit `FlushFileBuffers` / `Sync()` / `unmount` / live-upgrade handoff (`on-flush`).

| Engine | `-post-sb-sync` | W1 Buffered (MiB/s) | W1 Sync (MiB/s) | Commits | `pre_sb_sync` (µs) | `post_sb_sync` (µs) | VHDX `sync` Calls | SHA-256 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| Go | `always` (default) | 1,926.7 | 475.9 | 5 | 148,222 | 3,822 | 10 | ✅ |
| Go | `on-flush` | 1,869.7 | 467.3 | 5 | 157,931 | 1,073 | 6 | ✅ |
| C# | `always` (default) | 1,291.9 | 329.2 | 4 | 161,552 | 3,174 | 8 | ✅ |
| C# | `on-flush` | 1,309.8 | 313.9 | 4 | 174,210 | 0 | 5 | ✅ |
| Zig | `always` (default) | 1,843.4 | 362.7 | 5 | 155,692 | 5,252 | 10 | ✅ |
| Zig | `on-flush` | 1,824.1 | 363.2 | 5 | 155,819 | 747 | 6 | ✅ |

**Takeaway:** `on-flush` cuts VHDX `sync` calls nearly in half (`10 → 6` in Go/Zig, `8 → 5` in C#) and reduces cumulative `post_sb_sync` time to `0–1.07 ms` (down from `3.17–5.25 ms`). On a local NVMe SSD, `always` adds only `3–5 ms` across a full 256 MiB transfer so throughput is essentially identical; keeping `-post-sb-sync always` as the default provides strict per-commit superblock durability at negligible cost on NVMe, while `-post-sb-sync on-flush` is available to eliminate extra flush barriers on high-latency HDDs or remote storage.

---

## 5. Concurrent Mixed Contention & Small Files (W3 & W4)

| Metric | Go | C# | Zig |
| --- | ---: | ---: | ---: |
| **W3**: 4-thread aggregate write throughput (MiB/s) | **530.5** | 460.3 | 367.7 |
| **W3**: Concurrent metadata latency P50 (400 rounds, ms) | 2.77 | 3.24 | **2.64** |
| **W3**: Concurrent metadata latency P99 (400 rounds, ms) | **38.52** | 62.83 | 98.62 |
| **W3**: Concurrent metadata latency Max (400 rounds, ms) | **52.41** | 64.06 | 120.99 |
| **W4**: 2,000 small files total wall time / rate | **2.99 s (668.4 files/s)** | 3.00 s (665.9 files/s) | 3.13 s (638.1 files/s) |
| **W4**: Engine-side create / write time (ms) | 188.1 / 91.3 | **132.0 / 54.0** | 185.6 / 194.5 |
| **W4**: Coalesced commits during 2,000 small files | **3** | **3** | 4 |
| **W4**: 1,000 case-insensitive `Stat` lookups (ms) | 96.0 (✅) | **83.1** (✅) | 86.1 (✅) |
| **W4**: `WinFspDirCaseCache` hits / directory scans | 8,001 / **1** | 8,001 / **1** | 6,000 / **1** |

Split commit/metadata locks and concurrent read-lease optimizations delivered dramatic tail-latency drops over the baseline on the same host: Go W3 4T write jumped from `405.2` to `530.5 MiB/s` (`+30.9%`), while metadata P99 fell from `277.41 ms` to `38.52 ms` (`-86.1%`, 7.2× faster) and Max fell from `278.48 ms` to `52.41 ms` (`-81.2%`); Zig W3 metadata P99 fell from `270.14 ms` to `98.62 ms` (`-63.5%`) and W4 engine-side write time dropped from `562.6 ms` to `194.5 ms` (`-65.4%`). In W4, all three engines coalesced 2,000 small-file creations into only 3–4 COW transactions and satisfied all 1,000 case-insensitive `Stat` queries from a single directory scan.

---

## 6. Option D Live Upgrade, Rollback & Functional Edge Cases (E1–E5)

Option D live upgrade duplicates kernel `VolumeHandle` and `MountHandle` into a standby process over a local named pipe, transfers all active WinFsp open handles and runtime overrides (`-profile hdd -post-sb-sync always`), and detaches the old process without unmounting `S:` or invalidating open user handles.

| Metric | Go | C# (Single-File JIT)* | Zig |
| --- | ---: | ---: | ---: |
| Open handles transferred (`handles_transferred`) | 2,013 | 2,013 | 2,015 |
| Handoff payload size (bytes) | 483,801 | 435,572 | 630,188 |
| Drain custom OVERLAPPED dispatcher (`drain_ms`) | **2.52 ms** | 9.86 ms | 5.01 ms |
| Flush & close old FS (`flush_close_ms`) | **6.93 ms** | 9.65 ms | 10.69 ms |
| Export handles + serialize + pipe send | 3.62 ms | 4.10 ms | **3.30 ms** |
| Standby takeover (`takeover_ms`: recv + decode + vhdx + fs + import + threads) | 13.62 ms | 152.12 ms* | **7.55 ms** |
| Detach old process (`detach_ms`) | **0.00 ms** | 0.19 ms | 0.02 ms |
| **Total I/O handoff pause (`total_ms`)** | **23.06 ms** | 178.88 ms* | **26.14 ms** |
| End-to-end CLI wall time incl. process spawn | **146.0 ms** | 936.2 ms* | 206.1 ms |
| Simulated-failure automatic rollback (`-simulate-fail`) | ✅ (`105.9 ms`) | ✅ (`909.4 ms`) | ✅ (`141.0 ms`) |
| Open file handle continuous R/W across PID switch | ✅ PASS | ✅ PASS | ✅ PASS |
| E1 ADS / E2 Case Coherence / E3 Truncate+Hole | ✅ / ✅ / ✅ | ✅ / ✅ / ✅ | ✅ / ✅ / ✅ |
| E5 `metrics.json` & `events.jsonl` (7 events, FST `1` node) | ✅ PASS | ✅ PASS | ✅ PASS |

*\* C#'s `152.12 ms` standby takeover (`standby_decode_ms=28.41`, `standby_vhdx_open_ms=58.75`, `standby_fs_open_ms=37.33`) reflects CoreCLR JIT cold start on the local non-AOT single-file build rather than CI NativeAOT.*

---

## 7. 3×3 Cross-Engine Offline `check -data` Matrix (E6)

After completing W1–W4 and E1–E5 and unmounting `S:`, every engine ran offline 7-dimension `check -data` across all three engines' resulting VHDX images (each containing 2 superblocks, 9 chunks, 9 Free Space Tree block groups, 2,014 inodes, and 100,354 BLAKE2b-checksummed data sectors):

| Checker \ Image Producer | C# VHDX | Go VHDX | Zig VHDX |
| --- | ---: | ---: | ---: |
| **Go `check -data`** | ✅ 0 errors (**387.8 ms**) | ✅ 0 errors (**388.6 ms**) | ✅ 0 errors (**389.1 ms**) |
| **Zig `check -data`** | ✅ 0 errors (950.4 ms) | ✅ 0 errors (966.1 ms) | ✅ 0 errors (942.1 ms) |
| **C# `check -data`** | ✅ 0 errors (967.5 ms) | ✅ 0 errors (992.7 ms) | ✅ 0 errors (981.1 ms) |

Go's `check -data` improved from `1,251–1,275 ms` in the baseline to `387.8–389.1 ms` in v0.3.0 (**3.2× faster**). All 9 cross-engine combinations reported `errors=0 repaired=0 remaining=0`.

---

## Historical Cross-Filesystem Reference (`2026-12-05` Hyper-V VM)

For cross-filesystem comparisons between `btrfs-win` (Go / C# NativeAOT / Zig, default & `-compress zstd`) and native Windows kernel filesystems (**NTFS**, **NTFS `compact /c`**, **ReFS**, **ReFS Integrity Streams**, **ReFS DevDrive**), plus the native kernel-mode read-only prototype (`kernel/btrfskm.sys`) and WinFsp `memfs`, refer to the dedicated historical report:

- **[`docs/benchmark-report.md`](docs/benchmark-report.md)** — captured on a 2 vCPU / 4 GiB Hyper-V Windows Server 2025 VM (Build 26100, Defender real-time protection ON, WinFsp `2.2.26323.ada6de1`, `2026-12-05 20:02–20:04 UTC`) with full methodology boundaries (`NO_BUFFERING` path differences, page-cache eviction behavior, online vs offline space deltas).
- **High-level findings from that VM batch**: `btrfs-win` with `-compress zstd` wrote compressible workloads 2.4–2.7× faster than NTFS `compact /c` while achieving a `15.28×` physical ratio vs `5.33×` (65% less disk space), outperformed NTFS and ReFS on 4K random writes and cold reads, and matched 0-byte online block-clone delta via Reflink; meanwhile **ReFS DevDrive** remained fastest for heavy local tiny-file build caches due to WinFsp user-mode transition overhead, and the native read-only `kernel/btrfskm.sys` prototype demonstrated kernel-mode ceiling parity with NTFS (104% hot sequential read, 105% 4-thread read, and native `Trusted DevDrive` recognition by `FltMgr` / `fsutil devdrv`).
