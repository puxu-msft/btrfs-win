**English** · [简体中文](user-guide.zh.md) | [Overview](../README.md) · **User Guide** · [Architecture](architecture.md) · [vs WinBtrfs](vs-winbtrfs.md) · [Benchmarks](../BENCHMARK.md)

# btrfs-win User & Operations Guide

This guide covers day-to-day workflows, runtime tuning, maintenance boundaries, and interoperability rules for `btrfs-win` across all three user-mode engines (**Go**, **C# NativeAOT**, and **Zig**). Every command, flag, and default below is verified against the current repository source (`main` through `7f1cb93`).

> **Version note**: Prebuilt binaries on GitHub Releases are currently at **`v0.3.5`**. Commands and flags marked **`(main)`** below are implemented on the current `main` branch (unreleased) and require building from source until the next Release.

---

## 1. Prerequisites & Engine Binaries

### Mounting Prerequisite

Mounting a volume as a Windows drive letter or UNC path requires [**WinFsp 2.2+**](https://winfsp.dev/rel/). `btrfs-win` has no custom kernel driver on its read/write path, but WinFsp installs its own signed kernel driver to bridge user-mode filesystems into Windows. Offline image commands (`mkfs`, `inspect`, `ls`, `cat`, `write`, `check`, `vhdx`, `send`, `receive`) run directly against files or devices without mounting.

### Choosing a Prebuilt Binary

Official [GitHub Releases](https://github.com/puxu-msft/btrfs-win/releases) publish standalone `windows-amd64` and `windows-arm64` executables verified via `SHA256SUMS.txt`, plus standalone Web UI static assets (`btrfs-win-web-dist.zip`). All three engines share the same on-disk format and CLI contract and can mount or check each other's volumes interchangeably:

| Binary | Built-in Web API (`ui`) | Strengths & Best Fit |
| --- | :---: | --- |
| `btrfs-win-go.exe` | ✅ | General-purpose default; fastest unbuffered direct reads, highest 4-thread concurrent writes, zero-CGO builds. |
| `btrfs-win-csharp.exe` | ✅ | Fastest Zstd-compressed sync writes, small-file creation, case-insensitive `Stat`, and same-engine live-upgrade pause; lowest idle private memory. |
| `btrfs-win-zig.exe` | ❌ (orchestrated via Go/C# `ui`) | Smallest binary (`4.20 MiB` `amd64` / `3.45 MiB` `arm64`), lowest working set, fastest incompressible sync writes, tightest concurrent metadata tail latency. |

### Building from Source

By default, all three engines compile with the `oss` codec/hash backend (open-source SIMD-accelerated libraries). Each engine also supports a compile-time `builtin` fallback without external codec/hash libraries:

```powershell
# Run from the repository root
$repo = (Get-Location).Path

# Go 1.27.4 (zero-CGO static build; add -tags builtin_codecs for builtin backend)
Push-Location (Join-Path $repo "go")
New-Item -ItemType Directory -Force .\bin | Out-Null
go build -trimpath -ldflags="-s -w" -o .\bin\btrfs-win-go.exe .\cmd\btrfs-win-go
Pop-Location

# C# .NET 11.0.100 NativeAOT (requires MSVC BuildTools; add -p:CodecBackend=builtin -p:HashBackend=builtin for builtin)
Push-Location (Join-Path $repo "csharp")
dotnet publish .\src\BtrfsWin.Cli\BtrfsWin.Cli.csproj -c Release -r win-x64 -o .\bin
Pop-Location

# Zig 0.17.1 (add -Dcodec_backend=builtin for pure Zig builtin backend; see zig/README.md before redistributing default oss builds)
Push-Location (Join-Path $repo "zig")
zig build -Doptimize=ReleaseFast
New-Item -ItemType Directory -Force .\bin | Out-Null
Copy-Item .\zig-out\bin\btrfs-win-zig.exe .\bin\btrfs-win-zig.exe -Force
Pop-Location
```

> **Distribution note for Zig**: The default Zig `oss` build statically links GPL-2.0-or-later `miniLZO`; review [`zig/README.md`](../zig/README.md) before redistributing binaries, or build with `-Dcodec_backend=builtin` for a pure-Zig build with no linked C libraries.

---

## 2. VHDX & Differencing AVHDX Containers

All three engines natively implement `[MS-VHDX]` 1.0 containers without requiring Hyper-V Manager or Disk Management.

### Formatting Volumes (`mkfs`)

Default `mkfs` settings match modern Linux 6.x Btrfs: `crc32c` checksums, `4096`-byte sectors, `16384`-byte B-tree nodes, and `-features free-space-tree,no-holes,skinny-metadata`. Additional features (`block-group-tree`, `squota`, `mixed-bg`, `raid-stripe-tree`, and `zoned` on `main`) are additive, and `^<feature>` disables a default.

```powershell
# Create a 10 GiB dynamically expanding VHDX with BLAKE2b checksums
.\btrfs-win-go.exe mkfs -vhdx -size 10G -csum blake2 -label work -force .\work.vhdx

# Create a fixed-size VHDX with block-group-tree and simple quota enabled
.\btrfs-win-go.exe mkfs -vhdx-fixed -size 4G -csum xxhash -features block-group-tree,squota -force .\fixed.vhdx

# Format a raw image file (omit -vhdx / -vhdx-fixed)
.\btrfs-win-go.exe mkfs -size 2G -csum crc32c -force .\disk.img
```

Supported `-csum` values: `crc32c` (default), `xxhash`, `sha256`, `blake2`. Supported `-sectorsize`: `4096` (default), `16384`, `65536`; `-nodesize` defaults to `max(16384, sectorsize)` and accepts powers of two from `4096` to `65536`. Pass `-vhdx-log` to enable VHDX BAT circular-log journaling during formatting (off by default).

### Differencing Disks, Offline Resize & Physical Compaction (`vhdx`)

```powershell
# Create a differencing child .avhdx backed by a parent .vhdx
.\btrfs-win-go.exe vhdx diff .\base.vhdx .\branch.avhdx

# (main) Grow (or safely shrink) a dynamic VHDX container offline, then expand Btrfs to fill it
.\btrfs-win-go.exe vhdx resize .\work.vhdx 20G
.\btrfs-win-go.exe resize .\work.vhdx max

# Reclaim zeroed/unreferenced VHDX blocks and shrink the physical file on host NTFS (unmount first!)
# BAT write-log protection is ON by default during compact; pass -no-vhdx-log to opt out
.\btrfs-win-go.exe vhdx compact .\work.vhdx
.\btrfs-win-go.exe vhdx compact -no-vhdx-log .\work.vhdx
```

Pass `-vhdx-log` to `vhdx resize` if you also want `[MS-VHDX]` BAT circular-log journaling during container resizing. To maximize space reclaimed by `vhdx compact`, run `discard` (online or offline) before unmounting and compacting.

### Working Safely with Host NTFS & BitLocker

- **Encryption at rest**: Placing `.vhdx` / `.avhdx` files on a BitLocker-encrypted host NTFS drive inherits host-level encryption at rest automatically. This is not native Btrfs encryption—it does not protect plaintext access while the host volume is unlocked or after copying the container to unencrypted media.
- **Backups and parent chains**: Never copy a `.vhdx` while it is mounted read-write and expect a crash-consistent backup. Unmount first, or export a consistent read-only snapshot via `btrfs-win send`. For differencing `.avhdx` files, always preserve the entire parent chain and avoid modifying the parent `.vhdx` once children reference it.

---

## 3. Raw Partitions, Multi-Device RAID (incl. RAID5/6), Lifecycle & Zoned/HM-SMR

### MBR/GPT Partition Slicing (`-part`)

Raw disk images and physical disks containing MBR or GPT partition tables can be inspected and mounted directly:

```powershell
# Probe partition table and detect Btrfs markers, labels, and FSIDs
.\btrfs-win-go.exe inspect -partitions .\disk.img

# Inspect or mount 1-based partition #2
.\btrfs-win-go.exe inspect -part 2 .\disk.img
.\btrfs-win-go.exe mount -part 2 .\disk.img Z:
```

When `-part 0` (the default) is used on a partitioned image, `btrfs-win` auto-selects the partition if exactly one Btrfs partition is present; if multiple Btrfs partitions exist, it returns `MultipleBtrfsPartitions` and requires an explicit `-part N`.

### Multi-Device Volumes, RAID Profiles & `RAID_STRIPE_TREE`

Any `<devices>` argument accepts either a single path or a comma-separated list (`d1.vhdx,d2.vhdx`). Commands that open existing volumes also accept `-scan-dir DIR` to discover peer member devices sharing the same FSID.

| Profile (`-data` / `-metadata`) | Minimum Devices | Notes |
| --- | ---: | --- |
| `single` / `dup` | 1 | `dup` writes two copies on a single device for sector-corruption recovery, not multi-disk failure tolerance. |
| `raid0` / `raid1` | 2 | `raid1` maintains 2 replicas across distinct devices with read-time mirror self-healing. |
| `raid1c3` | 3 | 3-copy mirrored redundancy. |
| `raid10` / `raid1c4` | 4 | Striped mirrors (`raid10`) or 4-copy mirrors (`raid1c4`). |
| `raid5` *(main)* | 2 *(3+ typical)* | Single-parity striping (`P = XOR`; tolerates 1 missing/corrupt member). Supports read/write, degraded recovery, `balance`, `device add/remove`, `resize`, `discard`, `check -data`, and online/offline `scrub -repair` (including parity-only P repair). |
| `raid6` *(main)* | 3 *(4+ typical)* | Dual-parity striping (`P`/`Q` over `GF(2^8)` `0x11D`; tolerates any 2 missing/corrupt members). Supports all RAID5 operations plus full-combination dual-slot recovery and P/Q parity scrub. |

```powershell
# Format a 2-device RAID1 VHDX pair
.\btrfs-win-go.exe mkfs -vhdx -size 4G -data raid1 -metadata raid1 -csum blake2 -force .\d1.vhdx,.\d2.vhdx

# Enable Linux 6.18 RAID_STRIPE_TREE on a striped multi-device volume
.\btrfs-win-go.exe mkfs -vhdx -size 4G -data raid0 -metadata raid1 -features raid-stripe-tree -force .\s1.vhdx,.\s2.vhdx

# (main) Format a 4-device RAID6 data + RAID1C3 metadata volume
.\btrfs-win-go.exe mkfs -vhdx -size 4G -data raid6 -metadata raid1c3 -csum blake2 -force .\r1.vhdx,.\r2.vhdx,.\r3.vhdx,.\r4.vhdx

# Mount by explicit member list or via FSID peer scan
.\btrfs-win-go.exe mount .\d1.vhdx,.\d2.vhdx Z:
.\btrfs-win-go.exe mount -scan-dir . .\d1.vhdx Z:
```

`RAID_STRIPE_TREE` implements the Linux 6.18 headerless `RAID_STRIPE_KEY` wire layout for eligible data-only stripes; volumes containing pre-Linux-6.13 experimental 8-byte header items are opened read-only automatically so wire layouts are never mixed. `RAID5`/`RAID6` (`main`, not included in `v0.3.5` Release binaries) are fail-closed mutually exclusive with `raid-stripe-tree` and `zoned`.

> **RAID5/6 operational note**: Like upstream Linux Btrfs, classic Btrfs RAID5/6 carries an inherent **write-hole** risk during sudden power loss on partial-stripe read-modify-write (RMW) updates where data and parity stripes are not updated atomically across separate disks. Prefer mirrored metadata (`-metadata raid1` or `raid1c3`), run `scrub` after unclean shutdowns, and maintain independent backups for critical data.

### Degraded Mounts & Offline Multi-Device Lifecycle *(main)*

```powershell
# Read-only degraded inspection or rescue mount (default -degraded ALWAYS forces read-only)
.\btrfs-win-go.exe inspect -degraded .\d1.vhdx
.\btrfs-win-go.exe check -data -degraded .\d1.vhdx
.\btrfs-win-go.exe mount -degraded .\d1.vhdx Z:

# Explicit degraded read-write mount (allowed ONLY when every chunk meets its redundancy threshold; mutually exclusive with -ro)
.\btrfs-win-go.exe mount -degraded-rw -event-log .\events.jsonl .\r1.vhdx,.\r2.vhdx,.\r3.vhdx Z:

# Offline resize (absolute size, +delta, -delta, max, or Linux-style <devid>:<spec>; min 16 MiB)
# Shrinking automatically COW-relocates DEV_EXTENTs beyond the new boundary and maintains backup superblocks across 64 MiB / 256 GiB thresholds
.\btrfs-win-go.exe resize -devid 1 .\d1.vhdx,.\d2.vhdx -512M
.\btrfs-win-go.exe resize .\d1.vhdx,.\d2.vhdx 1:max

# Offline member device add (checks for existing filesystem signatures unless -force; rejects adding an already-active member)
.\btrfs-win-go.exe device add .\d1.vhdx,.\d2.vhdx .\d3.vhdx

# Offline member device remove (COW-evacuates chunks and wipes removed superblock magics) or missing-disk rebuild rescue
.\btrfs-win-go.exe device remove .\d1.vhdx,.\d2.vhdx,.\d3.vhdx .\d3.vhdx
.\btrfs-win-go.exe device remove .\d1.vhdx,.\d2.vhdx,.\d3.vhdx missing
```

Degraded mount mode (`-degraded` / `-degraded-rw`) is preserved across live `upgrade` handoffs and emits a `degraded_mount` record to `-event-log`. **Current boundary**: `resize`, `device add`, and `device remove` operate **offline** on unmounted volumes; online member add/remove and online resize on live mounts remain on the roadmap.

### Host-Managed SMR / Zoned Btrfs (`INCOMPAT_ZONED`) *(main)*

`btrfs-win` implements Linux 6.x `INCOMPAT_ZONED` (`0x1000`) with dual-zone circular superblock logs (zones `0..1`, plus backups at `512 GiB` and `4 TiB` when device capacity reaches them; or standard `64 KiB` when Zone 0 is Conventional), 1:1 `zone_size` block groups (`4 MiB..8 GiB` powers of two, 64 KiB stripe aligned), independent 2-zone `METADATA|DUP`, strict `alloc_offset == wp` sequential writes, and automatic `ResetZone` reclamation when an SWR block group becomes empty (including via `balance`). Zoned mode forbids `NOCOW` (`chattr +C`), `mixed-bg`, `RAID5/6`, and non-`SINGLE` data profiles without `raid-stripe-tree`.

```powershell
# Create a strict virtual HM-SMR volume (pure raw image .\zoned.img + .\zoned.img.zoned.json sidecar)
# -conv-zones 0 selects full-SWR dual-zone superblock ring; -conv-zones 2 selects hybrid Conventional Zone 0 + SWR zones
.\btrfs-win-go.exe mkfs -zoned-emu -zone-size 16M -conv-zones 0 -max-open-zones 16 -size 256M -csum crc32c -force .\zoned.img

# Inspect zone table, types, conditions, write pointers, and active quotas (works on virtual HM-SMR and Windows ZBC devices)
.\btrfs-win-go.exe inspect -zones .\zoned.img
.\btrfs-win-go.exe inspect -zones \\.\Scsi2:0:1:0
.\btrfs-win-go.exe inspect -zones \\.\PhysicalDrive3

# Mount, compress, balance (triggers ResetZone reclaim), and cross-verify
.\btrfs-win-go.exe mount -compress zstd .\zoned.img Z:
.\btrfs-win-go.exe balance -mount Z: -dusage 50
.\btrfs-win-go.exe check -data .\zoned.img
```

On Windows, the SCSI ZBC passthrough layer (`IOCTL_SCSI_PASS_THROUGH_DIRECT`) addresses Host-Managed SMR LUNs (Peripheral Device Type `0x14`) via `\\.\ScsiN:path:target:lun` and Host-Aware drives via `\\.\PhysicalDriveN`. Note that `-zoned-emu` cannot be combined with `-vhdx`/`-vhdx-fixed`.

> **Zoned verification boundary & roadmap**: Verified across Go, C#, and Zig via strict virtual HM-SMR write-pointer/quota/SB-log-wrap/2×-capacity cyclic reset unit tests, real WinFsp mounts and 3×3 cross-engine `check -data` (9/9, 0 errors) on both full-SWR (`conv-zones=0`) and hybrid (`conv-zones=2`) topologies, and WSL2 Linux 6.18 `btrfs --param zone-size=16M check --readonly --check-data-csum` on hybrid `conv-zones=2` images (3/3, 0 errors). Because our test host has no physical HM-SMR HDD + HBA and WSL2 omits `null_blk`/`scsi_debug`, **physical HM-SMR hardware ZBC I/O and native Linux kernel `mount -t btrfs` on zoned block devices remain pending validation items on the roadmap**.

---

## 4. Mounting, Windows Integration & Tuning Profiles

### Common Mount Modes

```powershell
# Standard drive-letter mount with SSD profile and transparent Zstd compression
.\btrfs-win-go.exe mount -profile ssd -compress zstd .\work.vhdx Z:

# Mount a specific subvolume (by ID or path) as the Windows drive root
.\btrfs-win-go.exe mount -subvol /work .\work.vhdx Z:

# Mount as a WinFsp.Net UNC path (drive letter optional; does not automatically export SMB)
.\btrfs-win-go.exe mount -unc \btrfs\work .\work.vhdx

# Read-only mount, or strict synchronous mode (disables writeback coalescing), or online discard on commit
.\btrfs-win-go.exe mount -ro .\work.vhdx Z:
.\btrfs-win-go.exe mount -sync .\work.vhdx Z:
.\btrfs-win-go.exe mount -discard .\work.vhdx Z:

# Scripted lifecycle hooks: signal readiness and trigger clean unmount via sentinel files
.\btrfs-win-go.exe mount -ready-file .\mount.ready -stop-file .\mount.stop .\work.vhdx Z:
```

### Windows Semantics Flags

- **NTFS Alternate Data Streams (`-streams` / `-no-streams` & `-ads-layout default|winbtrfs`)**: Enabled by default so Explorer and SmartScreen (`Zone.Identifier`) work out of the box (pass `-no-streams` to disable). The default layout stores ADS in `user.ads.<stream>` and NT EAs in `user.<EA>`. On `main`, pass `-ads-layout winbtrfs` to use WinBtrfs v1.10's `user.<stream>` layout (packing NT EAs in `user.EA` and strictly protecting WinBtrfs's four reserved keys: `user.DOSATTRIB`, `user.EA`, `user.reparse`, and `user.casesensitive`). Inspect or convert existing volumes offline with:
  ```powershell
  .\btrfs-win-go.exe ads inspect .\work.vhdx
  .\btrfs-win-go.exe ads migrate -to winbtrfs -dry-run .\work.vhdx
  .\btrfs-win-go.exe ads migrate -to winbtrfs -conflict error .\work.vhdx
  ```
  `ads migrate` deduplicates identical streams, supports `-conflict error|skip|overwrite`, and automatically skips read-only snapshots.
- **Case Sensitivity (`-case-sensitive` & per-directory `case-sensitive get|set` *(main)*)**: Default mounts resolve directories case-insensitively with a bounded `DirStamp`-validated directory cache (`-case-cache-dirs`, `-case-cache-entries`) while honoring per-directory WinBtrfs-compatible `user.casesensitive="1"` xattrs. Manage directory flags online or offline via `case-sensitive get|set [-mount Z: | -control-pipe NAME] [-part N] [-subvol ID|PATH] <devices_or_mount> <dir> [on|off]`, control-pipe RPCs (`CASE_GET`/`CASE_SET`), or custom WinFsp IOCTLs (`0x80422008`/`0x8042200C`). Enabling requires an empty directory and disabling rejects directories with case-colliding sibling entries. **Observed boundary**: WinFsp 2.2's kernel driver does not yet dispatch NT `FileCaseSensitiveInformation` (information class 71), so running `fsutil file queryCaseSensitiveInfo` or `setCaseSensitiveInfo` directly against a mounted drive returns Error 144; use `case-sensitive` CLI, the control pipe, or custom IOCTLs instead. Pass `-case-sensitive` on `mount` to force mount-wide case sensitivity.
- **SID ↔ UID/GID Mapping (`-uid`, `-gid`, `-uid-map` *(main)*)**: Disabled by default with **zero Windows Registry coupling**. Pass optional `-uid <uint32>` / `-gid <uint32>` defaults and/or a v1 `.json`/`.toml` `-uid-map <path>` file (`version = 1`, optional `default_uid`/`default_gid`, `users: [{sid, uid, gid?}]`, `groups: [{sid, gid}]`) to map Windows Owner/Group SIDs ↔ Btrfs `INODE_ITEM` `uid`/`gid` bidirectionally across `mount`, `launcher` manifests, and `upgrade`, while preserving `-acl` `security.NTACL` precedence and fail-closed validation on corrupt NTACL blobs.
- **NTFS ACL Persistence (`-acl`)**: Opt-in and disabled by default. When enabled, Windows security descriptors persist in `security.NTACL` xattrs.
- **Hidden Dot Files (`-hide-dot-files`)**: Marks dot-prefixed entries (excluding `.` and `..`) with `FILE_ATTRIBUTE_HIDDEN`.
- **Extended Attributes & Inode Flags**: Windows EA maps to `user.*` (or `user.EA` under `-ads-layout winbtrfs`, always protecting internal metadata namespaces), DOS attributes map to `user.DOSATTRIB`, and offline CLI commands expose `xattr ls|get|set|rm` and `chattr <devices> <path> <+C|-C|+m|-m>` (`+C` sets `NOCOW` + `NODATASUM`, forbidden on Zoned volumes; `+m` sets `NOCOMPRESS`).

### `WinFsp.Launcher` Declarative Service Mounts (`launcher`) *(main)*

To manage persistent mounts through WinFsp's built-in `WinFsp.Launcher` Windows service (`HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\WinFsp\Services\<service>`), define a v1 JSON manifest (`{"version": 1, "mounts": [{"name": "work", "devices": "D:\\work.vhdx", "mountPoint": "Z:", "profile": "ssd", "compress": "zstd"}]}`) and manage registration explicitly:

```powershell
# Validate a v1 manifest strictly (rejects unknown fields and invalid flag combinations)
.\btrfs-win-go.exe launcher validate -config .\mounts.json

# Export a UTF-16LE .reg file (or print to stdout) without touching the registry
.\btrfs-win-go.exe launcher export-reg -service btrfs-win -config .\mounts.json -out .\btrfs-win.reg

# Register / unregister under HKLM (requires Administrator elevation + explicit -confirm)
# Security SDDL is omitted by default, preserving WinFsp's LocalSystem + Administrators default
.\btrfs-win-go.exe launcher register -service btrfs-win -config .\mounts.json -confirm
.\btrfs-win-go.exe launcher status -service btrfs-win -config .\mounts.json
.\btrfs-win-go.exe launcher unregister -service btrfs-win -confirm

# Invoked by WinFsp.Launcher (or manually) to run a named manifest profile
.\btrfs-win-go.exe launcher run -config .\mounts.json work Z:
```

`launcher` intentionally stays limited to service-level mounting—it does **not** install File Explorer context menus or `.vhdx` desktop shell associations.

### Tuning Profiles (`-profile`)

Tuning follows strict precedence: **explicit CLI override > `-profile` preset > `default`**. All values below match the presets shared across Go, C#, and Zig:

| Setting (CLI Override) | `default` | `ssd` | `hdd` | `low-mem` |
| --- | ---: | ---: | ---: | ---: |
| Dirty flush threshold (`-dirty-mb`) | 64 MiB | 32 MiB | 128 MiB | 16 MiB |
| Writeback backpressure (`-backpressure-mb`) | 192 MiB | 128 MiB | 384 MiB | 48 MiB |
| Background flush interval (`-flush-interval-ms`; `< 0` disables) | 5,000 ms | 2,000 ms | 15,000 ms | 3,000 ms |
| B-tree LRU node cache (`-node-cache-nodes`) | 16,384 | 16,384 | 32,768 | 4,096 |
| Decompressed extent cache (`-comp-cache-mb`) | 64 MiB | 64 MiB | 128 MiB | 16 MiB |
| Staged metadata limits (`-staged-max-ops` / `-dirty-nodes` / `-delayed-refs`) | 4,096 / 512 / 2,048 | 4,096 / 512 / 2,048 | 8,192 / 1,024 / 4,096 | 1,024 / 128 / 512 |
| Directory case cache (`-case-cache-dirs` / `-case-cache-entries`) | 1,024 / 262,144 | 1,024 / 262,144 | 2,048 / 524,288 | 256 / 32,768 |
| WinFsp `FileInfoTimeout` (`-file-info-timeout-ms`, or `infinite`) | Engine default | Engine default | Engine default | `5000` ms |

---

## 5. Btrfs Data Features

### Transparent Compression

Pass `-compress none|zlib|zstd|lzo` on `mount` (default `none`) or `write`. Before compressing a regular extent, the engine runs a 4 KiB entropy micro-probe and skips incompressible data automatically so high-entropy payloads (archives, media, encrypted blobs) incur negligible CPU waste. On `main`, small compressible files up to `sectorsize` whose compressed bytes fit inside `maxInlineSize` (`<= 2048` B on default 4 KiB sectors / 16 KiB nodes) and strictly shrink are automatically written as **compressed inline extents** (`zstd`/`zlib`/`lzo`), setting the corresponding `INCOMPAT_COMPRESS_*` flag (`LZO`/`ZSTD`) and maintaining `inode.nbytes` accurately. Use `chattr <image> <path> +m` to opt specific paths out of compression.

### Subvolumes, Snapshots & Reflink Cloning

```powershell
# Subvolume lifecycle (run offline on unmounted volumes)
.\btrfs-win-go.exe subvol create .\work.vhdx /app
.\btrfs-win-go.exe subvol snapshot -r .\work.vhdx /app /app-snap-20261211
.\btrfs-win-go.exe subvol list .\work.vhdx
.\btrfs-win-go.exe subvol set-ro .\work.vhdx /app-snap-20261211 false
.\btrfs-win-go.exe subvol get-default .\work.vhdx
.\btrfs-win-go.exe subvol set-default .\work.vhdx /app
.\btrfs-win-go.exe subvol delete .\work.vhdx /app-snap-20261211

# Zero-copy COW reflink: whole file or sector-aligned byte range [src_off dst_off length]
.\btrfs-win-go.exe reflink .\work.vhdx /app/data.bin /app/data-copy.bin
.\btrfs-win-go.exe reflink .\work.vhdx /app/data.bin /app/partial.bin 0 0 1048576
```

Range reflinks require sector-aligned `src_off` and `dst_off` (and sector-aligned `length` unless extending to source EOF), refuse overlapping self-clones, and require source and non-empty destination files to share the same `NODATASUM` flag. On mounted volumes, Windows duplicate-extents ioctl cloning is also supported.

### Simple Quota (`squota`)

`btrfs-win` implements Linux 6.7+ Simple Quota (`squota`) for `0/<subvolume>` accounting and limits. Legacy hierarchical qgroups are not supported (`quota enable -simple=false` is explicitly rejected).

```powershell
.\btrfs-win-go.exe quota enable -simple .\work.vhdx
.\btrfs-win-go.exe quota limit .\work.vhdx /app 1073741824 536870912
.\btrfs-win-go.exe quota show .\work.vhdx
```

### `fs-verity`

Regular files can be sealed with a SHA-256 + 4 KiB Merkle tree that locks the file read-only (`INODE_RO_VERITY`) and verifies data reads against the tree:

```powershell
.\btrfs-win-go.exe verity enable .\work.vhdx /app/release.bin
.\btrfs-win-go.exe verity measure .\work.vhdx /app/release.bin
```

### `send` & `receive` (Protocol v1 & v2)

```powershell
# Full v2 stream preserving compressed extents via ENCODED_WRITE
.\btrfs-win-go.exe send -proto 2 -compressed .\work.vhdx /app-snap-1 .\snap1.btrfs

# Incremental v2 stream relative to a read-only parent snapshot
.\btrfs-win-go.exe send -p /app-snap-1 -proto 2 -compressed .\work.vhdx /app-snap-2 .\snap2.inc.btrfs

# Interoperable v1 stream (required when sending to WinBtrfs v1.10)
.\btrfs-win-go.exe send -proto 1 .\work.vhdx /app-snap-1 .\snap1-v1.btrfs

# Receive stream into a target directory on another volume (or use "-" for stdin/stdout piping)
.\btrfs-win-go.exe receive .\backup.vhdx /backups .\snap1.btrfs
```

When `-proto` is omitted, `send` defaults to protocol v1 unless `-compressed` is passed, which selects v2 automatically. Encrypted `ENCODED_WRITE` commands are explicitly rejected.

---

## 6. Handle-Preserving Live Upgrade & Cross-Engine Switching

When mounted on WinFsp 2.x (enabled by default; disable with `-no-live-upgrade`), `btrfs-win` runs a custom `OVERLAPPED` dispatcher and opens a local control named pipe (derived automatically from the mount point, or overridden via `-control-pipe NAME`). You can upgrade the binary, switch among Go / C# / Zig, or retune runtime flags **without unmounting the drive or breaking open application file handles**:

```powershell
# Check live-upgrade readiness, active PID, open handle count, and control pipe
.\btrfs-win-go.exe upgrade -mount Z: -status

# Rehearse automatic rollback without replacing the active process
.\btrfs-win-go.exe upgrade -mount Z: -simulate-fail

# Retune the live mount in place (same binary; on main, -uid/-gid/-uid-map can also be retuned, while -degraded/-degraded-rw and -ads-layout carry through automatically)
.\btrfs-win-go.exe upgrade -mount Z: -profile hdd -post-sb-sync always -compress zstd

# Upgrade to a newer binary or switch engines on the live drive letter (e.g. Go -> Zig)
.\btrfs-win-go.exe upgrade -mount Z: -exe .\btrfs-win-zig.exe -profile ssd
```

**Operational boundaries**:
- Live upgrade is a **planned, controlled handoff**—it does not recover an already-crashed engine process.
- It requires a verified WinFsp 2.x ABI (`0x00020000 <= version < 0x00030000`); if unavailable, `mount` logs a warning and falls back to the standard WinFsp dispatcher.
- Default handoff timeout is `-timeout-sec 15` (minimum `3`). If standby startup, volume open, or takeover ACK fails, the standby releases the container and the original process resumes serving the mount automatically.

---

## 7. Durability Controls, Observability & Offline Verification

### Two Orthogonal Durability Layers

1. **Btrfs superblock barrier (`-post-sb-sync always|on-flush`, default `always`)**: Every COW commit always issues a mandatory pre-superblock flush barrier (`pre_sb_sync`) before updating superblocks. `always` also flushes immediately after writing superblocks on every background commit (adding only ~4.1–4.3 ms across a 256 MiB NVMe write in `v0.3.5` benchmarks). `on-flush` defers that post-superblock flush on intermediate background commits while still flushing strictly on explicit `FlushFileBuffers`, `Sync()`, unmount, live-upgrade handoff, or `-sync` mode—useful on high-latency HDDs or network-backed storage.
2. **VHDX BAT metadata journaling (`-vhdx-log`)**: Protects `[MS-VHDX]` dynamic block-allocation table updates via circular-log replay. Off by default on `mount` and `mkfs` (steady-state overwrites to already-allocated blocks have ~0% overhead, while allocating brand-new dynamic blocks incurs extra BAT log flushes), and **on by default during `vhdx compact`** (opt out with `-no-vhdx-log`).

### Observability (`-metrics-file`, `-event-log`, `inspect -backends`)

```powershell
# Emit atomic JSON metric snapshots every 5 seconds (default) and append operational JSONL events
.\btrfs-win-go.exe mount -metrics-file .\metrics.json -metrics-interval-sec 5 -event-log .\events.jsonl .\work.vhdx Z:

# Inspect active codec/hash backends and detected CPU SIMD features
.\btrfs-win-go.exe inspect -backends
```

`-metrics-file` writes via temporary file + atomic rename so external collectors never read partial JSON. `-event-log` records low-frequency lifecycle and safety events (`mount_started`, `takeover_completed`, `live_upgrade_rollback`, forced read-only reasons, etc.).

### Offline Integrity Check & Safe In-Place Repair (`check`)

`verify` performs a quick read-only tree/extent check; `check [-repair] [-data]` performs a deep offline inspection across seven concrete dimensions directly on Windows:

1. **Superblock mirrors**: Validates every valid superblock offset across all member devices against the authoritative superblock (`-repair` rewrites stale/corrupt mirrors).
2. **Chunk and device accounting**: Reconciles `sys_chunk_array`, `CHUNK_ITEM` stripes, `DEV_EXTENT`s, and `DEV_ITEM.bytes_used` (`-repair` fixes `DEV_ITEM.bytes_used`).
3. **Full B-tree structure and physical replicas**: Validates checksums, levels, generations, and key ordering across all trees and replicas (`-repair` heals corrupt/stale replicas from a verified healthy copy, refusing blind repair when conflicting generations lack an authoritative expected generation).
4. **Extent tree and block groups**: Checks refcounts, bounds, overlaps, `BLOCK_GROUP_ITEM.used`, and `superblock.bytes_used` (`-repair` fixes `BG.used` and `SB.bytes_used`).
5. **Free space tree**: Reconciles FST extents and bitmaps against the complement of `EXTENT_TREE` (`-repair` rebuilds mismatched block-group FST entries).
6. **Checksum coverage and data/parity replicas (`-data`)**: Verifies `CSUM_TREE` coverage and, with `-data`, hashes every referenced data sector across all physical replicas—including RAID5/6 parity verification (`main`) and Zoned SWR write-pointer bounds (`main`) (`-repair` heals corrupt sectors from healthy mirrors or RAID5/6 parity when present).
7. **Filesystem trees across all subvolumes and snapshots**: Checks inode `nlink`, `DIR_ITEM` ↔ `DIR_INDEX` pairing, directory `size`, `nbytes`, file-extent overlaps, and `ROOT_REF` ↔ `ROOT_BACKREF` (`-repair` applies deterministically recomputable `nlink`, directory `size`, and `nbytes` fixes in one atomic COW transaction).

```powershell
# Read-only deep verification including all data sectors
.\btrfs-win-go.exe check -data .\work.vhdx

# Unmount and back up before attempting safe in-place repair
.\btrfs-win-go.exe check -repair -data .\work.vhdx
```

> `check -repair` intentionally limits itself to deterministically recomputable metadata and redundant mirror/parity healing. It is not a full substitute for every forensic recovery tool in Linux `btrfs-progs`.

### Emergency Offline Log Zeroing (`rescue zero-log`) *(main)*

Normal `Open` and `mount` **never** clear a non-empty Linux tree log (`log_root != 0`); they preserve the log intact and force a read-only mount so you can replay it safely on Linux. Only for offline emergency recovery when Linux replay is impossible and you explicitly accept losing uncommitted `fsync` log entries, use `rescue zero-log`:

```powershell
# 1) Read-only preview (writes zero bytes)
.\btrfs-win-go.exe rescue zero-log -dry-run .\work.vhdx

# 2) Destructive clear: requires BOTH -confirm AND -i-understand-data-loss
.\btrfs-win-go.exe rescue zero-log -confirm -i-understand-data-loss .\work.vhdx
```

`rescue zero-log` works on single- and multi-device volumes (accepts `-part` and `-scan-dir`), clears `log_root`/`log_root_transid`/`log_root_level` across every valid superblock mirror even when `log_root` points to a corrupt/unmapped block, and writes zero bytes if the volume is already clean or either confirmation flag is missing.

---

## 8. Online & Offline Maintenance, Local Web Control Plane & Defender Exclusions

### Online vs Unmounted Maintenance Boundaries

| Operation | Live Mount Behavior & Requirement |
| --- | --- |
| `mount -discard` | Runs **online** after COW commits for newly freed extents. |
| `scrub` (incl. `-repair`), `balance`, explicit `discard` *(main)* | **Runs online on live mounts** across Go, C#, and Zig via CLI (`-mount Z:` / `-control-pipe NAME`), WinFsp `cbControl` FSCTL/IOCTL endpoints, or automatic routing in the Web UI (with progress polling and cancellation). Offline `<devices>` invocation remains supported when unmounted. *(Prebuilt `v0.3.5` binaries require unmounting first.)* |
| `check -repair`, `vhdx compact`, `vhdx resize`, `resize`, `device add/remove`, `ads migrate`, `rescue zero-log`, offline `subvol`/`quota`/`verity`/`receive`/`write` | **Must run while unmounted.** In the Web control plane, an exclusive volume lease rejects offline-only mutating ops with HTTP `409 VOLUME_MOUNTED` until unmounted. Never run offline mutating CLI commands against a currently mounted volume. |
| Offline read-only `verify`, `check` (without `-repair`), `ads inspect` | Opens backing devices read-only directly. On an actively written mount, this is not a point-in-time consistent snapshot—unmount first for clean verification. |

### Online `scrub`, `balance` & `discard` on Mounted Volumes *(main)*

```powershell
# Trigger online scrub (with repair), balance, or discard against an active mount via control pipe
.\btrfs-win-go.exe scrub -repair -mount Z:
.\btrfs-win-go.exe balance -mount Z: -dusage 50 -async
.\btrfs-win-go.exe discard -mount Z:

# Poll progress or safely cancel an active online maintenance task
.\btrfs-win-go.exe balance -mount Z: -status
.\btrfs-win-go.exe balance -mount Z: -cancel
```

All three commands also accept `-control-pipe NAME` and `-timeout-sec N`. At the WinFsp `cbControl` layer, mounted engines additionally handle verified WinBtrfs v1.10 `FSCTL_BTRFS_*` (`START`/`QUERY`/`PAUSE`/`RESUME`/`STOP` for balance and scrub), standard `FSCTL_FILE_LEVEL_TRIM` (`0x00098208`), and WinFsp 2.2 forwardable `METHOD_BUFFERED` custom-device equivalents (`IOCTL_BTRFS_*` `0x802220C0..0x802220F4`, `IOCTL_BTRFS_DISCARD` `0x80098208`), failing closed on read-only mounts and read-only handles.

### Local Web Control Plane (`ui` + Caddy)

Either **Go** or **C# NativeAOT** can run the local REST API v1 server (`127.0.0.1:8787` by default, state persisted in `var/webui-volumes.json` unless overridden via `-state-file`), and dispatch mounts or maintenance jobs across all three engines (including Zig). On `main`, clicking `scrub` (including `-repair`), `balance`, or `discard` on a mounted volume automatically routes to the active mount's control pipe (`GET /api/v1/volumes/{id}/ops/maintenance` and `POST /api/v1/volumes/{id}/ops/maintenance/cancel`) with live progress polling and a cancel button rather than returning `409 VOLUME_MOUNTED`. Static frontend assets (`web/dist` or `btrfs-win-web-dist.zip` from Releases) are served separately by Caddy:

```powershell
# 1) Build web/dist once (or extract btrfs-win-web-dist.zip)
Push-Location .\web
bun install
bun run build
Pop-Location

# 2) Terminal 1: start the REST API control plane (Go or C#)
.\go\bin\btrfs-win-go.exe ui -listen 127.0.0.1:8787

# 3) Terminal 2 (inside web/): serve UI and proxy /api/* via Caddy (default http://127.0.0.1:8080)
Push-Location .\web
caddy run --config .\Caddyfile
Pop-Location
```

`web/Caddyfile` binds to `127.0.0.1:8080` by default and accepts environment overrides `BTRFS_UI_BIND`, `BTRFS_UI_LISTEN`, `BTRFS_API_UPSTREAM`, and `BTRFS_UI_ROOT`. The control plane has no built-in authentication and is designed strictly for local loopback administration, not public or multi-tenant exposure.

### Optional Windows Defender Exclusions (Strictly Opt-In)

`btrfs-win` **never** changes Windows Defender settings automatically, and you should never disable Windows Defender real-time protection. If cold-boot small-file bursts hit antivirus scanning spikes (see [`BENCHMARK.md` §3.3](../BENCHMARK.md)), administrators can explicitly opt in to narrow path or process exclusions and remove them anytime:

```powershell
.\btrfs-win-go.exe defender status
.\btrfs-win-go.exe defender add -confirm Z:\
.\btrfs-win-go.exe defender add -confirm -process .\btrfs-win-go.exe
.\btrfs-win-go.exe defender remove Z:\
```

`defender add` requires an elevated shell and explicit `-confirm`.

---

## 9. Known Limitations & Interoperability Checklist

- **Unsupported on-disk features**: On `main`, `extent-tree-v2`, legacy hierarchical qgroups, and encrypted `send` `ENCODED_WRITE` remain unsupported (unknown `incompat` flags are rejected at open time; unknown `compat_ro` flags force read-only mode). Published `v0.3.5` Release binaries additionally reject `RAID56` and `zoned`.
- **Offline-only multi-device topology changes**: While `scrub`, `balance`, and `discard` now run online on mounted volumes (`main`), `device add`, `device remove`, `resize`, and `vhdx resize` currently require unmounting first (online versions remain on the roadmap).
- **WinFsp 2.2 per-directory case-sensitivity boundary**: WinFsp 2.2 does not yet dispatch NT `FileCaseSensitiveInformation` (class 71), so `fsutil file queryCaseSensitiveInfo/setCaseSensitiveInfo` returns Error 144 against mounted drives; use `case-sensitive get|set`, control-pipe RPCs (`CASE_GET`/`CASE_SET`), or custom IOCTLs (`0x80422008`/`0x8042200C`) instead.
- **Zoned / HM-SMR validation scope**: Strict virtual HM-SMR, WinFsp 3×3 `check -data` (9/9), and WSL2 Linux 6.18 hybrid `btrfs --param zone-size=16M check` (3/3) are verified, but **physical HM-SMR HDD + HBA SCSI ZBC I/O and native Linux kernel `mount -t btrfs` on zoned block devices remain unvalidated roadmap items**.
- **Classic Btrfs RAID5/6 write-hole caveat**: Partial-stripe RMW updates across separate disks are not power-loss atomic; use mirrored metadata (`raid1`/`raid1c3`), run `scrub` after unclean shutdowns, and maintain backups. `RAID5/6` is mutually exclusive with `RAID_STRIPE_TREE` and `zoned`.
- **Non-empty Linux tree log (`log_root != 0`)**: Normal `Open`/`mount` always preserves an unplayed Linux transaction log and forces a read-only mount; normally mount and cleanly unmount the volume once on Linux before mounting read-write again. Only for emergency offline rescue when you explicitly accept losing uncommitted `fsync` log entries, use `rescue zero-log -dry-run <devices>` followed by `rescue zero-log -confirm -i-understand-data-loss <devices>` (`main`).
- **Interoperability with WinBtrfs (`maharmstone/btrfs` v1.10)**: See [`docs/vs-winbtrfs.md`](vs-winbtrfs.md) for full details—specifically, use `-ads-layout winbtrfs` (or offline `ads migrate -to winbtrfs`) on `main` when sharing ADS streams with WinBtrfs, avoid `RAID_STRIPE_TREE`, `squota`, and `INCOMPAT_ZONED` on shared WinBtrfs volumes, replicate SID↔UID mappings explicitly (`-uid-map` vs WinBtrfs registry `Mappings`), and pass `-proto 1` for `send` streams exchanged with WinBtrfs.
- **Workload & desktop scope**: `btrfs-win` does not support Windows OS boot, native PnP auto-discovery of physical disks, File Explorer context menus, or `.vhdx` shell associations. For local build caches creating tens of thousands of tiny files, prefer **ReFS Dev Drive**.
