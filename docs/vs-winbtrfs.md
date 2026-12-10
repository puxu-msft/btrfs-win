**English** · [简体中文](vs-winbtrfs.zh.md) | [Overview](../README.md) · [User Guide](user-guide.md) · [Architecture](architecture.md) · **vs WinBtrfs** · [Benchmarks](../BENCHMARK.md)

# Two Approaches to Btrfs on Windows: An Objective Technical Comparison of `btrfs-win` and `WinBtrfs` (`maharmstone/btrfs`)

> **Baseline & Scope**: Compiled from source code, Release assets, and public repository records as of 2026-12-11, comparing [`puxu-msft/btrfs-win`](https://github.com/puxu-msft/btrfs-win) (latest Release `v0.3.5`, local working tree `01bbaf0`) and [`maharmstone/btrfs`](https://github.com/maharmstone/btrfs) (WinBtrfs, latest Release `v1.10`, default branch `2eee38d`). Unless explicitly noted, `btrfs-win` refers to the WinFsp 2.2 user-mode read/write engines in Go, C# NativeAOT, and Zig; `kernel/btrfskm.sys` is called out separately as a read-only kernel prototype. This report never invents head-to-head benchmark numbers, and every technical claim traces back to verifiable source code or automated test records.

---

## 1. Overview: Two Complementary Engineering Architectures

Running Btrfs on Windows today offers two distinct engineering paths:

- **`WinBtrfs` (`maharmstone/btrfs`)** is a decade-old native Windows kernel-mode filesystem driver (`btrfs.sys`) integrated directly with the Windows storage stack, Cache Manager, PnP device discovery, and File Explorer Shell property sheets. Its goal is to make physical Btrfs partitions behave like native NTFS volumes inside Windows.
- **`btrfs-win` (`puxu-msft/btrfs-win`)** is a multi-engine user-mode implementation (**Go 1.27.4**, **C# .NET 11 NativeAOT**, and **Zig 0.17.1**) built for modern workflows. It bridges into Windows through the mature, signed **WinFsp 2.2** driver while natively reading and writing dynamic/differencing `[MS-VHDX]` containers as well as raw MBR/GPT partitions. It focuses on **eliminating custom read/write kernel code, covering modern Linux 6.x Btrfs features, supporting controlled handle-preserving live upgrades, and cross-verifying on-disk correctness across three independent languages**.

Rather than a simple "new replaces old" story, the two projects reflect different architectural trade-offs. Choosing well starts with understanding each project's real boundaries.

```mermaid
flowchart LR
    subgraph BW["btrfs-win (User-Mode Multi-Engine)"]
        direction TB
        App1["Windows Apps / Explorer"] --> WinFsp["Signed WinFsp 2.2 Kernel Driver"]
        WinFsp <--> Engine["User-Mode Engine: Go / C# / Zig\n(Handle-preserving live upgrade & cross-engine handoff)"]
        Web["React + Caddy Local Control Plane\nREST API v1 / Metrics & Events"] -.manage.-> Engine
        Engine --> Store1["Native Dynamic/Diff VHDX (inherits host BitLocker)\nor Raw Partitions / Multi-Device RAID"]
    end

    subgraph WB["WinBtrfs (Native Kernel FSD)"]
        direction TB
        App2["Windows Apps / Explorer\n(with shellbtrfs.dll Property Sheets)"] --> KDrv["btrfs.sys Native Kernel FSD\n(Cache Manager / Fast I/O / PnP)"]
        KDrv --> Store2["Physical Disks / Btrfs Partitions / Partitionless Volumes\n(incl. RAID5/6, optional experimental Quibble boot)"]
    end
```

---

## 2. Quick Selection Guide: Which One Fits Your Workload?

| Primary Requirement | Recommended Choice | Key Reasoning & Caveats |
| --- | --- | --- |
| Create portable, file-backup-friendly Btrfs data volumes on Windows inside dynamic/differencing VHDX containers while reusing host BitLocker | **`btrfs-win`** | Native `[MS-VHDX]` 1.0 support (parent chains, BAT write journaling, `vhdx compact`) without repartitioning physical disks. Copying a live mounted image is not a consistent snapshot, and differencing `.avhdx` files must be protected together with their parent chain. |
| Avoid installing a custom third-party kernel filesystem driver, limit kernel-policy/BSOD exposure, and automate mounts via CLI, REST API, or Web UI | **`btrfs-win`** | Btrfs parsing, checksumming, compression, and COW transactions run entirely in user mode with zero custom read/write kernel code (WinFsp 2.2 installation is still required to mount). Includes atomic metrics, event logs, and controlled handle-preserving live upgrades. |
| Interoperate with modern Linux 6.x volume formats (`RAID_STRIPE_TREE`, `squota`, `send/receive v2`, SHA-256 `fs-verity`) or run offline integrity repair purely on Windows | **`btrfs-win` (or Linux)** | WinBtrfs v1.10 rejects `RAID_STRIPE_TREE` and `SIMPLE_QUOTA` at mount time, supports only `send/receive v1`, lists full `fs-verity` as TODO, and leaves `ubtrfs.dll`'s `ChkdskEx` as a no-op stub. |
| Plug in a Linux physical disk and let Windows auto-discover Btrfs partitions, manage subvolumes/snapshots from Explorer property sheets, or run online maintenance on live mounts | **`WinBtrfs`** | System-wide PnP device discovery, mature `shellbtrfs.dll` GUI integration, and complete online `scrub` / `balance` / device add-remove / resize paths on mounted volumes. Test driver installation against your target Windows security policies before rollout. |
| Access an existing Btrfs parity RAID array (RAID5 / RAID6) | **Prefer Linux; evaluate `WinBtrfs` if Windows is required** | `btrfs-win` explicitly does not support `RAID56` (not even read-only fallback). WinBtrfs implements parity RAID read/write and scrub; keep backups and test read-only first before exposing production arrays. |
| Windows OS boot drive or high-frequency local build caches creating tens of thousands of tiny files | **Stay on NTFS / ReFS Dev Drive** | For dedicated research into booting Windows from Btrfs, see WinBtrfs + experimental Quibble. `btrfs-win` does not provide OS boot or a production writable Dev Drive, and tiny-file bursts are bounded by user-mode IPC overhead. |

---

## 3. Why Choose `btrfs-win`: Five Differentiating Strengths

### 1. User-Mode Fault Isolation + Native VHDX Containers & Host BitLocker Synergy

For many Windows developers and cross-platform users, repartitioning a physical drive or loading a custom third-party kernel filesystem driver on a managed workstation is a major operational and compliance barrier. `btrfs-win` keeps the entire Btrfs engine (B-tree parsing, checksums, transparent compression, COW transactions) inside a user-mode process and relies solely on the long-established, signed **WinFsp 2.2** driver to bridge into the Windows I/O Manager. Engine faults stay scoped to the user-mode process and mount instance rather than crashing the host kernel directly (though user-mode isolation cannot promise absolute zero-BSOD guarantees or prevent data loss for unflushed writes on power loss).

Equally practical for daily Windows workflows is native **`[MS-VHDX]` 1.0** support across all three engines: a single `mkfs -vhdx` command creates a dynamically expanding `.vhdx` or differencing `.avhdx` directly on an existing NTFS/BitLocker volume without Hyper-V Manager or Disk Management, complete with optional BAT write journaling and offline `vhdx compact` physical shrinkage. Storing container files on a BitLocker-encrypted host drive naturally inherits host-level encryption at rest (note: this is host-layer encryption at rest rather than native Btrfs encryption, and does not protect plaintext access on an unlocked host or files copied onto unencrypted media).

### 2. Modern Linux 6.x Format Coverage + Pure-Windows Offline Check & Repair

Recent Linux 6.x kernels introduced and standardized several key Btrfs features that existing Windows solutions have not yet adopted. `btrfs-win` implements them natively across its user-mode engines:

- **`RAID_STRIPE_TREE`**: Supports Linux 6.18 headerless `RAID_STRIPE_KEY` layouts (with read-only compatibility and write protection for early experimental 8-byte header layouts);
- **Simple Quota (`squota`)**: Tracks `0/<subvolume>` usage and enforces configured limits;
- **`send` / `receive` v1 and v2**: Supports full streams, incremental streams, clone commands, and compressed `ENCODED_WRITE` (explicitly rejecting encrypted `ENCODED_WRITE` per specification);
- **`fs-verity`**: Generates SHA-256 + 4 KiB Merkle trees on regular files, locks them read-only, measures digests, and verifies reads, cross-checked against Linux layout tests;
- **Pure-Windows offline `check [-repair] -data`**: Verifies superblock mirrors, chunk/device accounting, all B-trees and physical replicas, extents and block groups, the free space tree, checksum coverage and data sectors, and all subvolume filesystem trees—performing bounded, deterministic in-place repair directly on Windows (always back up and unmount before repairing).

### 3. Controlled Handle-Preserving Live Upgrades & Cross-Language Engine Switching

User-mode execution unlocks a capability unavailable to conventional kernel drivers. Using a custom WinFsp `OVERLAPPED` request dispatcher, the `upgrade` command prewarms a standby process, briefly drains in-flight requests, duplicates the kernel `VolumeHandle` and `MountHandle` into the standby process, transfers all engine-tracked open handle state over a named pipe, and rolls back automatically to the active process if takeover fails.

This lets you upgrade the engine binary, retune runtime parameters (`-profile`, `-post-sb-sync`, `-compress`, cache sizes), or even **hand off a live drive letter seamlessly among Go, C# NativeAOT, and Zig** without unmounting the volume or closing open application file handles. In `v0.3.5` bare-metal measurements holding 1 active application handle while transferring 2,007 engine-tracked handle entries, same-engine I/O pause measured **13.12–19.63 ms**; a closed three-engine ring (`csharp -> go -> zig -> csharp`) holding 3 active application handles paused for **10.23–21.80 ms** per hop, with automatic rollback verified via `-simulate-fail`.

### 4. Three Independent Language Engines Cross-Checked Against Real Linux 6.18

The hardest risk in filesystem engineering is silent format corruption. Instead of relying on a single implementation testing itself, `btrfs-win` maintains three independent engines in **Go 1.27.4**, **C# .NET 11 NativeAOT**, and **Zig 0.17.1** sharing a strict on-disk and CLI contract, each with a clear strength profile:

| Engine (`v0.3.5` `windows-amd64`) | Binary Size | Standout Strengths | Typical Preference |
| --- | ---: | --- | --- |
| **Go** (`btrfs-win-go.exe`) | 10.17 MiB | Zero-CGO builds, fastest unbuffered direct reads (895.8–914.8 MiB/s), highest 4-thread concurrent writes (520.2 MiB/s), built-in REST API control plane | Default all-rounder balancing direct-read throughput and Web management |
| **C# NativeAOT** (`btrfs-win-csharp.exe`) | 9.33 MiB | Fastest Zstd sync writes (1,081.3 MiB/s), fastest small-file creation & case-insensitive `Stat`, shortest same-engine live-upgrade pause (13.12 ms), lowest idle private memory (7.2 MiB), built-in REST API control plane | Heavy Zstd-compressed writes, low idle private memory, or .NET tooling preference |
| **Zig** (`btrfs-win-zig.exe`) | **4.20 MiB** | Smallest standalone binary (`arm64` is 3.45 MiB), lowest idle/peak/post-stress working set (11.4 / 303.1 / 235.7 MiB), fastest incompressible sync writes (503.0 MiB/s), zero concurrent metadata slow rounds (P99 19.57 ms) | Ultra-compact distribution, minimal working set, and tightest tail latency |

Acceptance runs verify every engine's images in a **3×3 cross-engine `check -data` matrix** and validate outputs externally with **WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum`** plus real Linux kernel mounts. To be candid, sharing specifications and test suites catches single-engine coding errors effectively, but cannot completely eliminate the risk of a shared spec misreading across all three implementations, nor does it substitute for years of broad field exposure.

### 5. Explicit Two-Layer Durability, Observability & Modern Control Plane

`btrfs-win` cleanly separates durability into two orthogonal controls: at the Btrfs transaction layer, `-post-sb-sync always|on-flush` (defaulting to strict `always`) governs the post-superblock flush barrier; at the VHDX container layer, `-vhdx-log` (off by default on `mount`, on by default during `vhdx compact`) enables `[MS-VHDX]` circular-log journaling on BAT block allocations. Paired with atomic `metrics.json` snapshots, throttled JSONL operational event logs, and the Go/C# REST API v1 + React 19 + Caddy local Web UI, operational troubleshooting and automation are far more transparent than manual registry edits or GUI dialogs (note: Caddy binds to local loopback by default and is not a public multi-tenant service).

---

## 4. Giving Credit Where Due: `WinBtrfs`'s Mature Strengths

Any credible comparison must acknowledge why `maharmstone/btrfs` remains the most widely used open-source Btrfs driver on Windows. `WinBtrfs` (`v1.10`) holds substantial, hard-earned advantages in several areas:

1. **A Decade of Community Maturity & Broad Architecture Support**: Created in 2016 with roughly 7,966 stars, 316 forks, and over 5,300 commits under a clear **LGPL-3.0** license, official releases span `x86 / amd64 / arm / aarch64` with debug symbols and established Chocolatey, Scoop, and ReactOS packaging.
2. **Seamless Native Windows Volume Integration**: Running in kernel mode as `btrfs.sys`, WinBtrfs automatically discovers physical Btrfs partitions and partitionless volumes that Windows Disk Management ignores, integrating directly with the Windows Cache Manager and Fast I/O without manual mount commands per disk.
3. **Mature Desktop Shell Integration & Experimental OS Boot**: Ships `shellbtrfs.dll` for File Explorer context menus and property sheets (subvolumes, snapshots, reflinks, space usage, scrub/balance), integrates `ubtrfs.dll` with Windows formatting, and pairs with the author's experimental UEFI bootloader [Quibble](https://github.com/maharmstone/quibble) for users exploring Windows boot from Btrfs.
4. **Online Maintenance on Live Mounts & Parity RAID5/6**: Supports running `scrub`, `balance` (including resuming a balance started under Linux), and TRIM/discard directly against mounted volumes, alongside device add/remove, volume resize, degraded mounts, and **RAID5/6 parity read/write and scrub**.
5. **Deeper Windows Security & POSIX Ownership Bridging**: Provides registry-based `Mappings` / `GroupMappings` between Windows SIDs and Linux UIDs/GIDs, `setgid`, LXSS permission passthrough, Windows 10 per-directory case-sensitivity flags, and oplocks, backed by native NT API semantic tests in `src/tests` (covering mmap, oplocks, ADS, EA, security descriptors, and reparse points).

---

## 5. Deep Comparison Matrix

### 5.1 Architecture, Deployment & Windows Ecosystem Integration

| Dimension | `btrfs-win` (`v0.3.5` / `01bbaf0`) | `WinBtrfs` (`v1.10` / `2eee38d`) |
| --- | --- | --- |
| **Execution Model** | Standalone user-mode binaries (Go / C# NativeAOT / Zig) bridged via **WinFsp 2.2**; all three engines are interchangeable on the same volume. | Native Windows kernel FSD (`btrfs.sys`) directly connected to volume devices, Cache Manager, Fast I/O, and PnP. |
| **Driver Install & Security Policy** | **No custom kernel driver** on the read/write path, but **requires installing WinFsp 2.2** (which includes WinFsp's signed kernel driver). Portable binaries/images do not mean zero-admin setup. | Official releases ship signed INF kernel drivers; whether loading succeeds still depends on host Secure Boot, Windows Driver Policy, HVCI/Memory Integrity, and enterprise controls (some Win11 Code Integrity rejections have been reported on `v1.10`, e.g. [#833](https://github.com/maharmstone/btrfs/issues/833), though this does not mean all Win11 systems fail). |
| **Fault Isolation** | Engine crashes normally stay confined to the user-mode process and mount point (unflushed data can still be lost; absolute zero-BSOD is never promised). | Kernel-mode defects can trigger host BSODs or system hangs (see recent issue examples in Section 8). |
| **Physical Disks & OS Boot** | Supports raw devices/images, MBR/GPT partition slicing (`-part`), and multi-device discovery by FSID (`-scan-dir`); **no native PnP auto-enumeration and no Windows OS boot**. | Natively discovers physical Btrfs partitions and partitionless volumes (as of `v1.10`, RAID is no longer offered on removable media; Linux MD RAID underneath requires WinMD). Experimental OS boot via Quibble. |
| **VHDX Containers** | **Native `[MS-VHDX]` 1.0**: direct creation/mounting of dynamic `.vhdx` and differencing `.avhdx`, parent-chain resolution, BAT log replay/write journaling, and offline `compact`. | Can mount Btrfs inside a Windows-attached virtual disk externally, but includes **no built-in** VHDX container creation, parent-chain handling, BAT journaling, or compaction CLI. |
| **Management & Automation** | Unified CLI + Go/C# REST API v1 + React 19 + Caddy local Web UI + atomic JSON metrics and JSONL event stream. | Explorer Shell extension (`shellbtrfs.dll`) + global/per-volume registry settings; selected actions can be triggered via `rundll32` (README notes it cannot return error codes). |
| **Live Upgrade / Engine Handoff** | **Supported**: controlled handle-preserving same-engine upgrade and cross-engine handoff (10–22 ms pause, automatic rollback on failure). | No equivalent handle-preserving live driver handoff; driver updates follow standard kernel driver upgrade procedures. |
| **ACL / SID / POSIX Ownership** | Opt-in `-acl` persists `security.NTACL` (default off); EA maps to `user.*`; no administrator SID↔UID mapping equivalent to WinBtrfs registry `Mappings`/`GroupMappings`. | Native `security.NTACL`, registry `Mappings`/`GroupMappings` for SID↔UID/GID translation, `setgid`, and LXSS permission passthrough. |
| **ADS / Case Sensitivity / Reparse Points** | ADS enabled by default via **`user.ads.<name>`**; mount-wide `-case-sensitive` switch with default case-insensitive directory caching; symlinks, junctions, EA, and `user.DOSATTRIB`. | ADS stored as **`user.<stream>`** (e.g. `user.Zone.Identifier`); Windows 10 **per-directory** case-sensitivity flags, oplocks, symlinks, other reparse points, and NT EA. |

### 5.2 On-Disk Format, Linux 6.x Features & Maintenance

> Note: "Supported" means verified source implementation and CLI/API entry points exist—not an unlimited claim covering every obscure Linux layout or future extension.

| Btrfs Feature / Maintenance | `btrfs-win` (User-Mode Engines) | `WinBtrfs` (`v1.10`) |
| --- | --- | --- |
| **Checksum Algorithms** | CRC32C / XXHASH64 / SHA-256 / BLAKE2b-256 (excluding `NODATASUM` files) | Same 4 algorithms |
| **Transparent Compression** | zlib / LZO / Zstd with 4 KiB entropy micro-probe (100% skip rate on high-entropy incompressible data) | zlib / LZO / Zstd (`v1.10` added writing compressed inline extents) |
| **Subvolumes, Snapshots & Reflink** | RW/RO snapshots, default subvolume management, shared-extent cloning, and Windows duplicate-extents ioctl path | Full subvolume/snapshot/reflink support and Explorer workflows (`v1.10` fixed snapshot writes and 32-bit duplicate extents) |
| **Basic & Mirrored RAID (SINGLE / DUP / 0 / 1 / 10 / 1C3 / 1C4)** | Format, read/write, mirror self-healing, and supported balance conversions | Full support plus degraded mounts, device add/remove, and volume resize |
| **Parity RAID5 / RAID6** | **Not supported** (`RAID56` excluded from supported incompat mask; no read-only fallback) | **Read/write and scrub implemented** (standard Btrfs parity RAID caveats still apply) |
| **`RAID_STRIPE_TREE`** | **Supported** (Linux 6.18 headerless `RAID_STRIPE_KEY`; early 8-byte header layout read-compatible with write restriction; applies to eligible data-only stripes) | **Rejected at mount** (constant defined in `btrfs.h` but omitted from `INCOMPAT_SUPPORTED`) |
| **`free-space-tree v2`, `block-group-tree`, `no-holes`, `skinny-metadata`, `metadata_uuid`** | Full read/write support with test coverage alongside classic layouts | Full support (`block-group-tree` since `v1.9`, free-space bitmap writes added in `v1.10`) |
| **Quotas (qgroup / `squota`)** | **Simple Quota (`squota`)** `0/<subvolume>` accounting and limits; **no** legacy hierarchical qgroups (Go explicitly rejects `QuotaEnable(false)`) | **Not supported** (listed as TODO in README; volumes with `SIMPLE_QUOTA` are rejected at mount) |
| **`send` / `receive`** | **v1 and v2** (full/incremental/clone/compressed `ENCODED_WRITE`; encrypted `ENCODED_WRITE` explicitly rejected) | **v1 only** (`send.cpp` hardcodes version 1; `recv.cpp` rejects versions > 1) |
| **`fs-verity`** | **Supported for regular files** (SHA-256 + 4 KiB Merkle tree enable, read-only lock, measure, and read verification) | Accepts `COMPAT_RO_VERITY` without immediate mount rejection, but README still lists full `fs-verity` as TODO with no full Merkle tree enable/verify implementation found |
| **`scrub` / `balance` / `discard`** | Core operations implemented (including mirror repair, profile/usage filters, and `mount -discard`), **but not all are online on live mounts**: the Web control plane requires unmounting first for `balance`, explicit `discard`, and `scrub -repair`, and CLI commands open device paths directly | **Online execution on mounted volumes** for `scrub`, `balance` (including resuming a Linux-initiated balance), and TRIM/discard via Shell and FSCTL paths |
| **Formatting & Offline Check/Repair** | Native `mkfs` + **pure-Windows offline deep `check [-repair] -data`** (structural, reference, and data checksum verification with bounded in-place repair; not a replacement for every forensic tool in `btrfs-progs`) | `mkbtrfs.exe` / `ubtrfs.dll`, but `ubtrfs.dll`'s **`ChkdskEx` is an empty stub** that performs no on-disk repair even when returning success; offline repair requires Linux |
| **Non-Empty Linux Tree Log** | **Conservative policy**: preserves the log intact and forces read-only mount until cleanly replayed and unmounted on Linux | `mount_vol` includes a branch zeroing a non-empty in-memory `log_root`; README lists full transaction log replay as TODO |
| **Zoned / `extent-tree-v2`** | Not implemented; unknown `incompat` rejected, unknown `compat_ro` normally forced read-only | Not in `v1.10` `INCOMPAT_SUPPORTED`; likewise rejects unknown `incompat` and forces read-only on unknown `compat_ro` |

---

## 6. Dual-Driver Interoperability & Migration Caveats

If the same Btrfs volume or backup stream must move between `btrfs-win`, `WinBtrfs`, and Linux, keep four hard boundaries in mind:

1. **Different NTFS Alternate Data Stream (ADS) Encodings**: `btrfs-win` stores ADS under `user.ads.<stream>`, whereas WinBtrfs uses `user.<stream>` (for example `user.Zone.Identifier`). Switching a volume directly between the two drivers will not expose Mark-of-the-Web or custom streams identically; verify affected files before migrating.
2. **Mutually Exclusive Feature Bits**: If a shared volume must remain mountable by WinBtrfs `v1.10`, **do not enable `RAID_STRIPE_TREE` or `squota`** during formatting or maintenance. Conversely, volumes intended for `btrfs-win` **cannot use RAID5/6**.
3. **Force Protocol v1 for `send` / `receive` Interop**: When exchanging full or incremental snapshot streams with WinBtrfs, pass `-proto 1` to `btrfs-win send` instead of sending v2 compressed streams.
4. **Windows Extended Metadata Is Not Losslessly Universal**: Although `btrfs-win` reads/writes `user.DOSATTRIB` and optionally persists `security.NTACL`, that does not guarantee full three-way lossless preservation of Windows ACL inheritance, SID/UID mappings, and every reparse point across `btrfs-win`, WinBtrfs, and Linux.

---

## 7. Performance Characteristics, Verifiable Measurements & Honest Boundaries

### 1. Boundary First: No Head-to-Head Same-Host Benchmark Exists Yet

As of 2026-12-11, **there is no direct same-hardware, same-storage, same-checksum, same-durability head-to-head benchmark comparing `btrfs-win` against `WinBtrfs`**. Accordingly, this report **does not claim `btrfs-win` is faster than WinBtrfs, nor that WinBtrfs is universally faster**. Architecturally:

- `WinBtrfs` runs in kernel mode, avoiding WinFsp kernel/user round trips and integrating directly with the Windows Cache Manager and Fast I/O; real-world speed still depends on checksums, compression, locking, driver implementation, media, and security filter drivers.
- `btrfs-win` crosses the WinFsp user-mode boundary, yet maintains strong sequential bulk throughput thanks to multi-core SIMD checksumming (BLAKE2b/CRC32C) and transparent Zstd compression; its primary architectural weakness is **high-frequency tiny-file metadata bursts**.

### 2. Reproducible `btrfs-win` `v0.3.5` Bare-Metal Summary

The figures below come directly from [`BENCHMARK.md`](../BENCHMARK.md) (Windows Server 2025 Build 26100 bare metal, Intel Core i9-10900X + KIOXIA 1 TB NVMe, 2 GiB dynamic VHDX, BLAKE2b checksums, SSD profile, Zstd compression, Windows Defender real-time protection ON with no extra temporary exclusions added; main pass uses `-post-sb-sync on-flush`, with same-run A/B against the product default `always`):

| Workload | Go 1.27.4 | C# NativeAOT | Zig 0.17.1 | Context & Notes |
| --- | ---: | ---: | ---: | --- |
| 256 MiB Incompressible: Sync Write / Unbuffered Direct Read (MiB/s) | 500.5 / **895.8** | 432.2 / 889.6 | **503.0** / 787.2 | Bare host NTFS probe on the same NVMe: 987.3 sync write / 1,827.6 direct read; ~44%–51% of bare NTFS write throughput despite per-sector BLAKE2b + COW + dynamic VHDX barriers |
| 256 MiB Compressible Text: Zstd Sync Write / Direct Read (MiB/s) | 1,015.7 / **914.8** | **1,081.3** / 899.0 | 984.4 / 769.8 | Structured JSON log payload achieved 32× compression (workload-specific, not generalizable to arbitrary files), matching or beating uncompressed bare NTFS sync writes |
| 8-Thread Mixed Contention: 4-Writer Aggregate (MiB/s) / 4-Metadata P99 (ms) | **520.2** / 28.81 | 510.4 / 187.91* | 509.0 / **19.57** | *C# recorded 4 slow samples out of 400 rounds at thread-local round 10; Zig recorded 0 rounds ≥ 40 ms |
| 2,000 × 2 KiB Small Files (files/s) / 1,000 Case-Insensitive `Stat` (ms) | 543.4 / 106.7 | **595.5** / **93.2** | 543.3 / 194.9 | Arithmetic residual (`wall - sum(13 selected timed callbacks)`) is 76.4%–88.0%, mixing Windows I/O, Defender, WinFsp IPC, unselected callbacks, and delayed closes—do not attribute solely to context switching |
| Same-Engine Handle-Preserving Live Upgrade I/O Pause (ms) | 19.63 | **13.12** | 15.42 | 1 active app handle + 2,007 engine-tracked entries transferred; closed 3-engine ring (3 active app handles) measured 10.23–21.80 ms |
| Offline Full-Data `check -data` (ms, 392 MiB BLAKE2b) | 422.4–641.2 | **393.4–489.8** | 403.6–474.0 | 3×3 cross-engine verification matrix, 0 errors across all 9 pairs |
| Idle Working Set / Private Memory (MiB) | 18.2 / 54.2 | 15.4 / **7.2** | **11.4** / 42.4 | Comparing memory with a kernel driver must also account for kernel pool and OS page cache, not user private bytes alone |

On durability overhead: same-run A/B testing on local NVMe showed that the default strict per-commit flush (`-post-sb-sync always`) adds only **4.1–4.3 ms** of cumulative `post_sb_sync` time across an entire 256 MiB transfer—essentially free on NVMe. Enabling `-vhdx-log` adds BAT journaling barriers **only when allocating brand-new dynamic blocks** (2.06×–6.10× in new-block microbenchmarks, up to 11.3× on differencing disks), with near-zero steady-state overhead on overwrites to already-allocated blocks.

### 3. Cross-Filesystem Reference & `kernel/btrfskm.sys` Prototype Boundaries

- **Compared Against Native Windows Filesystems & the WinFsp Ceiling**: In a separate Hyper-V Windows Server 2025 VM (2 vCPU / 4 GiB), `btrfs-win` wrote 32 MiB of compressible data **2.4–2.7× faster** than NTFS `compact /c` while consuming **65% less physical space** (2.09 MiB vs 6.00 MiB). On 500×1 KiB small-file creation, all three engines (617–762 ops/s) already match WinFsp's official zero-disk, zero-checksum in-memory `memfs` (671.5 ops/s), while trailing kernel-mode ReFS Dev Drive (11,815 ops/s). That confirms **the user-mode engines have effectively reached the WinFsp boundary, and heavy tiny-file local build caches belong on ReFS Dev Drive**.
- **Exact Scope of `kernel/btrfskm.sys`**: The repository includes a standalone Windows x64 read-only kernel FSD prototype that demonstrated **104%–105%** of same-VM NTFS cached hot-read throughput in a 4 vCPU / 8 GiB VM (4,832 MiB/s sequential hot read, 12,441 MiB/s 4-thread hot read, 285.6k IOPS 4K FastIo random read) and empirically verified that Windows Server 2025 `FltMgr` and `fsutil devdrv` can classify `FileSystemName="Btrfs"` as a `Trusted DevDrive` (disabled by default, strictly opt-in). **Be clear**: this prototype accepts only single-device CRC32C volumes read-only (writes return `STATUS_MEDIA_WRITE_PROTECTED`), is not shipped in official Releases, **does not participate in the read/write path, and must not be portrayed as a Microsoft-supported production writable Btrfs Dev Drive**.

### 4. Protocol for a Fair Future Head-to-Head Benchmark

If a head-to-head benchmark between `btrfs-win` and `WinBtrfs` is published later, it should hold constant: identical hardware and media (reporting both raw-partition vs raw-partition and each project's natural deployment shape separately), identical checksum algorithms and compressibility payloads (high-entropy vs structured text), explicit `FlushFileBuffers` durability boundaries and cold/warm cache states, identical Windows Defender and filter-driver setups, repeated runs reporting P50/P99 plus CPU and memory (including kernel pool), and multi-device fault recovery plus alternating Linux read/write checks—never equating raw throughput with data safety.

---

## 8. Verification Rigor, Maturity & Community Signals

| Signal | `btrfs-win` | `WinBtrfs` |
| --- | --- | --- |
| **Project Age & Ecosystem Scale** | Created 2026-12-05, latest `v0.3.5` (2026-12-10), 54 baseline commits, 0 stars / 0 forks; early rapid-iteration stage without WinBtrfs's years of broad field exposure. | Created 2016-02-21, latest `v1.10` (2026-09-01), ~5,384 commits, 7,966 stars / 316 forks; multi-year release cadence (`v1.8.2` 2023-01 → `v1.9` 2024-03 → `v1.10` 2026-09). |
| **License Status** | No top-level `LICENSE` file exists as of `01bbaf0` (GitHub API reports no detected license). | **LGPL-3.0** (explicit repository metadata and license terms). |
| **Testing & Cross-Verification** | GitHub Actions CI (including Go race detector and minimum leaf-test guards) + black-box contract suite (3×3 `check -data` and 3-engine live-upgrade ring) + WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum` and real Linux kernel mount regressions (`send/receive v1/v2`, `squota`, `fs-verity`, multi-device RAID/RST, ADS/partitions). | Repository [`src/tests`](https://github.com/maharmstone/btrfs/tree/v1.10/src/tests) includes native Windows file-semantics tests (create/rename/delete, mmap, oplocks, ADS, EA, security, reparse, per-directory case sensitivity) and GitHub Actions `build.yml`; no public continuous Linux 6.18 differential report of matching scope was observed. |
| **Interpreting Community Issues Objectively** | Short history and minimal external user base mean few issues **cannot** be read as "more reliable than WinBtrfs." | Large real-world install base naturally surfaces edge-case reports (e.g. long-write hangs [#822](https://github.com/maharmstone/btrfs/issues/822), driver-policy load blocks [#833](https://github.com/maharmstone/btrfs/issues/833), invisible partitions [#836](https://github.com/maharmstone/btrfs/issues/836), BSOD reports [#835](https://github.com/maharmstone/btrfs/issues/835), delete hangs/crashes with `Zone.Identifier` [#841](https://github.com/maharmstone/btrfs/issues/841)); sampled issues show real-world edge challenges, not an overall failure rate. |

---

## 9. Summary

- **Choose `btrfs-win`** when you want a **modern Btrfs data-container workflow on Windows**: no disk repartitioning, no custom read/write kernel driver, native dynamic/differencing VHDX containers inheriting host BitLocker, Linux 6.18 format features (`RAID_STRIPE_TREE`, `squota`, `send/receive v2`, `fs-verity`, pure-Windows offline `check -repair`), three-language cross-verification, scriptable observability, and millisecond handle-preserving live upgrades.
- **Choose `WinBtrfs`** when you need **system-level native Windows volume integration and a mature decade-old ecosystem**: plug-and-play physical Btrfs partition discovery, File Explorer property sheets, online `scrub`/`balance` on mounted drives, full SID↔UID registry mappings, existing RAID5/6 array access, or experimental Btrfs OS boot exploration.
- **Shared Boundary**: For high-frequency tiny-file local build caches, **ReFS Dev Drive** remains the most direct native choice; whenever sharing Btrfs volumes across tools, verify feature flags, ADS stream encodings, and `send` protocol versions first.

---

## Evidence & Reference Index

- **`btrfs-win`**: [v0.3.5 Release](https://github.com/puxu-msft/btrfs-win/releases/tag/v0.3.5) · [README](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/README.md) · [BENCHMARK.md](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/BENCHMARK.md) · [Feature policy `features.go`](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/go/pkg/btrfs/features.go) · [RST `rst.go`](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/go/pkg/btrfs/rst.go) · [Quota `quota.go`](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/go/pkg/btrfs/quota.go#L218-L225) · [Send/receive `sendrecv.go`](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/go/pkg/btrfs/sendrecv.go) · [fs-verity `BtrfsFileSystem.Verity.cs`](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/csharp/src/BtrfsWin.Core/Btrfs/BtrfsFileSystem.Verity.cs) · [Web unmount enforcement `server.go`](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/go/pkg/webui/server.go#L233-L285) · [Read-only kernel prototype `kernel/btrfs_engine.c`](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/kernel/btrfs_engine.c#L303-L334) · [Contract suite](https://github.com/puxu-msft/btrfs-win/blob/01bbaf0d613a1b97f74fd9774a69037f0418780c/tests/contract/Run-ContractSuite.ps1)
- **`WinBtrfs` (`maharmstone/btrfs`)**: [v1.10 Release](https://github.com/maharmstone/btrfs/releases/tag/v1.10) · [README (v1.10)](https://github.com/maharmstone/btrfs/blob/v1.10/README.md) · [Default branch diff `v1.10...2eee38d`](https://github.com/maharmstone/btrfs/compare/v1.10...2eee38d5dd656daf19c64f04461edbadcae51d7d) · [Feature masks & mount checks `btrfs.c`](https://github.com/maharmstone/btrfs/blob/v1.10/src/btrfs.c#L4633-L4665) · [send v1 `send.cpp`](https://github.com/maharmstone/btrfs/blob/v1.10/src/shellext/send.cpp#L125-L135) · [recv v1 `recv.cpp`](https://github.com/maharmstone/btrfs/blob/v1.10/src/shellext/recv.cpp#L1160-L1174) · [`ChkdskEx` stub `ubtrfs.c`](https://github.com/maharmstone/btrfs/blob/v1.10/src/ubtrfs/ubtrfs.c#L233-L245) · [Native test suite `src/tests`](https://github.com/maharmstone/btrfs/tree/v1.10/src/tests) · [WinFsp 2.2](https://github.com/winfsp/winfsp/releases/tag/v2.2)
