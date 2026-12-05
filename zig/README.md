# Zig backend selection

Build with Zig 0.17.1 from this directory. The default `oss` build statically links Zstd 1.6.0, zlib-ng 2.3.3 (zlib compatibility API), miniLZO 2.10, and xxHash 0.8.4. CRC32C, SHA-256, and BLAKE2b-256 are shared Zig implementations. `-Dcodec_backend=builtin` selects the original Zig codecs and defaults the hash backend to `builtin` as well. Use `-Dhash_backend=oss|builtin` to override XXHash64 independently.

```powershell
zig build -Doptimize=ReleaseFast -p .
.\bin\btrfs-win-zig.exe inspect -backends
zig build test -Doptimize=ReleaseSafe -Dcodec_backend=oss
zig build test -Doptimize=ReleaseSafe -Dcodec_backend=builtin
zig build bench -Doptimize=ReleaseFast -Dcodec_backend=oss -- -backends
zig build bench -Doptimize=ReleaseFast -Dcodec_backend=builtin -- -backends
```

The default x86-64 target is baseline, not native. CPU features displayed by `inspect -backends` are usable on the host; not every reported ISA is selected by a codec. Zstd dispatches BMI2 at runtime, zlib-ng dispatches up to AVX2, and Zig dispatches the PCLMULQDQ CRC32C combine and eight-page AVX2 SHA-256 separately. AVX-512 is not used by these paths.

For isolated integration tests, `-Dtest_cwd=<directory>` sets the working directory used by the test process. Existing tests expect Linux-generated golden images at `..\tests\fixtures`, the oracle scripts at `..\tests`, and write their own scratch images under `..\tmp`, relative to that working directory. Generate fixtures with `tests/generate_golden.sh` on Linux or WSL2, and run different backend suites serially if they share a test working directory.

**Distribution:** The default binary includes GPL-2.0-or-later miniLZO. Review the corresponding-source and license obligations before redistributing it. The fully `builtin` build does not link any of these C libraries.
