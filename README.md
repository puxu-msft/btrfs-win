**English** · [简体中文](README.zh.md) | **Overview** · [User Guide](docs/user-guide.md) · [Architecture](docs/architecture.md) · [vs WinBtrfs](docs/vs-winbtrfs.md) · [Benchmarks](BENCHMARK.md)

# btrfs-win

[![CI](https://github.com/puxu-msft/btrfs-win/actions/workflows/ci.yml/badge.svg)](https://github.com/puxu-msft/btrfs-win/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/puxu-msft/btrfs-win)](https://github.com/puxu-msft/btrfs-win/releases)

**Linux-compatible Btrfs data volumes on Windows in user mode — zero custom kernel code on the read/write path, bridged via signed WinFsp 2.2.**

`btrfs-win` provides three interoperable user-mode read/write Btrfs engines in **Go 1.27.4**, **C# (.NET 11.0.100 NativeAOT)**, and **Zig 0.17.1 (`ReleaseFast`)**, paired with a local React 19 + Caddy Web control plane. Store volumes inside Windows-native dynamic or differencing `[MS-VHDX]` containers (automatically inheriting host NTFS and BitLocker encryption at rest) or mount raw MBR/GPT partitions and multi-device RAID arrays directly. Outputs from all three engines are cross-verified with a 3×3 cross-engine `check -data` matrix, WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum`, and real Linux kernel mounts.

> **Scope note**: Mounting requires installing the signed [WinFsp 2.2+](https://winfsp.dev/rel/) driver (`btrfs-win` itself adds no custom kernel driver on the read/write path). The separate `kernel/btrfskm.sys` directory is an x64 single-device CRC32C **read-only** research prototype; it is not shipped in official Releases and is not a Microsoft-supported writable Dev Drive.

## Why `btrfs-win`?

- **User-mode isolation + native VHDX & BitLocker synergy**: Btrfs parsing, checksumming, compression, and COW transactions run entirely in user mode, keeping engine faults isolated to the mount process. Native `[MS-VHDX]` 1.0 support lets you create dynamic `.vhdx` and differencing `.avhdx` volumes on an existing BitLocker-protected NTFS drive—with BAT write journaling and offline `vhdx compact`—without repartitioning physical disks.
- **Modern Linux 6.x format coverage + pure-Windows offline repair**: Supports `RAID_STRIPE_TREE` (Linux 6.18 headerless layout), Simple Quota (`squota`), `send`/`receive` v1 & v2 (including compressed `ENCODED_WRITE`), SHA-256 `fs-verity`, and offline `check [-repair] -data` directly on Windows.
- **Handle-preserving live upgrade & cross-engine switching**: Upgrade the binary, retune runtime options (`-profile`, `-post-sb-sync`, `-compress`, caches), or hand off a live drive letter across Go, C#, and Zig without unmounting or breaking open file handles (`13.1–19.6 ms` same-engine / `10.2–21.8 ms` cross-engine I/O pause, with automatic rollback on failure).
- **End-to-end integrity, transparent compression & snapshots**: Per-sector checksums (`crc32c`, `xxhash`, `sha256`, `blake2b`), transparent `zstd`/`zlib`/`lzo` compression with a 4 KiB entropy probe that skips incompressible data automatically, O(1) subvolume snapshots, and metadata-level Reflink cloning.
- **Explicit durability, observability & local Web UI**: Independent Btrfs (`-post-sb-sync always|on-flush`, default strict `always`) and VHDX (`-vhdx-log`) durability controls, atomic `metrics.json` snapshots, JSONL `-event-log`, and a local loopback React 19 + Caddy Web control plane.
- **Out-of-the-box Windows semantics**: NTFS Alternate Data Streams (`user.ads.<name>` by default; opt-in WinBtrfs v1.10 compatible `user.<stream>` via `-ads-layout winbtrfs` + offline `ads inspect|migrate`), bounded case-insensitive directory caching, UNC mounts (`-unc`), symlinks/junctions, opt-in NT ACL persistence (`-acl`), and declarative `WinFsp.Launcher` service mounting (`launcher`).

## When to Choose `btrfs-win` vs Alternatives

| Your Goal | Recommended Option | Why |
| --- | --- | --- |
| Portable Btrfs data volumes in dynamic/differencing VHDX (reusing host BitLocker), Linux 6.x features (`RAID_STRIPE_TREE`, `squota`, `send v2`, `fs-verity`), no custom kernel FSD, or live-upgradable mounts | **`btrfs-win`** | User-mode isolation via signed WinFsp 2.2, native `[MS-VHDX]` lifecycle, three cross-verified engines, pure-Windows offline `check -repair`, and scriptable/Web automation. |
| Auto-discovering physical Linux Btrfs partitions via PnP, Explorer property sheets, online `scrub`/`balance` on mounted volumes, or existing RAID5/6 arrays | [**`WinBtrfs`**](docs/vs-winbtrfs.md) | Mature native Windows kernel FSD (`btrfs.sys`) with `shellbtrfs.dll` integration, SID↔UID registry mappings, and parity RAID support. |
| Windows OS boot drive or heavy local build caches creating tens of thousands of tiny files | **NTFS / ReFS Dev Drive** | `btrfs-win` does not boot Windows, and extreme tiny-file bursts are bounded by WinFsp user-mode IPC overhead. |

See [**`docs/vs-winbtrfs.md`**](docs/vs-winbtrfs.md) for the full source-verified comparison and dual-driver interoperability rules.

## Which Engine Should I Choose?

All three engines share the exact same on-disk format and CLI contract and can mount, verify, or take over each other's volumes. Summary from `v0.3.5` bare-metal NVMe benchmarks with Windows Defender real-time protection ON ([`BENCHMARK.md`](BENCHMARK.md)):

| Engine (`windows-amd64`) | Size | Web API (`ui`) | Standout Strengths |
| --- | ---: | :---: | --- |
| **Go** (`btrfs-win-go.exe`) | 10.17 MiB | ✅ | Balanced general default; fastest unbuffered direct reads (`895.8–914.8 MiB/s`), highest 4-thread concurrent writes (`520.2 MiB/s`), zero-CGO builds. |
| **C# NativeAOT** (`btrfs-win-csharp.exe`) | 9.33 MiB | ✅ | Fastest Zstd sync writes (`1,081.3 MiB/s`), small-file creation (`595.5 files/s`), case-insensitive `Stat` (`93.2 ms`), shortest same-engine live-upgrade pause (`13.12 ms`), lowest idle private memory (`7.2 MiB`). |
| **Zig** (`btrfs-win-zig.exe`) | **4.20 MiB** | ❌ (managed via Go/C# `ui`) | Smallest binary (`3.45 MiB` `arm64`), lowest idle/peak/post-stress working set (`11.4 / 303.1 / 235.7 MiB`), fastest incompressible sync writes (`503.0 MiB/s`), tightest concurrent metadata tail latency (`19.57 ms` P99, zero slow rounds), fastest cross-engine takeover (`10.23 ms`). |

## Quick Start (3 Commands)

1. Install [**WinFsp 2.2+**](https://winfsp.dev/rel/).
2. Download a single-file binary from [**GitHub Releases**](https://github.com/puxu-msft/btrfs-win/releases) (`btrfs-win-{go,csharp,zig}-windows-{amd64,arm64}.exe`, checksums in `SHA256SUMS.txt`).
3. Format, mount, and optionally live-retune or switch engines without unmounting:

```powershell
# 1) Create a 2 GiB Windows-native dynamic VHDX formatted with Btrfs + BLAKE2b checksums
.\btrfs-win-go-windows-amd64.exe mkfs -vhdx -size 2G -csum blake2 -label data -force .\data.vhdx

# 2) Mount to Z: with SSD tuning profile, transparent Zstd compression, and default strict durability
.\btrfs-win-go-windows-amd64.exe mount -profile ssd -compress zstd .\data.vhdx Z:

# 3) (In another terminal) Live-upgrade, retune, or switch engines without closing open files
.\btrfs-win-go-windows-amd64.exe upgrade -mount Z: -profile hdd -post-sb-sync always
```

For differencing `.avhdx` chains, `vhdx compact`, raw MBR/GPT partitions (`-part`), multi-device RAID, subvolumes/snapshots, `squota`, `fs-verity`, `send`/`receive`, offline `check -repair`, local Web UI deployment, opt-in Defender exclusions, and building from source, see the [**User & Operations Guide**](docs/user-guide.md).

## Capability Snapshot

| Capability | `btrfs-win` (Go / C# / Zig) | NTFS | ReFS / ReFS Dev Drive |
| --- | :---: | :---: | :---: |
| Default full data + metadata checksums | ✅ (4 algorithms) | ❌ | Manual opt-in (off by default on Dev Drive) |
| Transparent `zstd` / `zlib` / `lzo` compression | ✅ (4 KiB entropy probe) | LZNT1 / WOF only | ❌ |
| Subvolumes & O(1) RW/RO snapshots | ✅ | ❌ | ❌ |
| Extent-metadata Reflink cloning | ✅ | ❌ | ✅ |
| Multi-device RAID0/1/10/1C3/1C4 + `RAID_STRIPE_TREE` | ✅ (no RAID5/6) | External | External |
| `scrub` / `balance` / `discard` & offline `check` | Online `mount -discard`; unmounted `scrub`/`balance`/`discard`/`check -repair` | Partial | Partial |
| Linux 6.18 `send`/`receive` v1 & v2, `squota`, `fs-verity` | ✅ | ❌ | ❌ |
| Handle-preserving live upgrade & cross-engine handoff | ✅ | ❌ | ❌ |
| Native Linux/Windows bidirectional volume interop | ✅ | Basic RW only | ❌ |

## Documentation & Repository Layout

### Documentation Layers

| Layer | Document | What You'll Find |
| --- | --- | --- |
| **L1 Overview** | `README.md` / [`README.zh.md`](README.zh.md) | 3-minute positioning, engine picker, and Quick Start |
| **L2 Selection** | [**`docs/vs-winbtrfs.md`**](docs/vs-winbtrfs.md) / [`docs/vs-winbtrfs.zh.md`](docs/vs-winbtrfs.zh.md) | Source-verified comparison with `maharmstone/btrfs` (WinBtrfs), scenario guide, and dual-driver interop caveats |
| **L3 Operations** | [**`docs/user-guide.md`**](docs/user-guide.md) / [`docs/user-guide.zh.md`](docs/user-guide.zh.md) | Verified CLI reference, VHDX/raw/RAID workflows, tuning profiles, live upgrade, durability, offline `check`, Web UI, and known limits |
| **L4 Architecture & Evidence** | [**`docs/architecture.md`**](docs/architecture.md) / [`docs/architecture.zh.md`](docs/architecture.zh.md) · [**`BENCHMARK.md`**](BENCHMARK.md) / [`BENCHMARK.zh.md`](BENCHMARK.zh.md) | Layered stack, live-upgrade protocol, codec/hash backends, CI/contract/Linux 6.18 verification, `kernel/btrfskm.sys` prototype scope, and full bare-metal + cross-FS benchmarks |

### Repository Layout

| Path | Description |
| --- | --- |
| `go/` | Go 1.27.4 zero-CGO Btrfs engine, native `mkfs` / `[MS-VHDX]`, WinFsp 2.2 frontend (with handle-preserving live upgrade), and REST API v1 control plane |
| `csharp/` | C# .NET 11.0.100 NativeAOT Btrfs engine, native `mkfs` / `[MS-VHDX]`, WinFsp 2.2 frontend (with handle-preserving live upgrade), and REST API v1 control plane |
| `zig/` | Zig 0.17.1 `ReleaseFast` Btrfs engine, native `mkfs` / `[MS-VHDX]`, and WinFsp 2.2 frontend (with handle-preserving live upgrade); see [`zig/README.md`](zig/README.md) for backend & distribution details |
| `web/` | React 19 + TypeScript + Vite standalone Web management UI and local loopback `Caddyfile` |
| `kernel/` | Standalone Windows x64 single-device CRC32C **read-only** kernel FSD prototype (`btrfskm.sys`; not part of official read/write Releases) |
| `tests/` | Black-box contract harness (`tests/contract/`), unified benchmark runner (`tests/benchmarks/`), and Linux 6.18 interop suites |
| `docs/` | Multi-layer bilingual documentation (`vs-winbtrfs`, `user-guide`, `architecture`) |
