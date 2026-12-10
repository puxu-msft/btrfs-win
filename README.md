English | [简体中文](README.zh.md) | [Benchmarks](BENCHMARK.md)

# btrfs-win

[![CI](https://github.com/puxu-msft/btrfs-win/actions/workflows/ci.yml/badge.svg)](https://github.com/puxu-msft/btrfs-win/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/puxu-msft/btrfs-win)](https://github.com/puxu-msft/btrfs-win/releases)

**Run standard, Linux-compatible Btrfs natively on Windows in pure user mode — no kernel driver signing, no BSOD risk.**

`btrfs-win` provides three feature-aligned WinFsp 2.2 read/write Btrfs engines written in **Go 1.27.4**, **C# (.NET 11.0.100 NativeAOT)**, and **Zig 0.17.1 (`ReleaseFast`)**, together with a shared React 19 + Caddy Web control plane and a native Windows kernel-mode read-only FSD prototype (`kernel/btrfskm.sys`). Store volumes inside Windows-native dynamic or differencing VHDX containers (automatically inheriting host NTFS and BitLocker encryption) or mount raw MBR/GPT partitions and multi-device RAID arrays directly. Outputs from all three engines are cross-verified with WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum` (0 errors), real Linux kernel mounts, and a 3×3 cross-engine `check -data` matrix.

## Why `btrfs-win`?

- **Pure user-mode safety + native VHDX/BitLocker synergy**: Built on WinFsp 2.2 with zero custom kernel code required on the read/write path. Putting Btrfs inside a dynamic `.vhdx` or differencing `.avhdx` lets you keep host NTFS and BitLocker protection while gaining full Btrfs semantics.
- **Zero-disconnect live upgrade (Option D)**: Upgrade binaries or change runtime mount tuning (`-profile`, `-post-sb-sync`, `-compress`, cache sizes) without unmounting the drive or breaking open user file handles. Verified across 2,007 active handles with **13.6–50.6 ms** same-engine I/O pause (`6.4–23.8 ms` across a three-engine `csharp -> go -> zig -> csharp` ring) and automatic rollback on failure.
- **Out-of-the-box Windows integration**: NTFS Alternate Data Streams (ADS) are enabled by default (`user.ads.*` xattrs; opt out via `-no-streams`) for seamless Explorer and SmartScreen compatibility, alongside case-insensitive directory caching (`WinFspDirCaseCache`), UNC shares (`-unc`), symlinks/junctions, and optional NTFS ACL mapping (`-acl`).
- **End-to-end integrity, transparent compression & Reflink**: Full per-sector checksums (`crc32c`, `xxhash`, `sha256`, `blake2b`), transparent `zstd`/`zlib`/`lzo` compression with a 4 KiB entropy micro-probe (100% skip rate on incompressible data, 32× ratio on compressible W2), O(1) subvolume snapshots, and metadata-level Reflink cloning.
- **Explicit COW durability controls & 7-dimension offline repair**: Choose `-post-sb-sync always` (default, per-commit superblock durability) or `on-flush` (fewer flush barriers on high-latency storage), enable `[MS-VHDX]` metadata BAT journaling (`-vhdx-log`; enabled by default in `vhdx compact`, disable via `-no-vhdx-log`), and verify or repair volumes offline with `check [-repair] -data`.
- **Zero-overhead observability**: Emit atomic `metrics.json` snapshots (`-metrics-file`) and throttled operational JSONL event logs (`-event-log`) with lock-free counters.
- **Three interoperable engines + standalone Web UI**: Switch freely among Go, C#, and Zig on the same volume or manage mounts, formatting, and maintenance through the React 19 + Caddy Web UI.

## Which Engine Should I Choose?

All three engines share the same on-disk format, CLI flags, and 3×3 cross-engine `check -data` verification (0 errors). Based on the official `v0.3.4` bare-metal benchmarks ([`BENCHMARK.md`](BENCHMARK.md)):

- **Zig (`btrfs-win-zig.exe`, `4.19 MiB`) — Smallest binary, lowest working set & fastest direct reads + `check -data`**: Compact standalone binary (`4.19 MiB` `amd64` / `3.44 MiB` `arm64`), lowest idle/peak/post-stress working set (`11.3 / 336.8 / 266.4 MiB`), leads incompressible sync writes (`546.7 MiB/s`), both W1/W2 `NO_BUFFERING` direct reads (`1,029.4 / 1,044.9 MiB/s`), concurrent metadata P99 (`17.44 ms` / Max `19.40 ms`), 2,000 small files (`719.6 f/s`), 1,000 CI `Stat` (`78.7 ms`), offline `check -data` (`310.5–324.1 ms`), and cross-engine handoff (`6.44 ms` on `go -> zig`).
- **C# NativeAOT (`btrfs-win-csharp.exe`, `9.33 MiB`) — Fastest `zstd` sync writes, 4T mixed writes & lowest private memory**: Leads `zstd` sync writes (`1,211.0 MiB/s`), 4-thread mixed writes (`576.5 MiB/s`), and idle private memory (`7.1 MiB`), hits `969.0 MiB/s` W1 direct read and `7.82 ms` W3 P99 in the default-Defender pass, checks 100,352 BLAKE2b sectors in `358.9–372.1 ms`, runs 2,007-handle live upgrade in `24.43 ms`, and includes the full REST API control plane (`ui`).
- **Go (`btrfs-win-go.exe`, `10.17 MiB`) — Fastest same-engine live upgrade, zero-CGO builds & built-in Web control plane**: Shortest 2,007-handle live-upgrade pause (`13.62 ms`), fastest rollback (`95.5 ms`), fastest `zstd` compression CPU time (`13.1 ms`), steady concurrent metadata tail latency (`29.66 ms` P99), `1,084.7 / 1,034.3 MiB/s` W2 write/read, and the built-in REST API control plane (`ui`).

See [**`BENCHMARK.md`**](BENCHMARK.md) for the complete three-language dataset (throughput, tail latency, `-post-sb-sync` & `-vhdx-log` overhead, Option D same/cross-engine live upgrade, memory, 3×3 interop, and the cross-filesystem comparison against NTFS, ReFS, ReFS DevDrive, and `kernel/btrfskm.sys`).

## Feature Matrix

| Capability | `btrfs-win` (Go / C# / Zig) | NTFS | ReFS | ReFS DevDrive |
| --- | :---: | :---: | :---: | :---: |
| Default full data + metadata checksums | ✅ (4 algorithms) | ❌ | Manual opt-in | Manual opt-in |
| Transparent `zstd` / `zlib` / `lzo` compression | ✅ (4 KiB entropy probe) | LZNT1 / WOF only | ❌ | ❌ |
| Subvolumes & O(1) RW/RO snapshots | ✅ | ❌ | ❌ | ❌ |
| Extent-metadata Reflink block cloning | ✅ | ❌ | ✅ | ✅ |
| Built-in multi-device RAID0/1/10/1C3/1C4 + `RAID_STRIPE_TREE` | ✅ | External | External | External |
| Online `scrub` / `balance` / `discard` | ✅ | Partial | Partial | Partial |
| Linux 6.18 `send`/`receive`, `squota`, `fs-verity` | ✅ | ❌ | ❌ | ❌ |
| Zero-disconnect live upgrade (open handles preserved) | ✅ (Option D) | ❌ | ❌ | ❌ |
| Native lossless Windows/Linux interop | ✅ | Basic RW only | ❌ | ❌ |

## Quick Start

### 1. Try in 3 Commands with Prebuilt Releases (`amd64` / `arm64`)

1. Install [WinFsp 2.2+](https://winfsp.dev/rel/).
2. Download a standalone single-file binary from [GitHub Releases](https://github.com/puxu-msft/btrfs-win/releases) (`btrfs-win-{go,csharp,zig}-windows-{amd64,arm64}.exe`, verified against `SHA256SUMS.txt`).
3. Create, mount, and (optionally) live-upgrade your volume:

```powershell
# 1) Create a 2 GiB Windows-native dynamic VHDX formatted with Btrfs + BLAKE2b checksums
.\btrfs-win-go-windows-amd64.exe mkfs -vhdx -size 2G -csum blake2 -label data -force .\data.vhdx

# 2) Mount to Z: with SSD profile, zstd compression, default strict durability, and live-upgrade enabled
.\btrfs-win-go-windows-amd64.exe mount -profile ssd -compress zstd .\data.vhdx Z:

# 3) (In another terminal) Live-upgrade or retune the active mount without closing open files
.\btrfs-win-go-windows-amd64.exe upgrade -mount Z: -profile hdd -post-sb-sync always
```

### 2. Common CLI Commands (Aligned Across Go / C# / Zig)

```powershell
# Mount tuning profiles (-profile default|hdd|ssd|low-mem), explicit post-SB durability (-post-sb-sync always|on-flush, default always), and zero-overhead observability
.\btrfs-win-go.exe mount -profile ssd -compress zstd -post-sb-sync always -metrics-file .\metrics.json -event-log .\events.jsonl .\data.vhdx Z:

# Disable NTFS ADS streams (enabled by default), or mount via UNC share / specific subvolume / partition
.\btrfs-win-go.exe mount -no-streams .\data.vhdx Z:
.\btrfs-win-go.exe mount -unc \btrfs\data .\data.vhdx
.\btrfs-win-go.exe mount -subvol @work -part 2 .\disk.img Z:

# Live upgrade with target binary override or rollback verification (-simulate-fail)
.\btrfs-win-go.exe upgrade -mount Z: -exe .\btrfs-win-go-new.exe
.\btrfs-win-go.exe upgrade -mount Z: -simulate-fail

# Differencing .avhdx disks and physical VHDX compaction (BAT write-log journaling is enabled by default; pass -no-vhdx-log to disable)
.\btrfs-win-go.exe vhdx diff .\data.vhdx .\child.avhdx
.\btrfs-win-go.exe vhdx compact .\data.vhdx
.\btrfs-win-go.exe vhdx compact -no-vhdx-log .\data.vhdx

# Inspect partition tables, active SIMD/codec backends, and volume metadata
.\btrfs-win-go.exe inspect -partitions .\disk.img
.\btrfs-win-go.exe inspect -backends
.\btrfs-win-go.exe inspect .\data.vhdx

# Offline 7-dimension consistency check and safe in-place repair
.\btrfs-win-go.exe check -data .\data.vhdx
.\btrfs-win-go.exe check -repair -data .\data.vhdx

# Subvolumes, snapshots, and Linux 6.x maintenance/ecosystem
.\btrfs-win-go.exe subvol create .\data.vhdx /work
.\btrfs-win-go.exe subvol snapshot -r .\data.vhdx /work /work-snap1
.\btrfs-win-go.exe subvol set-default .\data.vhdx /work
.\btrfs-win-go.exe scrub -repair .\data.vhdx
.\btrfs-win-go.exe balance -dusage 50 .\data.vhdx
.\btrfs-win-go.exe quota enable -simple .\data.vhdx
.\btrfs-win-go.exe verity enable .\data.vhdx /work/release.bin
.\btrfs-win-go.exe send -proto 2 -compressed .\data.vhdx /work-snap1 .\snap1.btrfs

# Optional: opt-in Windows Defender exclusions (never changed automatically; requires elevation + explicit -confirm)
.\btrfs-win-go.exe defender status
.\btrfs-win-go.exe defender add -confirm Z:\
.\btrfs-win-go.exe defender remove Z:\
```

### 3. Build from Source (Default `oss` Backend, Compile-Time `builtin` Fallback)

```powershell
# Run from the repository root
$repo = (Get-Location).Path

# Go 1.27.4 (zero-CGO static binary; add -tags builtin_codecs for pure built-in backend)
Push-Location (Join-Path $repo "go")
New-Item -ItemType Directory -Force .\bin | Out-Null
go build -trimpath -ldflags="-s -w" -o .\bin\btrfs-win-go.exe .\cmd\btrfs-win-go
Pop-Location

# C# .NET 11.0.100 NativeAOT (requires MSVC BuildTools; add -p:CodecBackend=builtin -p:HashBackend=builtin for built-in backend)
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

### 4. Standalone Web UI (Caddy + Go or C# Control Plane)

The Web UI is distributed as standalone static assets (`btrfs-win-web-dist.zip` in Releases, or built from `web/`). Run either Go or C# as the local REST API control plane (`127.0.0.1:8787` by default) and orchestrate all three engines from the browser:

```powershell
# 1) Build web/dist (or extract btrfs-win-web-dist.zip from Releases)
Push-Location .\web
bun install
bun run build
Pop-Location

# 2) Terminal 1 (repo root): start the control-plane API (Go or C#)
.\go\bin\btrfs-win-go.exe ui -listen 127.0.0.1:8787
# or: .\csharp\bin\btrfs-win-csharp.exe ui -listen 127.0.0.1:8787

# 3) Terminal 2 (web/): serve static assets and reverse-proxy /api/* via Caddy (default http://127.0.0.1:8080)
Push-Location .\web
caddy run --config .\Caddyfile
Pop-Location
```

## Repository Layout

| Path | Description |
| --- | --- |
| `go/` | Go 1.27.4 zero-CGO Btrfs engine, native `mkfs` / full `[MS-VHDX]`, WinFsp 2.2 frontend (Option D live upgrade), and REST API v1 control plane |
| `csharp/` | C# .NET 11.0.100 NativeAOT (`avx` baseline) Btrfs engine, native `mkfs` / full `[MS-VHDX]`, WinFsp 2.2 frontend (Option D live upgrade), and REST API v1 control plane |
| `zig/` | Zig 0.17.1 `ReleaseFast` Btrfs engine, native `mkfs` / full `[MS-VHDX]`, and WinFsp 2.2 frontend (Option D live upgrade) |
| `web/` | React 19 + TypeScript + Vite standalone Web management UI and `Caddyfile` |
| `kernel/` | Windows x64 native kernel-mode read-only Btrfs FSD prototype (`btrfskm.sys`, ceiling reference and native DevDrive validation) |
| `tests/` | Scenario-based contract harness (`tests/contract/`), unified benchmark runner (`tests/benchmarks/`), and shared acceptance/interop suites |
| `BENCHMARK.md` / `BENCHMARK.zh.md` | Consolidated `v0.3.4` three-language benchmarks, Defender A/B & external bottleneck attribution, durability/live-upgrade measurements, and cross-filesystem reference vs NTFS / ReFS / DevDrive / `kernel/btrfskm.sys` |
