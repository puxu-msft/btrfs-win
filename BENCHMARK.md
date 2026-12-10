**English** · [简体中文](BENCHMARK.zh.md) | [Overview](README.md) · [User Guide](docs/user-guide.md) · [Architecture](docs/architecture.md) · [vs WinBtrfs](docs/vs-winbtrfs.md) · **Benchmarks**

# btrfs-win Benchmarks

This document provides the consolidated performance, memory, durability, live-upgrade, and cross-filesystem benchmark reference for `btrfs-win` across its three user-mode WinFsp 2.2 engines (**Go 1.27.4**, **C# .NET 11.0.100 NativeAOT**, and **Zig 0.17.1 `ReleaseFast`**). Every figure below comes directly from automated benchmark JSON artifacts; different test environments and measurement boundaries are explicitly separated.

---

## 1. Summary & Engine Selection

### Official `v0.3.5` Three-Language Snapshot (Bare-Metal Windows Server 2025, NVMe SSD, 2 GiB Dynamic VHDX, `-csum blake2 -profile ssd -compress zstd`, Default Windows Defender Real-Time Protection ON)

| Dimension | Go (`10.17 MiB`) | C# NativeAOT (`9.33 MiB`) | Zig (`4.20 MiB`) |
| --- | ---: | ---: | ---: |
| W1 256 MiB Incompressible Sync Write / Direct Read (MiB/s) | 500.5 / **895.8** | 432.2 / 889.6 | **503.0** / 787.2 |
| W2 256 MiB Compressible `zstd` Sync Write / Direct Read (MiB/s) | 1,015.7 / **914.8** | **1,081.3** / 899.0 | 984.4 / 769.8 |
| W3 4T Concurrent Write / Concurrent Metadata P99 (MiB/s / ms) | **520.2** / 28.81 | 510.4 / 187.91* | 509.0 / **19.57** |
| W4 2,000 Small Files / 1,000 Case-Insensitive `Stat` | 543.4 f/s / 106.7 ms | **595.5 f/s** / **93.2 ms** | 543.3 f/s / 194.9 ms |
| Handle-Preserving Live Upgrade Pause (2,007 Tracked Handles, `total_ms`) | 19.63 ms | **13.12 ms** | 15.42 ms |
| Offline Full `check -data` (ms, 100,352 BLAKE2b Sectors / 392 MiB) | 422.4–641.2 | **393.4–489.8** | 403.6–474.0 |
| Idle Working Set / Private Memory (MiB) | 18.2 / 54.2 | 15.4 / **7.2** | **11.4** / 42.4 |
| Peak / Post-Stress Working Set (MiB) | 440.1 / 440.1 | 441.7 / 406.6 | **303.1** / **235.7** |

*\* Table 1 summarizes the `v0.3.5` unified benchmark run (`runId=20261210-235757-9fba2f`, `metrics_stale=false`, Windows Defender real-time protection ON, `defender_bench_excluded=false`). In W3, C#'s 4 slow samples (`>= 40 ms`) each occurred at thread-local `round=10` (`187.9–196.7 ms`), while the per-step P99 across all 400 rounds remained `Create+Write=8.14 ms`, `Stat=0.03 ms`, `Move=6.16 ms`, `Delete=3.78 ms` (Section 2.7).*

**Key Takeaways:**

- **Go (`btrfs-win-go.exe`)** delivers the highest W1/W2 `NO_BUFFERING` direct-read throughput (`895.8 / 914.8 MiB/s`), fastest `zstd` compression CPU time (`16.3 ms`), highest 4-thread mixed write (`520.2 MiB/s`) with low concurrent metadata tail latency (`28.81 ms` P99, only 1 round `>= 40 ms`), fastest rollback (`124.9 ms`), zero-CGO static builds, and the built-in REST API control plane (`ui`).
- **C# NativeAOT (`btrfs-win-csharp.exe`)** leads `zstd` compressed sync writes (`1,081.3 MiB/s`), 2,000 small-file creation (`595.5 f/s`), 1,000 case-insensitive `Stat` (`93.2 ms`), shortest same-engine live-upgrade pause (`13.12 ms` across 2,007 tracked handles), lowest idle/post-upgrade private memory (`7.2 / 10.9 MiB`), and fast offline `check -data` (`393.4–489.8 ms`), while bundling the REST API control plane (`ui`).
- **Zig (`btrfs-win-zig.exe`)** ships the smallest standalone binary (`4.20 MiB` `amd64` / `3.45 MiB` `arm64`), keeps the lowest idle/peak/post-stress working set (`11.4 / 303.1 / 235.7 MiB`), leads incompressible sync writes (`503.0 MiB/s`), achieves zero W3 slow rounds (`19.57 ms` P99 / `31.71 ms` Max), achieves a `15.42 ms` same-engine live-upgrade pause, and achieves the fastest cross-engine handoff (`10.23 ms` on `go -> zig`).
- **System Boundaries**: On the same NVMe drive (bare host NTFS probe: `987.3 MiB/s` sync write, `1,827.6 MiB/s` direct read), all three engines reach `44–51%` of bare NTFS on incompressible data (`432.2–503.0 MiB/s`) with full BLAKE2b checksums + COW + dynamic VHDX barriers, and match or exceed bare NTFS under `zstd` (`984.4–1,081.3 MiB/s`). In W4 small files, the arithmetic residual between the two application wall timers (`2,000 files + 1,000 Stat`) and the sum of 13 selected timed WinFsp callbacks is `76.4–88.0%` (Section 2.7); for heavy local tiny-file build caches, **ReFS DevDrive** remains faster (Section 3).

---

## 2. Three-Language Engine Benchmarks (`v0.3.5` Official Binaries, Bare-Metal NVMe)

### 2.1 Test Environment, Provenance & Methodology

| Item | Bare-Metal Host Specification |
| --- | --- |
| CPU | Intel Core i9-10900X @ 3.70 GHz (10 cores / 20 logical processors; SSE4.2, PCLMULQDQ, POPCNT, BMI1, BMI2, AVX2, FMA, ERMS, AVX-512F/CD/DQ/BW/VL/VNNI) |
| Memory | 223.7 GiB physical RAM |
| OS | Microsoft Windows Server 2025 Standard (`10.0.26100` / Build 26100) |
| Host Storage (`C:`) | KIOXIA KXG60ZNV1T02 1 TB NVMe SSD (GPT) |
| WinFsp | WinFsp 2.2 (`2.2.26323.ada6de1`) |
| Tested Binaries (`v0.3.5` `windows-amd64`) | Go 1.27.4 (`f4e3516060bcb81b77ed1883cc427ce51e8c22d9fa47fb52f0f829cc68c20240`), C# .NET 11.0.100 NativeAOT (`7b092f0e40e0b3a572dcba03aac6a8eb3558a55cab92cd34811d9a39503fe732`), Zig 0.17.1 `ReleaseFast` (`2cb78052b02e20aa64134817882811bb6bedd6b618adfbc472a3e35b66c82b34`); default `oss` codec/hash backend |
| Volume & Mount Config | Fresh 2 GiB dynamic VHDX per engine mounted on `S:`; `-csum blake2`, `-profile ssd`, `-compress zstd`, custom OVERLAPPED live-upgrade dispatcher active, default NTFS ADS streams enabled |
| Defender State | Windows Defender real-time protection ON (`defender_realtime_protection=true`); `defender_bench_excluded=false` indicates this run added no temporary benchmark exclusions (without assuming the host had no pre-existing exclusions). `Run-UnifiedBenchmark.ps1` also provides an opt-in `-ExcludeBenchmarkDriveFromDefender` switch for elevated runs, re-reading `(Get-MpPreference).ExclusionPath` after removal and recording `defender_exclusions_restored_verified`. |

**Data Sources in Section 2 (4 Distinct Artifacts, Never Mixed Across Tables):**

1. **`v0.3.5` Unified Benchmark JSON (`runId=20261210-235757-9fba2f`)**: All primary tables in §1, §2.2, §2.3, §2.4, §2.5 (`-post-sb-sync` A/B), §2.6 (same-engine live upgrade & 3×3 `check -data`), and §2.7 (W1/W2/W3/W4 same-run sub-stage accounting).
2. **`v0.3.5` Cross-Engine Contract JSON (`Run-ContractSuite.ps1 -Scenarios winfsp-cross-engine-upgrade`)**: §2.6 three-engine closed live-upgrade ring (`csharp -> go -> zig -> csharp`) and post-ring `check -data`.
3. **Same-Host Bare NTFS Probe (`C:` NVMe, `2026-12-10T15:59:10Z`)**: §2.7 bare NTFS 256 MiB buffered write, sync write, and `NO_BUFFERING` direct read baseline.
4. **Standalone Allocation Microbenchmarks**: §2.5 `-vhdx-log` new-block BAT allocation latency multiplier table (measured independently per engine package).

**Workload Definitions (`tests/benchmarks/Run-UnifiedBenchmark.ps1`):**

- **Timing isolation & freshness detection**: All sequential throughput figures use binary `MiB/s` (`2^20 B/s`). Expected SHA-256 digests are precomputed outside the write timer, and `DirectReadSha256` times only the Win32 `ReadFile` (`FILE_FLAG_NO_BUFFERING`) syscalls while still verifying SHA-256 on every chunk. Freshness (`LastWriteTimeUtc > phase_end` and drained writeback queues) is checked at designated post-drain / post-operation sample points (the initial W1 main and A/B baselines wait only for a readable snapshot); if a check times out with a previously readable snapshot it flags `metrics_stale=true` (this report accepts only `metrics_stale=false` samples), whereas failure to obtain any readable snapshot raises an error.
- **W1 (256 MiB Incompressible)**: 64 × 4 MiB high-entropy blocks written via `WriteFile` (buffered rate) + `FlushFileBuffers` (sync rate), followed by `FILE_FLAG_NO_BUFFERING` direct read and SHA-256 verification. Run under `-post-sb-sync on-flush` in the main pass and repeated under `-post-sb-sync always` on a fresh 2 GiB VHDX for A/B durability comparison.
- **W2 (256 MiB Compressible)**: 64 × 4 MiB structured JSON log payload under `-compress zstd`; buffered write + `FlushFileBuffers` sync write + `NO_BUFFERING` direct read + SHA-256 verification.
- **W3 (8-Thread Mixed Contention)**: 4 writer threads writing 4 × 32 MiB (`128 MiB` total) concurrently against 4 metadata threads executing 100 rounds each (`400` rounds total), with per-step timing (`Create+Write`, `Stat`, `Move`, `Delete`) and slow-round (`>= 40 ms`) profiling.
- **W4 (Small Files & Case-Insensitive `Stat`)**: Create and write 2,000 × 2 KiB files in one directory, followed by 1,000 case-insensitive `Stat` lookups exercising `WinFspDirCaseCache`, summing 13 selected timed WinFsp callbacks (out of 15 exported by the engines; `rename` and `can_delete_or_set_delete` are also exported) and recording the raw unclamped arithmetic residual (`wall - sum(13 selected callbacks)`).
- **Live Upgrade & 3×3 Interop**: After W4, the harness opens **1** active application file handle (while the engine tracks **2,007** open-handle entries handed off to the standby process), verifies `-simulate-fail` automatic rollback, performs a zero-disconnect live upgrade (`-profile hdd -post-sb-sync always`) while writing through the same handle before and after PID switch, unmounts, and runs a 3×3 cross-engine offline `check -data` matrix. Separately, `Run-ContractSuite.ps1 -Scenarios winfsp-cross-engine-upgrade` runs a closed three-engine ring (`csharp -> go -> zig -> csharp`) holding **3** active application handles (2 concurrent handles on the same file + 1 auxiliary handle).

### 2.2 Binary Size, Cold Lifecycle & Memory Footprint

| Metric | Go 1.27.4 | C# NativeAOT | Zig 0.17.1 (`ReleaseFast`) |
| --- | ---: | ---: | ---: |
| Official `windows-amd64` binary size | 10.17 MiB (`10,665,472 B`) | 9.33 MiB (`9,788,416 B`) | **4.20 MiB** (`4,403,200 B`) |
| Official `windows-arm64` binary size | 9.07 MiB (`9,515,520 B`) | 9.27 MiB (`9,718,784 B`) | **3.45 MiB** (`3,615,744 B`) |
| `mkfs -vhdx -size 2G -csum blake2` (ms) | **115.5** | 123.5 | 152.7 |
| Cold `mount` to ready (ms) | 139.0 | 145.8 | **129.8** |
| `unmount` (ms) | 311.8 | 258.9 | **252.8** |
| Idle Working Set / Private (MiB) | 18.2 / 54.2 | 15.4 / **7.2** | **11.4** / 42.4 |
| Peak Working Set under stress (MiB) | 440.1 | 441.7 | **303.1** |
| Post-stress Working Set / Private (MiB) | 440.1 / 476.6 | 406.6 / 440.1 | **235.7** / **278.1** |
| Post-live-upgrade Working Set / Private (MiB) | 22.6 / 58.5 | 20.8 / **10.9** | **15.1** / 52.7 |

### 2.3 Sequential Write, Transparent Compression & Direct Read (W1 & W2)

Primary W1–W4 and sub-stage figures below come from unified benchmark run `20261210-235757-9fba2f` (`-csum blake2 -profile ssd -compress zstd`, `-post-sb-sync on-flush` in the main pass; see Section 2.1 for separate artifact provenance and Section 2.5 for `-post-sb-sync always` A/B).

#### W1: 256 MiB Incompressible Data

| Metric | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| Buffered write (MiB/s) | **2,103.4** | 1,307.1 | 2,062.3 |
| Sync write (`FlushFileBuffers`, MiB/s) | 500.5 | 432.2 | **503.0** |
| `NO_BUFFERING` direct read (MiB/s) | **895.8** | 889.6 | 787.2 |
| Direct read breakdown: `wall` = `cb_read` + `residual` (ms) | **285.8** = **211.1** + 74.7 | 287.8 = 219.2 + **68.6** | 325.2 = 224.9 + 100.3 |
| Same-run write sub-stages: `csum` / `data_write` / `tree_write` / `pre_sb_sync` (ms) | 32.3 / **143.3** / **6.0** / 155.3 | 32.1 / 148.1 / 13.1 / **155.2** | **29.6** / 146.4 / 6.5 / 161.2 |
| Same-run VHDX: `blocks_allocated` / `alloc_flush` / `bat_flush` / `sync_calls` | 8 / 150.5 ms / 4.7 ms / **6** | 8 / 151.0 ms / 4.2 ms / **6** | 8 / **148.2 ms** / **3.2 ms** / 10* |
| 4 KiB entropy micro-probe skip rate | **100%** (2,048 skips / 0 tries) | **100%** (2,048 skips / 0 tries) | **100%** (2,048 skips / 0 tries) |
| Logical data-extent write calls (`w1_data_write_calls`)* | 33 | 260 | 33 |
| Commits / Full SHA-256 readback verification | 5 / ✅ PASS | 5 / ✅ PASS | 5 / ✅ PASS |

*\* `w1_data_write_calls` reflects logical extent-write chunk granularity (`1 MiB` segments in C# vs `8 MiB` coalesced extents in Go/Zig), not physical NVMe I/O count. Zig's `+4` `vhdx.sync_calls` delta (`10` vs `6`) relates to paths such as empty explicit flush syncs, though the aggregate counter alone cannot attribute the entire delta to a single branch.*

#### W2: 256 MiB Compressible Data (`-compress zstd`)

| Metric | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| Buffered write (MiB/s) | 2,326.6 | 2,744.8 | **2,759.5** |
| Sync write (`FlushFileBuffers`, MiB/s) | 1,015.7 | **1,081.3** | 984.4 |
| `NO_BUFFERING` direct read (MiB/s) | **914.8** | 899.0 | 769.8 |
| Direct read breakdown: `wall` = `cb_read` + `residual` (ms) | **279.8** = **201.3** + 78.5 | 284.8 = 222.1 + **62.6** | 332.6 = 238.6 + 93.9 |
| Compression ratio (`268,435,456 B` → `8,388,608 B`) | **32.0×** | **32.0×** | **32.0×** |
| Compression CPU time (`w2_compress_us`) | **16.3 ms** (`16,251 µs`) | 16.9 ms (`16,918 µs`) | 40.0 ms (`39,957 µs`) |
| Logical data-extent write calls (`w2_data_write_calls`) | **8** | 40 | 10 |
| Full SHA-256 readback verification | ✅ PASS | ✅ PASS | ✅ PASS |

### 2.4 Concurrent Mixed Contention & Small Files (W3 & W4)

| Metric | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| **W3**: 4-thread aggregate write throughput (MiB/s) | **520.2** | 510.4 | 509.0 |
| **W3**: Concurrent metadata latency P50 / P99 / Max (400 rounds, ms) | 2.71 / 28.81 / 45.13 | 2.63 / 187.91 / 196.68 | **2.57** / **19.57** / **31.71** |
| **W3**: Slow rounds `>= 40 ms` (`w3_slow_round_count`) | 1 | 4 (all at thread-local `round=10`) | **0** |
| **W3**: Per-step P99 across all 400 rounds `Create+Write` / `Stat` / `Move` / `Delete` (ms) | **3.54** / 0.03 / 10.19 / 13.80 | 8.14 / 0.03 / **6.16** / 3.78 | 7.15 / 0.03 / 12.09 / **3.22** |
| **W4**: 2,000 small files wall time / creation rate | 3.68 s (543.4 f/s) | **3.36 s (595.5 f/s)** | 3.68 s (543.3 f/s) |
| **W4**: Coalesced COW commits during 2,000 small files | 2 | **1** | 4 |
| **W4**: 1,000 case-insensitive `Stat` lookups (ms) | 106.7 (✅) | **93.2** (✅) | 194.9 (✅) |
| **W4**: Sum of 13 selected timed WinFsp callbacks (`w4_engine_total_cb_ms`) | 892.8 ms (`create=215.0`, `write=123.4`) | **412.6 ms** (`create=221.8`, `write=18.6`) | 728.0 ms (`create=222.9`, `write=212.5`) |
| **W4**: Arithmetic residual (`wall - sum(13 selected callbacks)`, ms / `%`) | 2,894.3 ms (`76.4%`) | 3,039.1 ms (`88.0%`) | 3,148.0 ms (`81.2%`) |
| **W4**: `WinFspDirCaseCache` hits / directory scans | 8,002 / **1** | 8,292 / **1** | 6,001 / **1** |

### 2.5 Durability Controls & Overhead (`-post-sb-sync` & `-vhdx-log`)

`btrfs-win` separates two orthogonal durability layers so users can pick the exact safety/throughput balance for their storage medium:

1. **Btrfs superblock flush policy (`-post-sb-sync always|on-flush`, default `always`)**: Every commit always performs a mandatory `pre_sb_sync` barrier before writing superblocks. `-post-sb-sync always` also forces a post-superblock `FlushFileBuffers` on every intermediate background commit; `-post-sb-sync on-flush` defers that extra barrier until an explicit `FlushFileBuffers`, `Sync()`, unmount, or live-upgrade handoff. Same-run `v0.3.5` A/B measurement on 256 MiB W1 incompressible transfers:

| Engine | `-post-sb-sync` | W1 Buffered (MiB/s) | W1 Sync (MiB/s) | Commits | `pre_sb_sync` (µs) | `post_sb_sync` (µs) | VHDX `sync` Calls | SHA-256 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| Go | `always` (default) | 1,847.7 | 482.3 | 6 | 164,337 | 4,323 | 12 | ✅ |
| Go | `on-flush` | 2,103.4 | 500.5 | 5 | 155,271 | 319 | 6 | ✅ |
| C# NativeAOT | `always` (default) | 2,080.0 | 495.6 | 5 | 166,163 | 4,146 | 10 | ✅ |
| C# NativeAOT | `on-flush` | 1,307.1 | 432.2 | 5 | 155,239 | 0 | 6 | ✅ |
| Zig | `always` (default) | 1,677.9 | 462.2 | 5 | 166,059 | 4,083 | 10 | ✅ |
| Zig | `on-flush` | 2,062.3 | 503.0 | 5 | 161,240 | 812 | 10 | ✅ |

On local NVMe, `always` adds only `4.1–4.3 ms` of cumulative `post_sb_sync` time across a 256 MiB transfer, keeping strict per-commit superblock durability essentially free while `on-flush` cuts VHDX `sync` calls on high-latency HDDs or remote storage.

2. **VHDX metadata BAT journaling (`-vhdx-log`, default off on `mount`, default on in `vhdx compact`)**: Enabling `[MS-VHDX]` circular-log journaling on dynamic block allocation adds header `LogGuid` switches and journal flush barriers whenever a brand-new VHDX block is allocated (steady-state overwrites to already-allocated blocks do not touch the BAT and incur ~0% overhead). Measured in dedicated new-block allocation microbenchmarks:

| Engine | New-Block Allocation Microbenchmark | `-vhdx-log` Off (Default) | `-vhdx-log` On | Relative Latency |
| --- | --- | ---: | ---: | ---: |
| Go (`go/pkg/vhdx`) | 16 × new 2 MiB BAT allocations + `Sync` | 39.01 ms/op | 237.96 ms/op | **6.10×** |
| C# (`BtrfsWin.Core`) | Dynamic / differencing new-block allocation | 1.00× baseline | Dynamic **2.21×** / Diff **11.3×** | **2.21× / 11.3×** |
| Zig (`zig/src/vhdx.zig`) | 32 × new-block BAT allocations | 1.00× baseline | **2.06×** | **2.06×** |

### 2.6 Handle-Preserving Live Upgrade & 3×3 Cross-Engine Integrity

#### Same-Engine Live Upgrade (1 Active Application Handle + 2,007 Tracked Handle Entries, `-profile hdd -post-sb-sync always`) & Rollback

| Metric | Go | C# NativeAOT | Zig |
| --- | ---: | ---: | ---: |
| Application live handle verified / Tracked entries transferred | 1 / 2,007 | 1 / 2,007 | 1 / 2,007 |
| Handoff payload size (bytes) | 482,595 | 434,094 | 514,788 |
| Drain custom OVERLAPPED dispatcher (`drain_ms`) | 2.69 ms | 2.53 ms | **1.76 ms** |
| Flush & close old FS (`flush_close_ms`) | **0.00 ms** | 0.15 ms | 1.64 ms |
| Export + serialize + pipe send | 4.03 ms | **1.54 ms** | 4.41 ms |
| Standby takeover (`takeover_ms`) | 16.94 ms | 10.35 ms | **7.94 ms** |
| **Total I/O handoff pause (`total_ms`)** | 19.63 ms | **13.12 ms** | **15.42 ms** |
| End-to-end CLI wall time incl. process spawn | 171.1 ms | 193.4 ms | **168.3 ms** |
| Simulated-failure automatic rollback (`-simulate-fail`) | ✅ (`124.9 ms`) | ✅ (`248.5 ms`) | ✅ (`133.9 ms`) |

In `v0.3.5`, all three engines fall within a **`13.12–19.63 ms`** I/O pause band across 2,007 transferred handle entries. Zig's drop from earlier releases (`50.56 ms` in `v0.3.4` to `15.42 ms` in `v0.3.5`) is a cross-release observation rather than a single-change controlled A/B; `v0.3.5` removed newly triggered synchronous `metrics.json` writes from the pause window, while `total_ms` still includes waiting for any already in-flight metrics snapshot to finish.

#### Cross-Engine Live-Upgrade Ring (`csharp -> go -> zig -> csharp`, 3 Active Application Handles: 2 on Same File + 1 Auxiliary)

| Hop | Profile / `-post-sb-sync` Override | Drain / Flush-Close | Standby Takeover | Total I/O Pause (`total_ms`) | CLI Wall Time | Data Integrity |
| --- | --- | ---: | ---: | ---: | ---: | :---: |
| `csharp -> go` | `hdd` / `on-flush` | 3.06 ms / 0.26 ms | 7.37 ms | 10.81 ms | 158.31 ms | ✅ PASS |
| `go -> zig` | `ssd` / `always` | 2.57 ms / 1.01 ms | 6.34 ms | **10.23 ms** | 141.13 ms | ✅ PASS |
| `zig -> csharp` | `hdd` / `on-flush` | 3.91 ms / 5.14 ms | 12.28 ms | 21.80 ms | 286.73 ms | ✅ PASS |

After completing the closed three-engine ring and unmounting, all three engines verified the resulting VHDX with `check -data` (0 errors: C# `62.19 ms`, Go `57.60 ms`, Zig `49.34 ms`).

#### 3×3 Cross-Engine Offline `check -data` Matrix (Post-Stress 2 GiB VHDX: 100,352 × 4 KiB = 392 MiB BLAKE2b Data + B-trees)

End-to-end CLI wall time below includes process startup, VHDX open, full B-tree and metadata reconciliation (see [User Guide §7](docs/user-guide.md)), and all 100,352 data-sector BLAKE2b checks:

| Checker \ Image Producer | C# NativeAOT VHDX | Go VHDX | Zig VHDX |
| --- | ---: | ---: | ---: |
| **C# NativeAOT `check -data`** | ✅ 0 errors (**396.2 ms**) | ✅ 0 errors (489.8 ms) | ✅ 0 errors (**393.4 ms**) |
| **Zig `check -data`** | ✅ 0 errors (474.0 ms) | ✅ 0 errors (**405.3 ms**) | ✅ 0 errors (403.6 ms) |
| **Go `check -data`** | ✅ 0 errors (555.2 ms) | ✅ 0 errors (422.4 ms) | ✅ 0 errors (641.2 ms) |

### 2.7 Bottlenecks & Sub-Stage Accounting (`v0.3.5` Unified Run Attribution)

Engine sub-stage figures below come from unified benchmark run `20261210-235757-9fba2f` (`metrics_stale=false`, Windows Defender real-time protection ON, `defender_bench_excluded=false`), referenced against the separate same-session bare host NTFS probe on `C:` NVMe (`2,198.2 MiB/s` buffered write, `987.3 MiB/s` sync write, `1,827.6 MiB/s` `NO_BUFFERING` direct read / `140.1 ms` wall).

#### A. W1 Incompressible Sync Write Sub-Stage Ledger (256 MiB)

| Sub-Stage (`v0.3.5` Unified Run) | Go | C# NativeAOT | Zig | Accounting Scope |
| --- | ---: | ---: | ---: | --- |
| W1 Sync Write Throughput (MiB/s) | 500.5 | 432.2 | **503.0** | Separate bare host NTFS probe on `C:`: **`987.3 MiB/s`** |
| `csum` (65,536 × 4 KiB BLAKE2b, ms) | 32.3 | 32.1 | **29.6** | Engine multi-core SIMD BLAKE2b checksum compute |
| `data_write` (ms) | **143.3** | 148.1 | 146.4 | Engine logical extent mapping + VHDX dynamic allocation (8 new blocks) + host NTFS file writes (not raw NVMe-only time) |
| `tree_write` (ms) | **6.0** | 13.1 | 6.5 | COW B-tree node serialization & writes |
| `pre_sb_sync` (ms) | 155.3 | **155.2** | 161.2 | Pre-superblock sync total encompassing the underlying device/BAT flush barriers (`alloc_flush` `148.2–151.0 ms`, `bat_flush` `3.2–4.7 ms`; does not imply a separate third flush beyond those barriers) |
| WinFsp `cb_write` (ms) | 223.7 | 214.2 | **183.0** | Cumulative time inside WinFsp `Write` callbacks (overlaps async flusher; not additive with commit stages) |

*Note: `flushing_wait_ms` is intentionally omitted from cross-engine additive comparisons because each engine measures backpressure/flush-wait scope differently. Likewise, Zig's `10` vs `6` `vhdx.sync_calls` count relates to paths including empty explicit flushes, but the aggregate counter alone cannot attribute all 4 extra calls to a single branch.*

#### B. W1 & W2 `NO_BUFFERING` Direct Read 4-Stage Breakdown (256 MiB)

| Read Stage (`v0.3.5` Unified Run, ms) | Go (W1 / W2) | C# NativeAOT (W1 / W2) | Zig (W1 / W2) |
| --- | ---: | ---: | ---: |
| Total `ReadFile` Wall (`direct_read_wall_ms`; bare NTFS W1 probe = `140.1 ms`) | **285.8** / **279.8** | 287.8 / 284.8 | 325.2 / 332.6 |
| Inside Engine `cb_read_ms` | **211.1** / **201.3** | 219.2 / 222.1 | 224.9 / 238.6 |
| ↳ `read_csum_lookup_ms` (CSUM_TREE B-tree lookup) | **0.7** / 3.2 | 1.1 / **0.7** | 1.4 / 1.8 |
| ↳ `read_dev_io_ms` (backing VHDX/NTFS read) | 149.2 / 21.9 | **131.4** / 22.5 | 178.5 / **19.0** |
| ↳ `read_verify_ms` (BLAKE2b verification) | 49.9 / 10.8 | 58.8 / **7.0** | **43.6** / 15.4 |
| ↳ Unsplit residual inside `cb_read` (`cb_read - sum(3 stages)`) | 11.3 / 165.4 | 27.9 / 191.9 | **1.4** / 202.4 |
| Unattributed Residual (`wall - cb_read`, includes WinFsp IPC, OS I/O, scheduling) | 74.7 / 78.5 | **68.6** / **62.6** | 100.3 / 93.9 |

On W1 incompressible reads, backing VHDX/NTFS reads (`131.4–178.5 ms`) and BLAKE2b verification (`43.6–58.8 ms`) account for nearly all of `cb_read`, while `csum_lookup` is `0.7–1.4 ms`. On W2 compressed reads, backing I/O drops to `19.0–22.5 ms` and `165.4 / 191.9 / 202.4 ms` falls into the **unsplit residual inside `cb_read`** (`cb_read - (csum_lookup + dev_io + verify)`): this is not an isolated zstd-decompression timer — code structure points to per-extent serial `zstd` decompression as the primary suspect, mixed with compressed-cache handling, memory copies, extent mapping, and lock overhead. Across both workloads, `wall - cb_read` stays in `62.6–100.3 ms`.

#### C. W3 Concurrent Metadata Tail Latency — Per-Step Profiler (All 400 Rounds)

| Engine (`v0.3.5`) | Total P50 / P99 / Max (ms) | Per-Step P99 (All 400 Rounds): `Create+Write` / `Stat` / `Move` / `Delete` (ms) | Per-Step Max: `Create+Write` / `Stat` / `Move` / `Delete` (ms) | Slow Rounds (`>= 40 ms`) |
| --- | ---: | ---: | ---: | ---: |
| **Zig** | **2.57** / **19.57** / **31.71** | 7.15 / 0.03 / 12.09 / **3.22** | 19.06 / 0.04 / **16.12** / 12.08 | **0** |
| **Go** | 2.71 / 28.81 / 45.13 | **3.54** / 0.03 / 10.19 / 13.80 | **13.78** / 0.09 / 19.50 / 17.14 | 1 (`45.13 ms`: `cw=11.98`, `mv=17.20`, `dl=15.94`) |
| **C# NativeAOT** | 2.63 / 187.91 / 196.68 | 8.14 / 0.03 / **6.16** / 3.78 | 187.55 / 0.09 / 187.67 / **6.81** | 4 (thread-local `round=10`: 2 in `Move` `180.2–187.7 ms`, 2 in `Create+Write` `186.8–187.6 ms`) |

Note that each per-step P99 is computed across **all 400 rounds** (not after excluding slow samples), and `round=10` is a per-thread local iteration index rather than a shared absolute timestamp. In C#'s run, the 4 slow samples occurred on `Move` and `Create+Write` while cumulative user-mode `cb_rename`/`cb_create` time remained tens of milliseconds. Because the harness records neither synchronized wall timestamps nor Windows kernel wait stacks, contention on `winfsp-x64.sys`'s kernel volume-rename lock waiting for an in-flight `FlushBuffers` IRP or commit barrier is noted only as a **candidate explanation requiring kernel/ETW trace verification**, alongside ordinary single-run concurrency variance.

#### D. W4 Small Files — 13 Selected Timed Callbacks vs Arithmetic Residual

| Engine (`v0.3.5`, Defender ON, `defender_bench_excluded=false`) | W4 Two-Phase App Wall (`2,000 Files + 1,000 Stat`, ms) | Sum of 13 Selected Timed WinFsp Callbacks (`w4_engine_total_cb_ms`) | Arithmetic Residual (`wall - sum(13 selected callbacks)`, ms / `%`) |
| --- | ---: | ---: | ---: |
| **C# NativeAOT** | **3,451.7** | **412.6 ms** (`create=221.8`, `write=18.6`) | 3,039.1 ms (`88.0%`) |
| **Go** | 3,787.1 | 892.8 ms (`create=215.0`, `write=123.4`) | 2,894.3 ms (`76.4%`) |
| **Zig** | 3,876.0 | 728.0 ms (`create=222.9`, `write=212.5`) | 3,148.0 ms (`81.2%`) |

`w4_engine_total_cb_ms` sums **13 selected timed callbacks** (`create`, `write`, `open`, `close`, `cleanup`, `set_file_size`, `set_basic_info`, `get_sec_by_name`, `read_dir`, `read`, `flush`, `get_file_info`, `get_security`; the three engines export 15 callback timers in total, additionally exporting `rename` and `can_delete_or_set_delete`). The `76.4–88.0%` figure is strictly the **arithmetic residual** obtained by subtracting that cumulative 13-callback sum from the two-phase application wall time (`2,000 files + 1,000 Stat`) — not a strict measure of non-callback wall share — and mixes Windows I/O Manager, Defender scanning, WinFsp IPC transitions, untimed/unselected callbacks, directory creation, and OS delayed-close windows.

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
| Integrity protection | Full data + metadata checksums by default (4 algorithms) + `scrub` & offline `check -repair` | Metadata journaling only | Metadata default; data Integrity opt-in (disabled by default on DevDrive) |
| Compression & snapshots | Transparent `zstd`/`zlib`/`lzo` + subvolumes & O(1) RW/RO snapshots | LZNT1 / WOF only; volume VSS only | No transparent compression; no subvolumes |
| Linux interoperability | Native byte-for-byte Linux 6.18 bidirectional compatibility + `send`/`receive` | Basic RW via `ntfs3`/`ntfs-3g` | Not supported on Linux |
| Best-fit role on Windows | Portable/VHDX data volumes, BitLocker-backed Btrfs containers, Linux/Windows exchange, compressed archives, live-upgradable mounts | OS boot volume & general Windows system drive | High-frequency local tiny-file build caches (DevDrive) |

---

## 4. Reproduction

All commands run from the repository root on Windows (never target a production drive):

```powershell
# 1. Unified 3-language host benchmark (default Defender policy; add -ExcludeBenchmarkDriveFromDefender in an elevated shell to temporarily exclude only the test drive & scratch dir with verified re-read cleanup)
.\tests\benchmarks\Run-UnifiedBenchmark.ps1 `
  -Engines @(
    "csharp=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-csharp-windows-amd64.exe",
    "go=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-go-windows-amd64.exe",
    "zig=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-zig-windows-amd64.exe"
  ) `
  -JsonOut .\bench_v035.json

# Optional (elevated PowerShell): opt-in temporary Defender exclusion for test drive + scratch dir (removed and re-read verified in finally; outputs defender_exclusions_restored_verified)
.\tests\benchmarks\Run-UnifiedBenchmark.ps1 -ExcludeBenchmarkDriveFromDefender `
  -Engines @(
    "csharp=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-csharp-windows-amd64.exe",
    "go=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-go-windows-amd64.exe",
    "zig=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-zig-windows-amd64.exe"
  ) `
  -JsonOut .\bench_v035_excl.json

# 2. Full 7-scenario contract suite (including same-engine & 3-engine cross-engine live-upgrade rings)
.\tests\contract\Run-ContractSuite.ps1 `
  -RequireWinFsp `
  -Engines @(
    "csharp=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-csharp-windows-amd64.exe",
    "go=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-go-windows-amd64.exe",
    "zig=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-zig-windows-amd64.exe"
  ) `
  -JsonOut .\contract_v035.json

# 3. 10-target Hyper-V cross-filesystem benchmark (btrfs-win vs NTFS / ReFS / ReFS Integrity / ReFS DevDrive)
.\tests\bench_fs_compare.ps1
```
