**English** · [简体中文](vs-winbtrfs.zh.md) | [Overview](../README.md) · [User Guide](user-guide.md) · [Architecture](architecture.md) · **vs WinBtrfs** · [Benchmarks](../BENCHMARK.md)

# Two Approaches to Btrfs on Windows: An Objective Technical Comparison of `btrfs-win` and `WinBtrfs` (`maharmstone/btrfs`)

> **Baseline & Scope**: Compiled from source code, Release assets, and public repository records as of 2026-12-11, comparing [`puxu-msft/btrfs-win`](https://github.com/puxu-msft/btrfs-win) (latest published Release **`v0.3.5`** / `01bbaf0`, plus current **`main`** branch **`7f1cb93`**, unreleased) and [`maharmstone/btrfs`](https://github.com/maharmstone/btrfs) (WinBtrfs, latest Release `v1.10`, default branch `2eee38d`). Every capability added after `v0.3.5` (commits `5a77999..7f1cb93`) is explicitly marked **`main` (unreleased)** and is not included in `v0.3.5` prebuilt Release binaries; all benchmark figures in Section 7 remain the published `v0.3.5` bare-metal measurements. Unless explicitly noted, `btrfs-win` refers to the WinFsp 2.2 user-mode read/write engines in Go, C# NativeAOT, and Zig; `kernel/btrfskm.sys` is called out separately as a read-only kernel prototype. This report never invents head-to-head benchmark numbers, and every technical claim traces back to verifiable source code or automated test records.

---

## 1. Overview: Two Complementary Engineering Architectures

Running Btrfs on Windows today offers two distinct engineering paths:

- **`WinBtrfs` (`maharmstone/btrfs`)** is a decade-old native Windows kernel-mode filesystem driver (`btrfs.sys`) integrated directly with the Windows storage stack, Cache Manager, PnP device discovery, and File Explorer Shell property sheets. Its goal is to make physical Btrfs partitions behave like native NTFS volumes inside Windows.
- **`btrfs-win` (`puxu-msft/btrfs-win`)** is a multi-engine user-mode implementation (**Go 1.27.4**, **C# .NET 11 NativeAOT**, and **Zig 0.17.1**) built for modern workflows. It bridges into Windows through the mature, signed **WinFsp 2.2** driver while natively reading and writing dynamic/differencing `[MS-VHDX]` containers, raw MBR/GPT partitions, multi-device RAID arrays (including RAID5/6 on `main`), and Host-Managed SMR / Zoned Btrfs devices (`main`). It focuses on **eliminating custom read/write kernel code, covering modern Linux 6.x Btrfs features, supporting controlled handle-preserving live upgrades, and cross-verifying on-disk correctness across three independent languages**.

Rather than a simple "new replaces old" story, the two projects reflect different architectural trade-offs. Choosing well starts with understanding each project's real boundaries.

```mermaid
flowchart LR
    subgraph BW["btrfs-win (User-Mode Multi-Engine)"]
        direction TB
        App1["Windows Apps / Explorer"] --> WinFsp["Signed WinFsp 2.2 Kernel Driver"]
        WinFsp <--> Engine["User-Mode Engine: Go / C# / Zig\n(Handle-preserving live upgrade & online maint)"]
        Web["React + Caddy Local Control Plane\nREST API v1 / Metrics & Events"] -.manage.-> Engine
        Engine --> Store1["Native Dynamic/Diff VHDX (inherits host BitLocker)\nor Raw Partitions / RAID0-6 / Zoned HM-SMR"]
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
| Create portable, file-backup-friendly Btrfs data volumes on Windows inside dynamic/differencing VHDX containers while reusing host BitLocker | **`btrfs-win`** | Native `[MS-VHDX]` 1.0 support (parent chains, BAT write journaling, offline `vhdx resize` on `main`, and `vhdx compact`) without repartitioning physical disks. Copying a live mounted image is not a consistent snapshot, and differencing `.avhdx` files must be protected together with their parent chain. |
| Avoid installing a custom third-party kernel filesystem driver, limit kernel-policy/BSOD exposure, and automate mounts via CLI, `WinFsp.Launcher`, REST API, or Web UI | **`btrfs-win`** | Btrfs parsing, checksumming, compression, and COW transactions run entirely in user mode with zero custom read/write kernel code (WinFsp 2.2 installation is still required to mount). Includes atomic metrics, event logs, controlled handle-preserving live upgrades, and on `main` online `scrub`/`balance`/`discard` plus declarative `WinFsp.Launcher` manifests. |
| Interoperate with modern Linux 6.x volume formats (`RAID_STRIPE_TREE`, `squota`, `send/receive v2`, SHA-256 `fs-verity`, Zoned/HM-SMR on `main`) or run offline integrity repair purely on Windows | **`btrfs-win` (or Linux)** | WinBtrfs v1.10 rejects `RAID_STRIPE_TREE`, `SIMPLE_QUOTA`, and `INCOMPAT_ZONED` at mount time, supports only `send/receive v1`, lists full `fs-verity` as TODO, and leaves `ubtrfs.dll`'s `ChkdskEx` as a no-op stub. Note: physical HM-SMR hardware ZBC I/O and native Linux kernel Zoned mounts are still pending validation on `btrfs-win`'s roadmap. |
| Plug in a Linux physical disk and let Windows auto-discover Btrfs partitions via PnP, manage subvolumes/snapshots from Explorer property sheets, or run **online** device add/remove and **online** resize on mounted volumes | **`WinBtrfs`** | System-wide PnP physical-disk discovery, mature `shellbtrfs.dll` Explorer integration, online device add/remove and online resize on live mounts, native `fsutil` per-directory case sensitivity, a decade of field exposure, and an explicit LGPL-3.0 license. Test driver installation against your target Windows security policies before rollout. |
| Access an existing Btrfs parity RAID array (RAID5 / RAID6) | **Prefer Linux; `btrfs-win` (`main`) or `WinBtrfs` on Windows** | Both `btrfs-win` (`main`, unreleased; not in `v0.3.5` binaries) and `WinBtrfs` implement RAID5/6 read/write, degraded recovery, and scrub. Classic Btrfs RAID5/6 carries inherent write-hole / partial-stripe RMW power-loss caveats—keep verified backups, consider mirrored metadata (`raid1`/`raid1c3`), and test read-only first before production use. |
| Windows OS boot drive or high-frequency local build caches creating tens of thousands of tiny files | **Stay on NTFS / ReFS Dev Drive** | For dedicated research into booting Windows from Btrfs, see WinBtrfs + experimental Quibble. `btrfs-win` does not provide OS boot or a production writable Dev Drive, and tiny-file bursts are bounded by user-mode IPC overhead. |

---

## 3. Why Choose `btrfs-win`: Five Differentiating Strengths

### 1. User-Mode Fault Isolation + Native VHDX Containers & Host BitLocker Synergy

For many Windows developers and cross-platform users, repartitioning a physical drive or loading a custom third-party kernel filesystem driver on a managed workstation is a major operational and compliance barrier. `btrfs-win` keeps the entire Btrfs engine (B-tree parsing, checksums, transparent compression, COW transactions) inside a user-mode process and relies solely on the long-established, signed **WinFsp 2.2** driver to bridge into the Windows I/O Manager. Engine faults stay scoped to the user-mode process and mount instance rather than crashing the host kernel directly (though user-mode isolation cannot promise absolute zero-BSOD guarantees or prevent data loss for unflushed writes on power loss).

Equally practical for daily Windows workflows is native **`[MS-VHDX]` 1.0** support across all three engines: a single `mkfs -vhdx` command creates a dynamically expanding `.vhdx` or differencing `.avhdx` directly on an existing NTFS/BitLocker volume without Hyper-V Manager or Disk Management, complete with optional BAT write journaling, offline `vhdx resize` (`main`) chained cleanly with Btrfs `resize`, and offline `vhdx compact` physical shrinkage. Storing container files on a BitLocker-encrypted host drive naturally inherits host-level encryption at rest (note: this is host-layer encryption at rest rather than native Btrfs encryption, and does not protect plaintext access on an unlocked host or files copied onto unencrypted media).

### 2. Modern Linux 6.x Format Coverage + Pure-Windows Offline Check & Repair

Recent Linux 6.x kernels introduced and standardized several key Btrfs features that existing Windows solutions have not yet adopted. `btrfs-win` implements them natively across its user-mode engines:

- **`RAID_STRIPE_TREE`**: Supports Linux 6.18 headerless `RAID_STRIPE_KEY` layouts (with read-only compatibility and write protection for early experimental 8-byte header layouts);
- **Simple Quota (`squota`)**: Tracks `0/<subvolume>` usage and enforces configured limits;
- **`send` / `receive` v1 and v2**: Supports full streams, incremental streams, clone commands, and compressed `ENCODED_WRITE` (explicitly rejecting encrypted `ENCODED_WRITE` per specification);
- **`fs-verity`**: Generates SHA-256 + 4 KiB Merkle trees on regular files, locks them read-only, measures digests, and verifies reads, cross-checked against Linux layout tests;
- **Host-Managed SMR / Zoned Btrfs (`INCOMPAT_ZONED`, `main`)**: Implements dual-zone circular superblock logs, 1:1 `zone_size` block groups, independent 2-zone `METADATA|DUP`, strict `alloc_offset == wp` sequential writes, empty-block-group `ResetZone` reclamation, a strict virtual HM-SMR test backend (`mkfs -zoned-emu`, `inspect -zones`), and a Windows `IOCTL_SCSI_PASS_THROUGH_DIRECT` ZBC passthrough layer (real physical HM-SMR hardware I/O and native Linux kernel Zoned mount validation remain roadmap items);
- **Full RAID5/6 + Compressed Inline Extents + Emergency `rescue zero-log` (`main`)**: Adds a dedicated layered `raid56` module (GF(2^8) `0x11D`, 64-bit SWAR P/Q, single/dual recovery, full-stripe rotation + RMW, online/offline parity scrub), automatic compressed inline extent writes when `-compress` shrinks small files inside `sectorsize`/`maxInlineSize`, and an offline double-confirmed `rescue zero-log` tool while keeping normal mounts strictly read-only on non-empty `log_root`;
- **Pure-Windows offline `check [-repair] -data`**: Verifies superblock mirrors, chunk/device accounting, all B-trees and physical replicas, extents and block groups, the free space tree, checksum coverage and data sectors (including RAID5/6 parity and Zoned write-pointer invariants on `main`), and all subvolume filesystem trees—performing bounded, deterministic in-place repair directly on Windows (always back up and unmount before repairing).

### 3. Controlled Handle-Preserving Live Upgrades & Cross-Language Engine Switching

User-mode execution unlocks a capability unavailable to conventional kernel drivers. Using a custom WinFsp `OVERLAPPED` request dispatcher, the `upgrade` command prewarms a standby process, briefly drains in-flight requests, duplicates the kernel `VolumeHandle` and `MountHandle` into the standby process, transfers all engine-tracked open handle state over a named pipe, and rolls back automatically to the active process if takeover fails.

This lets you upgrade the engine binary, retune runtime parameters (`-profile`, `-post-sb-sync`, `-compress`, `-uid`/`-gid`/`-uid-map` on `main`, cache sizes), or even **hand off a live drive letter seamlessly among Go, C# NativeAOT, and Zig** without unmounting the volume or closing open application file handles. In `v0.3.5` bare-metal measurements holding 1 active application handle while transferring 2,007 engine-tracked handle entries, same-engine I/O pause measured **13.12–19.63 ms**; a closed three-engine ring (`csharp -> go -> zig -> csharp`) holding 3 active application handles paused for **10.23–21.80 ms** per hop, with automatic rollback verified via `-simulate-fail`.

### 4. Three Independent Language Engines Cross-Checked Against Real Linux 6.18

The hardest risk in filesystem engineering is silent format corruption. Instead of relying on a single implementation testing itself, `btrfs-win` maintains three independent engines in **Go 1.27.4**, **C# .NET 11 NativeAOT**, and **Zig 0.17.1** sharing a strict on-disk and CLI contract, each with a clear strength profile:

| Engine (`v0.3.5` `windows-amd64`) | Binary Size | Standout Strengths | Typical Preference |
| --- | ---: | --- | --- |
| **Go** (`btrfs-win-go.exe`) | 10.17 MiB | Zero-CGO builds, fastest unbuffered direct reads (895.8–914.8 MiB/s), highest 4-thread concurrent writes (520.2 MiB/s), built-in REST API control plane | Default all-rounder balancing direct-read throughput and Web management |
| **C# NativeAOT** (`btrfs-win-csharp.exe`) | 9.33 MiB | Fastest Zstd sync writes (1,081.3 MiB/s), fastest small-file creation & case-insensitive `Stat`, shortest same-engine live-upgrade pause (13.12 ms), lowest idle private memory (7.2 MiB), built-in REST API control plane | Heavy Zstd-compressed writes, low idle private memory, or .NET tooling preference |
| **Zig** (`btrfs-win-zig.exe`) | **4.20 MiB** | Smallest standalone binary (`arm64` is 3.45 MiB), lowest idle/peak/post-stress working set (11.4 / 303.1 / 235.7 MiB), fastest incompressible sync writes (503.0 MiB/s), zero concurrent metadata slow rounds (P99 19.57 ms) | Ultra-compact distribution, minimal working set, and tightest tail latency |

Acceptance runs verify every engine's images in a **3×3 cross-engine `check -data` matrix** and validate outputs externally with **WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum`** plus real Linux kernel mounts. To be candid, sharing specifications and test suites catches single-engine coding errors effectively, but cannot completely eliminate the risk of a shared spec misreading across all three implementations, nor does it substitute for years of broad field exposure.

### 5. Explicit Two-Layer Durability, Online Maintenance, Observability & Modern Control Plane

`btrfs-win` cleanly separates durability into two orthogonal controls: at the Btrfs transaction layer, `-post-sb-sync always|on-flush` (defaulting to strict `always`) governs the post-superblock flush barrier; at the VHDX container layer, `-vhdx-log` (off by default on `mount`, on by default during `vhdx compact`) enables `[MS-VHDX]` circular-log journaling on BAT block allocations. Paired with atomic `metrics.json` snapshots, throttled JSONL operational event logs, declarative `WinFsp.Launcher` service manifests (`main`), online `scrub`/`balance`/`discard` routing (`main`), and the Go/C# REST API v1 + React 19 + Caddy local Web UI, operational troubleshooting and automation are far more transparent than manual registry edits or GUI dialogs (note: Caddy binds to local loopback by default and is not a public multi-tenant service).

---

## 4. Giving Credit Where Due: `WinBtrfs`'s Mature Strengths

Any credible comparison must acknowledge why `maharmstone/btrfs` remains the most widely used open-source Btrfs driver on Windows. Even after `btrfs-win`'s recent `main` additions, `WinBtrfs` (`v1.10`) still holds substantial, hard-earned advantages in several areas:

1. **A Decade of Community Maturity, Clear License & Broad Architecture Support**: Created in 2016 with roughly 7,966 stars, 316 forks, and over 5,300 commits under an explicit **LGPL-3.0** license, official releases span `x86 / amd64 / arm / aarch64` with debug symbols and established Chocolatey, Scoop, and ReactOS packaging.
2. **Seamless Native Windows PnP Physical Volume Integration**: Running in kernel mode as `btrfs.sys`, WinBtrfs automatically discovers physical Btrfs partitions and partitionless volumes that Windows Disk Management ignores, integrating directly with the Windows Cache Manager and Fast I/O without manual mount commands or manifest registration per disk.
3. **Mature Desktop Shell Integration & Experimental OS Boot**: Ships `shellbtrfs.dll` for File Explorer context menus and property sheets (subvolumes, snapshots, reflinks, space usage, scrub/balance), integrates `ubtrfs.dll` with Windows formatting, and pairs with the author's experimental UEFI bootloader [Quibble](https://github.com/maharmstone/quibble) for users exploring Windows boot from Btrfs.
4. **Online Device Add/Remove, Online Resize & Resuming Linux Balances on Live Mounts**: While `btrfs-win` (`main`) now supports online `scrub`, `balance`, and `discard` on live mounts, WinBtrfs additionally performs **online member device add/remove and online volume resize** while mounted (and resumes a balance started under Linux), whereas `btrfs-win` currently performs `device add/remove` and `resize` offline.
5. **Native Kernel NT File-Semantics Integration**: Provides native kernel handling of Windows 10 `FileCaseSensitiveInformation` (so `fsutil file queryCaseSensitiveInfo/setCaseSensitiveInfo` works directly on drive letters, whereas WinFsp 2.2 currently does not forward information class 71), oplocks, `setgid`, LXSS permission passthrough, and registry `Mappings`/`GroupMappings`, backed by native NT API tests in `src/tests`.

---

## 5. Deep Comparison Matrix

### 5.1 Architecture, Deployment & Windows Ecosystem Integration

| Dimension | `btrfs-win` (`v0.3.5` Release + `main` `7f1cb93` unreleased) | `WinBtrfs` (`v1.10` / `2eee38d`) |
| --- | --- | --- |
| **Execution Model** | Standalone user-mode binaries (Go / C# NativeAOT / Zig) bridged via **WinFsp 2.2**; all three engines are interchangeable on the same volume. | Native Windows kernel FSD (`btrfs.sys`) directly connected to volume devices, Cache Manager, Fast I/O, and PnP. |
| **Driver Install & Security Policy** | **No custom kernel driver** on the read/write path, but **requires installing WinFsp 2.2** (which includes WinFsp's signed kernel driver). Portable binaries/images do not mean zero-admin setup. | Official releases ship signed INF kernel drivers; whether loading succeeds still depends on host Secure Boot, Windows Driver Policy, HVCI/Memory Integrity, and enterprise controls (some Win11 Code Integrity rejections have been reported on `v1.10`, e.g. [#833](https://github.com/maharmstone/btrfs/issues/833), though this does not mean all Win11 systems fail). |
| **Fault Isolation** | Engine crashes normally stay confined to the user-mode process and mount point (unflushed data can still be lost; absolute zero-BSOD is never promised). | Kernel-mode defects can trigger host BSODs or system hangs (see recent issue examples in Section 8). |
| **Physical Disks & OS Boot** | Supports raw devices/images, MBR/GPT partition slicing (`-part`), Windows SCSI ZBC passthrough (`main`), and multi-device discovery by FSID (`-scan-dir`); **no native PnP auto-enumeration and no Windows OS boot**. | Natively discovers physical Btrfs partitions and partitionless volumes via PnP (as of `v1.10`, RAID is no longer offered on removable media; Linux MD RAID underneath requires WinMD). Experimental OS boot via Quibble. |
| **VHDX Containers** | **Native `[MS-VHDX]` 1.0**: direct creation/mounting of dynamic `.vhdx` and differencing `.avhdx`, parent-chain resolution, BAT log replay/write journaling, offline `vhdx resize` (`main`), and offline `vhdx compact`. | Can mount Btrfs inside a Windows-attached virtual disk externally, but includes **no built-in** VHDX container creation, parent-chain handling, BAT journaling, resize, or compaction CLI. |
| **Management, Service Launch & Desktop Integration** | Unified CLI + Go/C# REST API v1 + React 19 + Caddy local Web UI + atomic JSON metrics/JSONL events + (`main`) declarative v1 JSON manifests for `WinFsp.Launcher` (`launcher validate\|export-reg\|register\|unregister\|status\|run`). **No Explorer context menu or `.vhdx` shell association.** | Explorer Shell extension (`shellbtrfs.dll`) with property sheets & context menus + global/per-volume registry settings; selected actions can be triggered via `rundll32` (README notes it cannot return error codes). |
| **Live Upgrade / Engine Handoff** | **Supported**: controlled handle-preserving same-engine upgrade and cross-engine handoff (10–22 ms pause in `v0.3.5`, automatic rollback on failure). | No equivalent handle-preserving live driver handoff; driver updates follow standard kernel driver upgrade procedures. |
| **ACL / SID / POSIX Ownership** | Opt-in `-acl` persists `security.NTACL` (default off); (`main`) opt-in, **registry-free** config-driven `-uid`/`-gid`/`-uid-map` (JSON/TOML v1) bidirectional Windows SID ↔ Linux UID/GID mapping (preserves `-acl` precedence and corrupt-NTACL fail-closed behavior). | Native `security.NTACL`, Windows Registry `Mappings`/`GroupMappings` for SID↔UID/GID translation, `setgid`, and LXSS permission passthrough. |
| **ADS / Case Sensitivity / Reparse Points** | ADS enabled by default via `user.ads.<stream>`, plus (`main`) opt-in WinBtrfs-compatible `-ads-layout winbtrfs` (`user.<stream>`, reserved keys protected, NT EA in `user.EA`) and offline `ads inspect\|migrate`. Mount-wide `-case-sensitive` plus (`main`) WinBtrfs-compatible per-directory `user.casesensitive="1"` via `case-sensitive` CLI / control pipe / custom IOCTLs (`fsutil` returns Error 144 because WinFsp 2.2 does not dispatch NT info class 71). Symlinks, junctions, EA, and `user.DOSATTRIB`. | ADS stored as `user.<stream>` (e.g. `user.Zone.Identifier`); native kernel Windows 10 **per-directory** `FileCaseSensitiveInformation` (`fsutil` compatible), oplocks, symlinks, other reparse points, and NT EA. |

### 5.2 On-Disk Format, Linux 6.x Features & Maintenance

> Note: "Supported" means verified source implementation and CLI/API entry points exist—not an unlimited claim covering every obscure Linux layout or future extension. Items tagged **`(main)`** are on `main` (`7f1cb93`, unreleased) and not in `v0.3.5` Release binaries.

| Btrfs Feature / Maintenance | `btrfs-win` (User-Mode Engines) | `WinBtrfs` (`v1.10`) |
| --- | --- | --- |
| **Checksum Algorithms** | CRC32C / XXHASH64 / SHA-256 / BLAKE2b-256 (excluding `NODATASUM` files) | Same 4 algorithms |
| **Transparent Compression** | zlib / LZO / Zstd with 4 KiB entropy micro-probe (100% skip rate on high-entropy incompressible data) + **`(main)` compressed inline extent writes** (`zstd`/`zlib`/`lzo`, strictly smaller within `sectorsize`/`maxInlineSize`) | zlib / LZO / Zstd (`v1.10` added writing compressed inline extents) |
| **Subvolumes, Snapshots & Reflink** | RW/RO snapshots, default subvolume management, shared-extent cloning, and Windows duplicate-extents ioctl path | Full subvolume/snapshot/reflink support and Explorer workflows (`v1.10` fixed snapshot writes and 32-bit duplicate extents) |
| **Basic & Mirrored RAID + Multi-Device Lifecycle** | Format, read/write, mirror self-healing, balance conversions; **`(main)`** adds `-degraded` (RO default) / `-degraded-rw` (only when all chunks meet redundancy), plus **offline** `resize`, `vhdx resize`, `device add`, and `device remove` (incl. `device remove missing`). **Online device add/remove & online resize remain roadmap items.** | Full support plus degraded mounts, **online** device add/remove, and **online** volume resize on mounted volumes |
| **Parity RAID5 / RAID6** | **`(main)` Full read/write, degraded recovery, balance, device add/remove, resize, discard, `check -data`, and online/offline `scrub -repair`** (GF(2^8) `0x11D`, 64-bit SWAR P/Q, full-stripe rotation + RMW; fail-closed mutually exclusive with `RAID_STRIPE_TREE` and `zoned`; classic Btrfs write-hole caveats apply). *Not supported in `v0.3.5` Release binaries.* | **Read/write and scrub implemented** (standard Btrfs parity RAID write-hole caveats still apply) |
| **`RAID_STRIPE_TREE`** | **Supported** (Linux 6.18 headerless `RAID_STRIPE_KEY`; early 8-byte header layout read-compatible with write restriction; applies to eligible data-only stripes; mutually exclusive with RAID5/6) | **Rejected at mount** (constant defined in `btrfs.h` but omitted from `INCOMPAT_SUPPORTED`) |
| **`free-space-tree v2`, `block-group-tree`, `no-holes`, `skinny-metadata`, `metadata_uuid`** | Full read/write support with test coverage alongside classic layouts | Full support (`block-group-tree` since `v1.9`, free-space bitmap writes added in `v1.10`) |
| **Quotas (qgroup / `squota`)** | **Simple Quota (`squota`)** `0/<subvolume>` accounting and limits; **no** legacy hierarchical qgroups (Go explicitly rejects `QuotaEnable(false)`) | **Not supported** (listed as TODO in README; volumes with `SIMPLE_QUOTA` are rejected at mount) |
| **`send` / `receive`** | **v1 and v2** (full/incremental/clone/compressed `ENCODED_WRITE`; encrypted `ENCODED_WRITE` explicitly rejected) | **v1 only** (`send.cpp` hardcodes version 1; `recv.cpp` rejects versions > 1) |
| **`fs-verity`** | **Supported for regular files** (SHA-256 + 4 KiB Merkle tree enable, read-only lock, measure, and read verification) | Accepts `COMPAT_RO_VERITY` without immediate mount rejection, but README still lists full `fs-verity` as TODO with no full Merkle tree enable/verify implementation found |
| **Online `scrub` / `balance` / `discard`** | **`(main)` Online on live mounts** across Go/C#/Zig via control pipe (`MAINT_START`/`MAINT_STATUS`/`MAINT_CANCEL`), CLI (`-mount`/`-control-pipe`/`-status`/`-cancel`/`-async`), WinFsp `cbControl` (`FSCTL_BTRFS_*`, `FSCTL_FILE_LEVEL_TRIM`, WinFsp-forwardable `IOCTL_BTRFS_*`, fail-closed on RO mounts/handles), and Web UI auto-routing with live progress & cancel (offline CLI also retained). *`v0.3.5` binaries only ran `mount -discard` online and required unmounting for `scrub`/`balance`/`discard`.* | **Online execution on mounted volumes** for `scrub`, `balance` (including resuming a Linux-initiated balance), and TRIM/discard via Shell and FSCTL paths |
| **Formatting & Offline Check/Repair** | Native `mkfs` + **pure-Windows offline deep `check [-repair] -data`** (structural, reference, data/parity checksum, and Zoned WP verification with bounded in-place repair; not a replacement for every forensic tool in `btrfs-progs`) | `mkbtrfs.exe` / `ubtrfs.dll`, but `ubtrfs.dll`'s **`ChkdskEx` is an empty stub** that performs no on-disk repair even when returning success; offline repair requires Linux |
| **Non-Empty Linux Tree Log** | **Conservative mount default**: normal `Open`/`mount` preserves the log intact and forces read-only protection. **`(main)`** adds high-risk offline `rescue zero-log` requiring double confirmation (`-confirm` + `-i-understand-data-loss`, supports `-dry-run`, multi-device, and corrupt `log_root`). | `mount_vol` includes a branch zeroing a non-empty in-memory `log_root`; README lists full transaction log replay as TODO |
| **Host-Managed SMR / Zoned Btrfs (`INCOMPAT_ZONED`)** | **`(main)` Implemented**: dual-zone circular SB logs, 1:1 `zone_size` block groups, independent 2-zone `METADATA|DUP`, strict `alloc_offset == wp`, `ResetZone` reclaim, virtual strict HM-SMR (`mkfs -zoned-emu`, `inspect -zones`), and Windows SCSI ZBC passthrough (`IOCTL_SCSI_PASS_THROUGH_DIRECT`). Verified via 3-engine unit tests, WinFsp 3×3 `check -data` (9/9), and WSL2 Linux 6.18 hybrid `btrfs --param zone-size=16M check` (3/3 0 errors); **physical HM-SMR hardware I/O & native Linux kernel Zoned mount remain roadmap items**. *Not in `v0.3.5`.* | **Not supported** (`INCOMPAT_ZONED` not in `v1.10` `INCOMPAT_SUPPORTED`) |
| **`extent-tree-v2`** | Not implemented; unknown `incompat` rejected, unknown `compat_ro` normally forced read-only | Not in `v1.10` `INCOMPAT_SUPPORTED`; likewise rejects unknown `incompat` and forces read-only on unknown `compat_ro` |

---

## 6. Dual-Driver Interoperability & Migration Caveats

If the same Btrfs volume or backup stream must move between `btrfs-win`, `WinBtrfs`, and Linux, keep four boundaries in mind:

1. **NTFS Alternate Data Stream (ADS) Encodings**: `btrfs-win` defaults to `user.ads.<stream>` (keeping Linux `user.*` namespaces separate), whereas WinBtrfs uses `user.<stream>` (for example `user.Zone.Identifier`). On `main`, pass `-ads-layout winbtrfs` when sharing a volume with WinBtrfs—it stores ADS under `user.<stream>`, keeps NT EAs packed in `user.EA`, and strictly protects WinBtrfs's four reserved keys (`user.DOSATTRIB`, `user.EA`, `user.reparse`, `user.casesensitive`). Existing volumes can be audited and converted offline with `ads inspect` and `ads migrate -to winbtrfs|default [-dry-run] [-conflict error|skip|overwrite]` (read-only snapshots are skipped automatically). On `v0.3.5` Release binaries, ADS encodings remain non-interchangeable.
2. **Feature-Bit Compatibility**: If a shared volume must remain mountable by WinBtrfs `v1.10`, **do not enable `RAID_STRIPE_TREE`, `squota`, or `INCOMPAT_ZONED`** during formatting or maintenance. Conversely, `btrfs-win` `main` now supports **RAID5/6** (mutually exclusive with `RAID_STRIPE_TREE` and `zoned`), whereas `v0.3.5` Release binaries reject `RAID56`.
3. **Force Protocol v1 for `send` / `receive` Interop**: When exchanging full or incremental snapshot streams with WinBtrfs, pass `-proto 1` to `btrfs-win send` instead of sending v2 compressed streams.
4. **Windows Extended Metadata & Ownership Mappings**: `btrfs-win` reads/writes `user.DOSATTRIB`, optionally persists `security.NTACL` (`-acl`), and on `main` supports WinBtrfs-compatible `user.casesensitive="1"` plus registry-free config-driven `-uid-map` files. Because WinBtrfs stores SID↔UID/GID mappings in Windows Registry (`Mappings`/`GroupMappings`) rather than a portable config file, replicate equivalent mappings explicitly if switching drivers, and do not assume lossless three-way preservation of every NT ACL inheritance flag or obscure reparse point across `btrfs-win`, WinBtrfs, and Linux.

---

## 7. Performance Characteristics, Verifiable Measurements & Honest Boundaries

### 1. Boundary First: Harness Ready on `main`, No Published Head-to-Head Numbers Yet

As of 2026-12-11, **there are still no published same-hardware, same-storage, same-checksum, same-durability head-to-head win/loss numbers comparing `btrfs-win` against `WinBtrfs`** (the new comparison harness on `main` awaits execution on an elevated Windows host with `WinBtrfs` installed). Accordingly, this report **does not claim `btrfs-win` is faster than WinBtrfs, nor that WinBtrfs is universally faster**. Architecturally:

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

### 4. Reproducible Head-to-Head Comparison Suite (`tests/benchmarks/Run-WinBtrfsComparison.ps1`, `main`)

The `main` branch now ships a self-contained PowerShell comparison harness (`tests/benchmarks/Run-WinBtrfsComparison.ps1`, backed by `WinBtrfsComparison.psm1` and unit-tested by `Test-WinBtrfsComparison.ps1`) designed to measure `btrfs-win` (Go, C# NativeAOT, Zig) and `WinBtrfs` (`btrfs.sys`) fairly on the same Windows host. **No same-host win/loss results have been published yet**; this suite will be run on an elevated Windows machine with `WinBtrfs` installed and backfilled into this section once measured.

Key fairness and safety rules enforced by the script:
- **Two strictly separated comparison modes (never averaged together)**: `raw-partition` (WinBtrfs native GPT partition mount vs `btrfs-win -part` raw partition mount on identical storage) and `best-fit` (`btrfs-win` native dynamic VHDX container vs WinBtrfs native partition mount).
- **Safe dry inspection & rendering**: Supports read-only `-PreflightOnly` (environment readiness check), `-DryRun` (prints the full planned matrix without touching disks), `-RenderOnly -JsonIn ... -MarkdownOut ... -Language zh|en|both` (regenerates Markdown tables from saved JSON), and optional `-IncludeLinuxSafetyCheck` (WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum`).
- **Strict security-policy guardrails**: Never downloads or installs third-party kernel drivers automatically, and **never modifies Windows Defender exclusions by default** (an optional `-ExcludeBenchmarkDriveFromDefender` switch is explicit opt-in, requires Administrator elevation, preserves pre-existing exclusions, and verifies cleanup in `finally`).
- **Consistent measurement methodology**: Binary `MiB/s` (`2^20 B/s`), precomputed SHA-256 digests outside timed regions, Win32 `ReadFile`-isolated cached/direct read timers, explicit `FlushFileBuffers` durability boundaries (`-PostSbSync always|on-flush`), repeated `-Iterations` (default `3`), and configurable `-Checksum crc32c|blake2` and `-CompressModes none,zstd`.

```powershell
# Read-only readiness check (makes no disk or policy changes)
.\tests\benchmarks\Run-WinBtrfsComparison.ps1 -PreflightOnly

# Print planned matrix without writing to disks
.\tests\benchmarks\Run-WinBtrfsComparison.ps1 -DryRun -Checksum blake2 -CompressModes none,zstd -Iterations 3

# Elevated full run (on a host with WinBtrfs installed) + Markdown export
.\tests\benchmarks\Run-WinBtrfsComparison.ps1 -Modes raw-partition,best-fit -Targets winbtrfs,go,csharp,zig `
    -Checksum blake2 -CompressModes none,zstd -Iterations 3 -IncludeLinuxSafetyCheck `
    -JsonOut .\winbtrfs_cmp.json -MarkdownOut .\winbtrfs_cmp.md -Language both
```

---

## 8. Verification Rigor, Maturity & Community Signals

| Signal | `btrfs-win` | `WinBtrfs` |
| --- | --- | --- |
| **Project Age & Ecosystem Scale** | Created 2026-12-05, latest published Release `v0.3.5` (2026-12-10, 54 baseline commits) plus current `main` (`7f1cb93`, unreleased, 9 subsequent feature/docs commits), 0 stars / 0 forks; early rapid-iteration stage without WinBtrfs's years of broad field exposure. | Created 2016-02-21, latest `v1.10` (2026-09-01), ~5,384 commits, 7,966 stars / 316 forks; multi-year release cadence (`v1.8.2` 2023-01 → `v1.9` 2024-03 → `v1.10` 2026-09). |
| **License Status** | No top-level `LICENSE` file exists as of `7f1cb93` (GitHub API reports no detected license). | **LGPL-3.0** (explicit repository metadata and license terms). |
| **Testing & Cross-Verification** | GitHub Actions CI (including Go race detector and minimum leaf-test guards) + black-box contract suite (3×3 `check -data` and 3-engine live-upgrade ring) + WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum` and real Linux kernel mount regressions (covering `send/receive v1/v2`, `squota`, `fs-verity`, multi-device RAID0–6/RST, ADS/partitions, compressed inline extents, `rescue zero-log`, and hybrid Zoned `btrfs --param zone-size=16M check`). Physical HM-SMR hardware ZBC I/O and native Linux kernel Zoned mounts remain pending validation on the roadmap. | Repository [`src/tests`](https://github.com/maharmstone/btrfs/tree/v1.10/src/tests) includes native Windows file-semantics tests (create/rename/delete, mmap, oplocks, ADS, EA, security, reparse, per-directory case sensitivity) and GitHub Actions `build.yml`; no public continuous Linux 6.18 differential report of matching scope was observed. |
| **Interpreting Community Issues Objectively** | Short history and minimal external user base mean few issues **cannot** be read as "more reliable than WinBtrfs." | Large real-world install base naturally surfaces edge-case reports (e.g. long-write hangs [#822](https://github.com/maharmstone/btrfs/issues/822), driver-policy load blocks [#833](https://github.com/maharmstone/btrfs/issues/833), invisible partitions [#836](https://github.com/maharmstone/btrfs/issues/836), BSOD reports [#835](https://github.com/maharmstone/btrfs/issues/835), delete hangs/crashes with `Zone.Identifier` [#841](https://github.com/maharmstone/btrfs/issues/841)); sampled issues show real-world edge challenges, not an overall failure rate. |

---

## 9. Summary

- **Choose `btrfs-win`** when you want a **modern, user-mode Btrfs data-container and automation workflow on Windows**: no disk repartitioning, no custom read/write kernel driver, native dynamic/differencing VHDX containers inheriting host BitLocker, Linux 6.18 format features (`RAID_STRIPE_TREE`, `squota`, `send/receive v2`, `fs-verity`, pure-Windows offline `check -repair`, plus on `main` full RAID5/6, Zoned/HM-SMR, online `scrub`/`balance`/`discard`, WinBtrfs-compatible ADS layout, registry-free `-uid-map`, and `WinFsp.Launcher`), three-language cross-verification, scriptable observability, and millisecond handle-preserving live upgrades.
- **Choose `WinBtrfs`** when you need **system-level native Windows volume integration and a decade-tested LGPL-3.0 ecosystem**: plug-and-play physical Btrfs partition discovery via PnP, File Explorer `shellbtrfs.dll` property sheets and context menus, **online** device add/remove and **online** resize on mounted drives, native `fsutil` directory case sensitivity and oplocks, or experimental Btrfs OS boot exploration via Quibble.
- **Shared Boundary**: For high-frequency tiny-file local build caches, **ReFS Dev Drive** remains the most direct native choice; whenever sharing Btrfs volumes across tools, verify feature flags, ADS layout (`-ads-layout winbtrfs` on `main`), SID↔UID mappings, and `send` protocol versions (`-proto 1`) first.

---

## Evidence & Reference Index

- **`btrfs-win`**: [v0.3.5 Release](https://github.com/puxu-msft/btrfs-win/releases/tag/v0.3.5) · [README](../README.md) · [BENCHMARK.md](../BENCHMARK.md) · Feature masks [`go/pkg/btrfs/constants.go`](../go/pkg/btrfs/constants.go) · Online maintenance [`go/pkg/btrfs/maintenance.go`](../go/pkg/btrfs/maintenance.go), [`go/pkg/winfsp/winbtrfs_ioctl.go`](../go/pkg/winfsp/winbtrfs_ioctl.go), [`go/pkg/webui/handlers.go`](../go/pkg/webui/handlers.go) · Multi-device lifecycle [`go/pkg/btrfs/lifecycle.go`](../go/pkg/btrfs/lifecycle.go), [`go/pkg/vhdx/resize.go`](../go/pkg/vhdx/resize.go) · ADS & Launcher [`go/pkg/btrfs/ads.go`](../go/pkg/btrfs/ads.go), [`go/pkg/launcher/manifest.go`](../go/pkg/launcher/manifest.go) · SID/UID map & dir case sensitivity [`go/pkg/winfsp/uid_map.go`](../go/pkg/winfsp/uid_map.go), [`go/pkg/btrfs/case_sensitive.go`](../go/pkg/btrfs/case_sensitive.go) · Inline compression & rescue [`go/pkg/btrfs/write.go`](../go/pkg/btrfs/write.go), [`go/pkg/btrfs/rescue.go`](../go/pkg/btrfs/rescue.go) · RAID5/6 [`go/pkg/btrfs/raid56.go`](../go/pkg/btrfs/raid56.go) · Zoned & SCSI ZBC [`go/pkg/btrfs/zoned.go`](../go/pkg/btrfs/zoned.go), [`go/pkg/blockdev/zbc_codec.go`](../go/pkg/blockdev/zbc_codec.go) · Comparison suite [`tests/benchmarks/Run-WinBtrfsComparison.ps1`](../tests/benchmarks/Run-WinBtrfsComparison.ps1) · Read-only kernel prototype [`kernel/btrfs_engine.c`](../kernel/btrfs_engine.c) · Contract suite [`tests/contract/Run-ContractSuite.ps1`](../tests/contract/Run-ContractSuite.ps1)
- **`WinBtrfs` (`maharmstone/btrfs`)**: [v1.10 Release](https://github.com/maharmstone/btrfs/releases/tag/v1.10) · [README (v1.10)](https://github.com/maharmstone/btrfs/blob/v1.10/README.md) · [Default branch diff `v1.10...2eee38d`](https://github.com/maharmstone/btrfs/compare/v1.10...2eee38d5dd656daf19c64f04461edbadcae51d7d) · [Feature masks & mount checks `btrfs.c`](https://github.com/maharmstone/btrfs/blob/v1.10/src/btrfs.c#L4633-L4665) · [send v1 `send.cpp`](https://github.com/maharmstone/btrfs/blob/v1.10/src/shellext/send.cpp#L125-L135) · [recv v1 `recv.cpp`](https://github.com/maharmstone/btrfs/blob/v1.10/src/shellext/recv.cpp#L1160-L1174) · [`ChkdskEx` stub `ubtrfs.c`](https://github.com/maharmstone/btrfs/blob/v1.10/src/ubtrfs/ubtrfs.c#L233-L245) · [Native test suite `src/tests`](https://github.com/maharmstone/btrfs/tree/v1.10/src/tests) · [WinFsp 2.2](https://github.com/winfsp/winfsp/releases/tag/v2.2)
