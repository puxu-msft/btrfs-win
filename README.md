English | [简体中文](README.zh.md)

# btrfs-win

A multi-language Btrfs filesystem implementation and cross-platform verification monorepo for Windows, providing three feature-aligned WinFsp 2.2 user-mode read/write engines written in **Go 1.27.4**, **C# (.NET 11.0.100 NativeAOT)**, and **Zig 0.17.1 (ReleaseFast)** — complete with native Windows `mkfs`, full `[MS-VHDX]` 1.0 support, MBR/GPT partition slicing, offline 7-dimension `check [-repair]`, and full WinFsp 2.2 capabilities — alongside a shared React + Caddy standalone Web control plane and a native Windows kernel-mode read-only FSD prototype (`kernel/btrfskm.sys`). Formatting and read/write outputs from all three user-mode engines are cross-verified with WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum` (0 errors) and real Linux kernel mounts.

## Repository Layout

| Directory | Description |
| --- | --- |
| `go/` | Go 1.27.4 zero-CGO Btrfs engine, native `mkfs` / full `[MS-VHDX]`, WinFsp 2.2 frontend, and REST API v1 control plane (`go/bin/btrfs-win-go.exe`, ~9.0–9.4 MiB) |
| `csharp/` | C# .NET 11.0.100 NativeAOT (`avx` baseline) Btrfs engine, native `mkfs` / full `[MS-VHDX]`, WinFsp 2.2 frontend, and REST API v1 control plane (`csharp/bin/btrfs-win-csharp.exe`, ~7.1–7.7 MiB) |
| `zig/` | Zig 0.17.1 `ReleaseFast` Btrfs engine, native `mkfs` / full `[MS-VHDX]`, and WinFsp 2.2 frontend (`zig/bin/btrfs-win-zig.exe`, ~2.7–2.8 MiB) |
| `web/` | React 19 + TypeScript + Vite shared Web management UI and standalone `Caddyfile` (switchable between Go and C# control planes while orchestrating all three engines) |
| `kernel/` | Windows x64 native kernel-mode read-only Btrfs FSD prototype (`btrfskm.sys`, measuring kernel-mode performance ceiling and validating native Btrfs DevDrive protocol on live Windows) |
| `tests/` | Language-agnostic shared acceptance and benchmark suites (modern Btrfs features, multi-device RAID/`RAID_STRIPE_TREE`, Linux 6.x ecosystem interop, hardening/check, full WinFsp 2.2 capabilities, and cross-FS VHDX benchmarks) |
| `docs/` | Detailed benchmark and feature comparison report (see [`docs/benchmark-report.md`](docs/benchmark-report.md)) |

## Performance & Feature Summary

All measurements below were captured on the same Hyper-V Windows Server 2025 VM (Build 26100, 2 vCPU / 4 GiB RAM, Intel Core i9-10900X, Windows Defender real-time protection at default ON, WinFsp 2.2.26323, sample batch `2026-12-05 20:02–20:04 UTC`) using fresh dynamic VHDX images. Throughput values use binary `MiB/s` (`2^20 B/s`). See the [**full benchmark report (`docs/benchmark-report.md`)**](docs/benchmark-report.md) for all 10 raw target profiles, cache and space-accounting boundaries, SIMD/backend breakdowns, and the kernel-mode FSD reference.

### Core Performance Comparison (Same-VM Dynamic VHDX, Separate Profiles)

| Filesystem / Engine | Seq Write 32 MiB (MiB/s) | Seq Read 32 MiB Cold / Hot (MiB/s) | Rand Write 4K (IOPS) | 500×1K Create / Read (ops/s) | 32 MiB Clone Time / Online Vol Delta* | 32 MiB Compressible Write / Ratio |
| --- | ---: | ---: | ---: | ---: | --- | --- |
| NTFS (default) | **659.37** | 467.37 / **4,623.88** | 19,380.6 | 4,914 / 1,349 | 45.42 ms / +32.00 MiB (`File.Copy`) | 863.77 MiB/s / 1.00× |
| NTFS (`compact /c`) | — | — | — | — | — | 92.69 MiB/s / 5.33× |
| ReFS (default) | 619.21 | 446.93 / 4,499.82 | 19,008.3 | 8,096 / 1,313 | **2.96 ms** / see note* | 534.58 MiB/s / 1.00× |
| ReFS Integrity (full data checksums) | 460.53 | 370.01 / 4,593.61 | 12,969.8 | 8,996 / 1,318 | 4.96 ms / see note* | 505.04 MiB/s / 1.00× |
| ReFS DevDrive (50 GiB) | 548.90 | 528.85 / 2,213.11 | 22,125.4 | **11,815 / 13,651** | 7.11 ms / see note* | 557.82 MiB/s / 1.00× |
| Btrfs — Go (default) | 231.85 | 463.21 / 3,918.11 | **30,534.6** | 762 / 5,117 | 13.13 ms / **0 B** | 247.73 MiB/s / 1.00× |
| Btrfs — Go (`-compress zstd`) | 187.72 | 507.37 / 4,375.65 | 28,779.9 | 748 / 5,349 | 11.29 ms / **0 B** | 220.09 MiB/s / **15.28×** |
| Btrfs — C# (default) | 244.64 | 535.88 / 4,373.08 | 19,222.6 | 737 / 5,473 | 12.53 ms / **0 B** | 243.81 MiB/s / 1.00× |
| Btrfs — C# (`-compress zstd`) | 210.43 | 536.02 / 4,459.68 | 21,887.3 | 751 / 5,831 | 13.41 ms / **0 B** | 245.78 MiB/s / **15.28×** |
| Btrfs — Zig (default) | 221.53 | 552.50 / 4,118.25 | 22,219.1 | 624 / 5,868 | 43.73 ms / **0 B** | 217.42 MiB/s / 1.00× |
| Btrfs — Zig (`-compress zstd`) | 189.19 | **559.74** / 4,280.13 | 20,670.0 | 617 / 5,940 | 41.84 ms / 32,768 B | **252.10 MiB/s** / **15.28×** |

*\* Clone space deltas are measured online via `GetDiskFreeSpaceExW` before and after cloning (ReFS uses `FSCTL_DUPLICATE_EXTENTS_TO_FILE` block cloning while immediate `GetDiskFreeSpaceExW` still reports ~32 MiB used; Btrfs uses `IOCTL_BTRFS_CLONE_RANGE`, with `btrfs_zig_zstd` recording 32,768 B volume delta and the other five Btrfs samples recording 0 B). The 15.28× zstd compression ratio (2,195,456 B) in the compressible-write column is measured offline via superblock `BytesUsed` delta (see Report Section 1.3). As a kernel-mode ceiling reference, the native read-only prototype `kernel/btrfskm.sys` reaches 104% of same-VM NTFS hot sequential read (4,832 MiB/s), 105% of 4-thread concurrent read (12,441 MiB/s), and 96.7% of 4K FastIo read (285.6k IOPS) on a 4C/8G VM, and has been verified on live Windows to be natively accepted by `FltMgr` and `fsutil devdrv` as a `Trusted DevDrive` (`FileSystemName="Btrfs"`, strictly opt-in and disabled by default).*

### Feature Matrix

| Capability | `btrfs-win` (Go/C#/Zig) | NTFS | ReFS | ReFS DevDrive |
| --- | :---: | :---: | :---: | :---: |
| Default full data + metadata checksums | ✅ (4 algorithms) | ❌ | Manual opt-in | Manual opt-in |
| Transparent `zstd` / `zlib` / `lzo` compression | ✅ (15.28× measured) | LZNT1 / WOF only | ❌ | ❌ |
| Subvolumes & O(1) RW/RO snapshots | ✅ | ❌ | ❌ | ❌ |
| Extent-metadata Reflink block cloning | ✅ | ❌ | ✅ | ✅ |
| Built-in multi-device RAID0/1/10/1C3/1C4 + `RAID_STRIPE_TREE` | ✅ | External | External | External |
| Online `scrub` / `balance` / `discard` | ✅ | Partial | Partial | Partial |
| Linux 6.18 `send`/`receive`, `squota`, `fs-verity` | ✅ | ❌ | ❌ | ❌ |
| Native lossless Windows/Linux interop | ✅ | Basic RW only | ❌ | ❌ |

**Practical Selection Summary**: When you need lossless bidirectional Linux 6.x interop, default end-to-end silent-corruption protection, high-ratio low-overhead transparent compression (2.4–2.7× faster writes than NTFS `compact /c` while saving 65% more space), subvolume snapshots and reflinks, incremental `send`/`receive` backups, or driver-signing-free VHDX and portable volumes, **`btrfs-win` stands out in both feature completeness and cold/hot read + compressed write efficiency** (across the three languages, Zig has the smallest binary and leads compressed writes and cold reads, C# leads sequential writes and multi-core direct reads, and Go leads 4K random writes with the simplest build). When the primary workload is local high-frequency small-file build caches (creating tens of thousands of tiny files during compilation), **ReFS DevDrive** remains the fastest native kernel-mode option due to WinFsp user-mode transition overhead.

## Quick Start

### 1. Build All Three Engines (Run from Repo Root; Default `oss` Backend, Compile-Time `builtin` Fallback)

```powershell
# Run from the repository root (e.g. Set-Location F:\src\btrfs-win)
$repo = (Get-Location).Path

# Go 1.27.4 (zero-CGO static binary; add -tags builtin_codecs for pure built-in backend)
Push-Location (Join-Path $repo "go")
New-Item -ItemType Directory -Force .\bin | Out-Null
go build -trimpath -ldflags="-s -w" -o .\bin\btrfs-win-go.exe .\cmd\btrfs-win-go
Pop-Location

# C# .NET 11.0.100 NativeAOT (add -p:CodecBackend=builtin -p:HashBackend=builtin for built-in backend)
Push-Location (Join-Path $repo "csharp")
dotnet publish .\src\BtrfsWin.Cli\BtrfsWin.Cli.csproj -c Release -r win-x64 -o .\bin
Pop-Location

# Zig 0.17.1 (add -Dcodec_backend=builtin for pure Zig built-in backend)
Push-Location (Join-Path $repo "zig")
zig build -Doptimize=ReleaseFast
New-Item -ItemType Directory -Force .\bin | Out-Null
Copy-Item .\zig-out\bin\btrfs-win-zig.exe .\bin\btrfs-win-zig.exe -Force
Pop-Location
```

### 2. Unified CLI Commands (Run from Repo Root; Flags Aligned Across Go / C# / Zig)

```powershell
# Format a 2 GiB Windows-native dynamic VHDX (supports -csum crc32c|xxhash|sha256|blake2, comma-separated multi-device RAID, -data/-metadata; optional -vhdx-log for BAT journaling)
.\go\bin\btrfs-win-go.exe mkfs -vhdx -size 2G -label data -force .\data.vhdx

# Create differencing .avhdx disks and physically compact VHDX files (interoperable across all 3 engines and native Windows Mount-DiskImage)
.\go\bin\btrfs-win-go.exe vhdx diff .\data.vhdx .\child.avhdx
.\go\bin\btrfs-win-go.exe vhdx compact .\data.vhdx

# Mount to Windows drive Z: (supports -compress zstd|zlib|lzo, -ro, -discard, -vhdx-log, -part N, -subvol <id|path>, -hide-dot-files, -case-sensitive; NTFS ADS streams enabled by default, disable with -no-streams; opt-in: -acl)
.\go\bin\btrfs-win-go.exe mount -compress zstd .\data.vhdx Z:

# Mount via WinFsp.Net as a UNC network share (no drive letter consumed, visible across elevation boundaries) or mount a specific subvolume as the Windows root \
.\go\bin\btrfs-win-go.exe mount -unc \btrfs\data .\data.vhdx
.\go\bin\btrfs-win-go.exe mount -subvol @work .\data.vhdx Z:

# Inspect MBR/GPT partition tables and access a Btrfs partition by 1-based index (-part N; default 0 auto-detects a single Btrfs partition)
.\go\bin\btrfs-win-go.exe inspect -partitions .\disk.img
.\go\bin\btrfs-win-go.exe ls -part 2 .\disk.img /

# Pure-Windows offline 7-dimension consistency check and safe in-place repair (backup superblocks, redundant mirrors, accounting, Free Space Tree)
.\go\bin\btrfs-win-go.exe check -data .\data.vhdx
.\go\bin\btrfs-win-go.exe check -repair -data .\data.vhdx

# Inspect volume metadata, active codec/hash backends, and runtime-dispatched CPU SIMD instructions
.\go\bin\btrfs-win-go.exe inspect -backends
.\go\bin\btrfs-win-go.exe inspect .\data.vhdx

# Subvolumes, snapshots, and default subvolume switching
.\go\bin\btrfs-win-go.exe subvol create .\data.vhdx /work
.\go\bin\btrfs-win-go.exe subvol snapshot -r .\data.vhdx /work /work-snap1
.\go\bin\btrfs-win-go.exe subvol set-default .\data.vhdx /work

# Maintenance and Linux 6.x ecosystem (scrub / balance / discard / quota / verity / send-receive)
.\go\bin\btrfs-win-go.exe scrub -repair .\data.vhdx
.\go\bin\btrfs-win-go.exe balance -dusage 50 .\data.vhdx
.\go\bin\btrfs-win-go.exe quota enable -simple .\data.vhdx
.\go\bin\btrfs-win-go.exe verity enable .\data.vhdx /work/release.bin
.\go\bin\btrfs-win-go.exe send -proto 2 -compressed .\data.vhdx /work-snap1 .\snap1.btrfs

# Optional: opt-in Windows Defender performance exclusions (never modified automatically; requires elevation and explicit -confirm; reversible anytime with remove)
.\go\bin\btrfs-win-go.exe defender status
.\go\bin\btrfs-win-go.exe defender add -confirm Z:\
.\go\bin\btrfs-win-go.exe defender remove Z:\
```

### 3. Launch the Standalone Web UI (Caddy + Go or C# REST API Control Plane)

The frontend is deployed as standalone static assets without being embedded in the backend binaries. Choose either Go or C# as the REST API control plane (listening on `127.0.0.1:8787` by default, or `-listen 0.0.0.0:8787` when opting into LAN access), and freely switch between the Go, C#, and Zig engines in the UI for formatting, mounting, and maintenance:

```powershell
# Run from the repository root (e.g. Set-Location F:\src\btrfs-win)
# 1) Build static frontend bundle web/dist
Push-Location .\web
bun install
bun run build
Pop-Location

# 2) Terminal 1 (from repo root): start the control-plane API (either Go or C#)
.\go\bin\btrfs-win-go.exe ui -listen 127.0.0.1:8787
# or: .\csharp\bin\btrfs-win-csharp.exe ui -listen 127.0.0.1:8787

# 3) Terminal 2 (from web/): serve web/dist via Caddy and reverse-proxy /api/* to the control plane (default http://127.0.0.1:8080)
Push-Location .\web
caddy run --config .\Caddyfile
Pop-Location
```
