**English** · [简体中文](architecture.zh.md) | [Overview](../README.md) · [User Guide](user-guide.md) · **Architecture** · [vs WinBtrfs](vs-winbtrfs.md) · [Benchmarks](../BENCHMARK.md)

# btrfs-win Architecture & Verification

This document explains how `btrfs-win` is structured under the hood—its layered user-mode stack, how handle-preserving live upgrades transfer a mounted drive across processes and languages, how the three engines stay aligned across `oss` and `builtin` backends, how correctness is verified, and where the read-only kernel prototype (`kernel/btrfskm.sys`) fits.

---

## 1. Layered System Architecture

`btrfs-win` cleanly separates universal core engine mechanics from explicit deployment tuning (`-profile`, `-post-sb-sync`, `-vhdx-log`) and low-overhead observability (`-metrics-file`, `-event-log`).

```mermaid
flowchart TB
    App["Windows Apps & File Explorer"] --> WinFsp["Signed WinFsp 2.2 Kernel Driver"]
    WinFsp <--> Bridge["User-Mode WinFsp Bridge\n(Custom OVERLAPPED Dispatcher, Handle Table, DirCaseCache, ADS/EA/ACL)"]
    Bridge <--> Core["Btrfs Core Engine (Go / C# NativeAOT / Zig)\n(COW Tx, Sharded LRU Caches, Double-Buffered Writeback, SIMD Csum/Codecs)"]
    Core <--> Block["Block Device Abstraction\n([MS-VHDX] 1.0 + BAT Log, MBR/GPT Slicer, Raw Device, Multi-Device Set)"]
    Control["Local Control Plane\n(Go/C# REST API v1 + React 19 behind Loopback Caddy)"] -.leases & jobs.-> Bridge
    Control -.offline ops.-> Core
    Core -.atomic JSON / JSONL.-> Obs["Observability\n(metrics.json & events.jsonl)"]
```

- **WinFsp 2.2 Bridge (`go/pkg/winfsp`, `csharp/.../WinFsp`, `zig/src/winfsp`)**: Translates NT file semantics into Btrfs operations—including NTFS Alternate Data Streams (`user.ads.<name>`), DOS attributes (`user.DOSATTRIB`), extended attributes (`user.*`), symlinks/junctions, optional `security.NTACL` (`-acl`), and bounded case-insensitive directory lookup caching (`DirStamp` validation via inode generation, sequence, size, and mtime).
- **Btrfs Core Engine (`go/pkg/btrfs`, `csharp/.../Btrfs`, `zig/src/btrfs`)**: Implements standard Linux 6.x Btrfs on-disk structures with copy-on-write transactions, sharded concurrent B-tree LRU and decompressed-extent caches, double-buffered writeback with high-watermark backpressure, and a strict acyclic lock hierarchy (`commitMu -> mu -> wbMu`) so background commits never deadlock concurrent readers or writeback buffering.
- **Block Device Layer (`blockdev` + `vhdx`)**: Abstracts single files, raw Windows devices, MBR/GPT partition slices (`-part`), multi-device `DeviceSet` members discovered explicitly or by FSID (`-scan-dir`), and native `[MS-VHDX]` 1.0 dynamic/differencing containers with optional BAT circular-log journaling and offline compaction.
- **Local Control Plane (`webui` + `web/`)**: Go and C# expose a shared `/api/v1/*` REST API with an atomic `VolumeLeaseManager` that enforces mutual exclusion between live mounts and offline mutating operations (`409 VOLUME_MOUNTED` / `409 VOLUME_BUSY`). The React 19 UI is distributed separately and reverse-proxied by Caddy on local loopback (`127.0.0.1:8080` → `127.0.0.1:8787`).

---

## 2. How Handle-Preserving Live Upgrade Works

Conventional user-mode filesystems rely on WinFsp's internal dispatcher thread pool, which stops the kernel volume (`FspFsctlStop0` / `FspFsctlStop`) on shutdown and breaks every open file handle. `btrfs-win` replaces that loop with a custom `OVERLAPPED` WinFsp request dispatcher so a live mount can be handed off cleanly to a new binary—even one written in a different language.

### ABI Gate & Fast Dispatch

At mount startup, the engine verifies that `sizeof(FSP_FILE_SYSTEM) == 792`, checks that the loaded WinFsp service version falls within the verified 2.x ABI range (`0x00020000 <= version < 0x00030000`), and resolves all required `winfsp` DLL exports. If any check fails (or `-no-live-upgrade` is passed), `mount` warns and falls back cleanly to the standard WinFsp dispatcher.

Inside the custom dispatcher loop, threads issue `OVERLAPPED` `DeviceIoControl` calls directly against the kernel `VolumeHandle`. For operations on immutable handle identities—`Read`, `Write`, and handle-based `FlushBuffers` (where `UserContext != 0 || UserContext2 != 0`)—the dispatcher invokes the filesystem operation directly without acquiring WinFsp's `OpGuardLock` (`FspFileSystemOpEnter`/`OpLeave`), relying on the Btrfs engine's own concurrency locks so disk flushes do not stall concurrent metadata renames. Volume-level `FlushBuffers` and metadata operations keep `OpEnter`/`OpLeave`.

### Handoff & Automatic Rollback Sequence

```mermaid
sequenceDiagram
    participant CLI as upgrade CLI
    participant Active as Active Process (Old PID)
    participant Standby as Standby Process (New PID)
    participant Kernel as WinFsp 2.2 Kernel Driver

    CLI->>Active: STATUS (control named pipe)
    CLI->>Standby: Spawn mount -takeover-pipe (prewarms DLL, SD, codecs)
    CLI->>Standby: PING & OVERRIDES (validated before freeze)
    CLI->>Active: HANDOFF (targetPid, takeoverPipe)
    Active->>Active: DuplicateHandle(VolumeHandle, MountHandle) -> Standby PID
    Active->>Active: Pause metrics snapshots & drain dispatcher via lookup probes (no STOP0)
    Note over Kernel: Client IRPs stay safely queued in FspIoq
    Active->>Active: Flush & close Btrfs/VHDX handles; export OpenHandleState table
    Active->>Standby: TAKEOVER (handles + config + duplicated kernel handles)
    Standby->>Standby: Open VHDX/Btrfs, attach kernel handles, import handle table, start dispatcher
    Standby->>Kernel: Resume OVERLAPPED transact loop
    Standby-->>Active: OK (newPid + sub-stage timings)
    Active->>Active: Detach without unmounting & exit
    Active-->>CLI: Handoff succeeded
```

Key safety invariants enforced across Go, C#, and Zig:

1. **Prewarming outside the freeze window**: The standby process loads `winfsp` DLLs, builds default security descriptors, initializes callback tables, and warms JSON codecs before `HANDOFF` starts, keeping the actual I/O pause to **10–22 ms** in `v0.3.5` measurements.
2. **Draining without breaking client IRPs**: During live handoff, the active process never calls `FspFsctlStop0` or `FspFsctlStop`. Instead, it sets `customDraining` and wakes sleeping dispatcher threads with lightweight lookup probes so active client requests remain queued inside WinFsp's kernel `FspIoq` until the standby process resumes reading from the same `VolumeHandle`.
3. **Complete open-handle state transfer**: Every tracked `FileNode` is serialized into `OpenHandleState` (`id`, `path`, `name`, `subvolId`, `ino`, directory/symlink/subvol-stub flags, ADS `streamName`/`streamXattrKey`, `isOrphaned`, `refCount`, `grantedAccess`) together with `nextHandleId` over a chunked length-prefixed named pipe frame.
4. **Anti-split-brain rollback**: If takeover fails (including `-simulate-fail`) or sending the `OK` ACK back to the active process fails, the standby process immediately drains and detaches its dispatcher *without* stopping the kernel volume, closes its Btrfs/VHDX handles, and closes its duplicated kernel handles so dual-writer split-brain cannot occur. The active process then reopens/resumes serving (`Draining -> Active`) and logs a `live_upgrade_rollback` event.

---

## 3. Three-Language Alignment & Codec/Hash Backends

Maintaining three independent implementations (**Go 1.27.4**, **C# .NET 11 NativeAOT**, and **Zig 0.17.1**) against one shared on-disk format and CLI specification serves two engineering goals:

1. **Cross-implementation bug detection**: Every feature and write path is tested in a 3×3 matrix where each engine verifies images produced by the other two, catching silent encoding or accounting mistakes that a single self-testing codebase can overlook.
2. **Deployment choice without lock-in**: Because handle-preserving live upgrade works *across* languages (`csharp -> go -> zig -> csharp`), users can choose Go for zero-CGO builds and direct reads, C# NativeAOT for Zstd write throughput and low idle private memory, or Zig for the smallest binary (`4.20 MiB` `amd64` / `3.45 MiB` `arm64`) and lowest working set on the exact same volume.

### Compile-Time Backend Selection (`oss` vs `builtin`)

Each engine defaults to an `oss` backend using established SIMD-accelerated libraries, while retaining a compile-time `builtin` fallback to simplify auditing or avoid specific third-party dependencies. Run `inspect -backends` on any binary to see its compiled backends and active host SIMD instructions.

| Engine | Target / ISA Baseline | Default `oss` Backend | Compile-Time `builtin` Switch & Scope |
| --- | --- | --- | --- |
| **Go** (`1.27.4`) | Zero-CGO static `amd64` / `arm64` | `klauspost/compress` (Zstd, zlib), `cespare/xxhash/v2`, `golang.org/x/crypto/blake2b`, stdlib `hash/crc32` (Castagnoli) & `crypto/sha256`, built-in LZO1X | `-tags builtin_codecs` selects pure built-in codec and hash implementations. |
| **C# NativeAOT** (`.NET 11.0.100`) | `IlcInstructionSet=avx` on x64 (`win-x64` / `win-arm64`) | .NET 11 BCL `ZLibStream` (zlib-ng), `ZstdSharp.Port 0.9.1`, built-in managed LZO1X-1, `SauceControl.Blake2Fast 2.0.0`, plus managed SIMD (`SSE4.2+PCLMULQDQ` CRC32C, `AVX-512`/`AVX2` batch BLAKE2b/SHA-256/XXHash64) | `-p:CodecBackend=builtin -p:HashBackend=builtin` switches zlib and hash paths to self-contained managed SIMD code (`ZstdSharp.Port` remains the Zstd codec). |
| **Zig** (`0.17.1`, `ReleaseFast`) | Baseline `x86-64` / `aarch64` with runtime SIMD dispatch | Statically linked Zstd `1.6.0` (BMI2 dispatch), zlib-ng `2.3.3` (up to AVX2), miniLZO `2.10`, xxHash `0.8.4`, plus shared Zig CRC32C (`PCLMULQDQ`), SHA-256 (8-page `AVX2`), BLAKE2b-256 | `-Dcodec_backend=builtin` (and optional `-Dhash_backend=oss\|builtin`) selects pure Zig codecs/hashes with no linked C libraries. See [`zig/README.md`](../zig/README.md) for ISA details and GPL-2.0-or-later `miniLZO` redistribution notes. |

---

## 4. Quality & Reliability Verification Pipeline

`btrfs-win` validates changes across three distinct verification layers:

1. **Continuous Integration (`.github/workflows/ci.yml`)**: Runs on Linux (`amd64` / `arm64`) and Windows (`amd64` / `arm64`) across both `oss` and `builtin` backends. Linux Go jobs run with `-race` and native `btrfs-progs` checks, enforcing explicit minimum leaf-test counts (`>= 55`) and required regression test guards so silent test skips fail CI.
2. **Parameterized Black-Box Contract Suite (`tests/contract/Run-ContractSuite.ps1`)**: Exercises compiled release binaries uniformly across 7 end-to-end scenarios:
   - `cli-inspect-backends` and `cli-post-sb-sync-validation` (including `vhdx compact` default and `-no-vhdx-log`);
   - `image-roundtrip-check` and `cross-engine-nxn-interop` (3×3 cross-engine `check -data`);
   - `winfsp-core-semantics`, `winfsp-live-upgrade-rollback` (`-simulate-fail` + same-engine live upgrade), and `winfsp-cross-engine-upgrade` (closed `csharp -> go -> zig -> csharp` ring holding 3 active application handles followed by 3-engine `check -data`).
3. **External Linux 6.18 Kernel & `btrfs-progs` Oracle**: Integration suites (`tests/test_phase6_ecosystem.ps1`, `tests/test_multidev_raid.ps1`, `tests/test_phase9_winfsp_full.ps1`) pass Windows-written volumes into WSL2 Linux 6.18 for `btrfs check --readonly --check-data-csum` and real Linux kernel mounts covering `send`/`receive` v1 & v2, `squota`, `fs-verity`, multi-device RAID / `RAID_STRIPE_TREE`, ADS, and MBR/GPT partitions.

### Honest Limits of Verification

Unit tests, CI jobs, WinFsp/WSL2 contract runs, and historical benchmark records are distinct tiers of evidence. While three independent engines plus Linux 6.18 external checks substantially reduce single-implementation errors, **shared specifications and shared test suites cannot eliminate the possibility of a common spec misreading**, and automated test suites are not a substitute for years of broad production field exposure or regular backups.

---

## 5. Read-Only Kernel Prototype (`kernel/btrfskm.sys`)

The `kernel/` directory contains an independent Windows x64 WDK read-only Btrfs filesystem driver prototype (`btrfskm.sys`) built for two narrow research objectives:

1. **Quantifying the kernel-mode read ceiling**: By integrating directly with the Windows Cache Manager (`CcCopyRead`) and Fast I/O (`FsRtlCopyRead`) over a shared-lock B-tree LRU cache, the prototype reached **104%–105%** of same-VM NTFS cached hot reads in a 4 vCPU / 8 GiB Windows Server 2025 VM (`4,832 MiB/s` sequential hot read, `12,441 MiB/s` 4-thread hot read, `285.6k IOPS` 4K FastIo random read; see [`BENCHMARK.md` §3.4](../BENCHMARK.md)).
2. **Validating native Windows Dev Drive mechanics**: On Windows Server 2025 Build 26100, the prototype empirically confirmed that `FltMgr` (`IRP_MN_MOUNT_VOLUME` output flags) and `fsutil devdrv` can accept `FileSystemName = "Btrfs"` as a per-volume opt-in `Trusted DevDrive` (strictly disabled by default via `BTRFSKM_DEVDRV_MODE_OFF = 0`), accelerating 500 small-file cold-mount `Stat` by `+58.9%` to `+73.5%`.

**Strict boundaries of `kernel/btrfskm.sys`** (verified in `kernel/btrfs_engine.c` and `kernel/btrfskm.h`):
- **Read-only**: All write requests return `STATUS_MEDIA_WRITE_PROTECTED`.
- **Single-device CRC32C only**: Rejects `NumDevices != 1`, non-CRC32C checksums, and any `incompat` feature outside its narrow `BTRFS_SUPPORTED_INCOMPAT` allowlist.
- **Not part of official read/write Releases**: It is never invoked by the Go / C# / Zig WinFsp engines, is not shipped as a prebuilt Release binary, and must not be represented as a Microsoft-supported production writable Btrfs Dev Drive.
