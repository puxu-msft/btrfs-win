const std = @import("std");
const Backend = enum { oss, builtin };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_model = .baseline } });
    const optimize = b.standardOptimizeOption(.{});
    const codec = b.option(Backend, "codec_backend", "Extent codecs: oss (default) or builtin") orelse .oss;
    const hash = b.option(Backend, "hash_backend", "XXHash64: oss (default) or builtin") orelse codec;

    const lib_mod = b.addModule("btrfs_win", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const backend_options = b.addOptions();
    backend_options.addOption(Backend, "codec_backend", codec);
    backend_options.addOption(Backend, "hash_backend", hash);
    lib_mod.addOptions("backend_options", backend_options);
    if (codec == .oss) {
        if (b.lazyDependency("zstd", .{})) |dep| addZstd(lib_mod, dep, target);
        if (b.lazyDependency("zlib_ng", .{})) |dep| addZlib(b, lib_mod, dep, target);
        if (b.lazyDependency("minilzo", .{})) |dep| {
            const root = dep.path("");
            lib_mod.addIncludePath(root);
            lib_mod.addCSourceFiles(.{ .root = root, .files = &.{"minilzo.c"}, .flags = &.{"-O3"} });
            lib_mod.addCSourceFile(.{ .file = b.path("src/btrfs/lzo_adapter.c"), .flags = &.{"-O3"} });
        }
    }
    if (hash == .oss) {
        if (b.lazyDependency("xxhash", .{})) |dep| {
            lib_mod.addCSourceFiles(.{
                .root = dep.path(""),
                .files = &.{"xxhash.c"},
                .flags = &.{ "-O3", "-DXXH_NO_XXH3" },
            });
        }
    }
    lib_mod.link_libc = codec == .oss or hash == .oss;
    if (target.result.cpu.arch == .x86_64) {
        lib_mod.addObject(b.addObject(.{
            .name = "btrfs-avx2",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/btrfs/sha256_avx2.zig"),
                .target = isaTarget(b, target, &.{.avx2}),
                .optimize = optimize,
            }),
            .use_llvm = true,
        }));
        lib_mod.addObject(b.addObject(.{
            .name = "btrfs-blake2b-avx2",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/btrfs/blake2b_avx2.zig"),
                .target = isaTarget(b, target, &.{.avx2}),
                .optimize = optimize,
            }),
            .use_llvm = true,
        }));
    }

    const exe = b.addExecutable(.{
        .name = "btrfs-win-zig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "btrfs_win", .module = lib_mod },
            },
        }),
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run btrfs-win-zig CLI");
    run_step.dependOn(&run_cmd.step);

    const mod_tests = b.addTest(.{
        .root_module = lib_mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    // Force test binary re-execution even on warm Zig cache hits so CI test-floor verification always observes output.
    run_mod_tests.has_side_effects = true;
    if (b.option([]const u8, "test_cwd", "Test working directory for isolated fixtures and scratch images")) |path| {
        run_mod_tests.setCwd(.{ .cwd_relative = path });
    }

    const test_step = b.step("test", "Run unit, golden RO, RW, stress, and WinFsp ABI tests");
    test_step.dependOn(&run_mod_tests.step);

    const test_build_step = b.step("test-build", "Compile the test suite without running (for cross-target CI verification)");
    test_build_step.dependOn(&mod_tests.step);

    const bench_exe = b.addExecutable(.{
        .name = "btrfs-win-zig-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "btrfs_win", .module = lib_mod },
            },
        }),
    });
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.addPassthruArgs();
    const bench_step = b.step("bench", "Run local Phase 3 microbenchmarks");
    bench_step.dependOn(&run_bench.step);
}

fn isaTarget(b: *std.Build, target: std.Build.ResolvedTarget, features: []const std.Target.x86.Feature) std.Build.ResolvedTarget {
    var query = target.query;
    query.cpu_arch = .x86_64;
    query.cpu_model = .baseline;
    query.cpu_features_add = std.Target.x86.featureSet(features);
    query.cpu_features_sub = .empty;
    return b.resolveTargetQuery(query);
}

fn addZstd(mod: *std.Build.Module, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget) void {
    const root = dep.path("lib");
    const x86 = target.result.cpu.arch == .x86_64;
    mod.addCSourceFiles(.{
        .root = root,
        .files = &.{
            "common/debug.c",                      "common/entropy_common.c",
            "common/error_private.c",              "common/fse_decompress.c",
            "common/xxhash.c",                     "common/zstd_common.c",
            "compress/fse_compress.c",             "compress/hist.c",
            "compress/huf_compress.c",             "compress/zstd_compress.c",
            "compress/zstd_compress_literals.c",   "compress/zstd_compress_sequences.c",
            "compress/zstd_compress_superblock.c", "compress/zstd_double_fast.c",
            "compress/zstd_fast.c",                "compress/zstd_lazy.c",
            "compress/zstd_ldm.c",                 "compress/zstd_opt.c",
            "compress/zstd_preSplit.c",            "decompress/huf_decompress.c",
            "decompress/zstd_ddict.c",             "decompress/zstd_decompress.c",
            "decompress/zstd_decompress_block.c",
        },
        .flags = if (x86)
            &.{ "-O3", "-DDYNAMIC_BMI2=1" }
        else
            &.{ "-O3", "-DZSTD_DISABLE_ASM" },
    });
    if (x86) mod.addCSourceFiles(.{
        .root = root,
        .files = &.{"decompress/huf_decompress_amd64.S"},
        .flags = &.{"-DDYNAMIC_BMI2=1"},
    });
}

fn addZlib(b: *std.Build, mod: *std.Build.Module, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget) void {
    const root = dep.path("");
    const header = b.addConfigHeader(.{
        .style = .{ .cmake = root.path(b, "zlib.h.in") },
        .include_path = "zlib.h",
    }, .{ .ZLIB_SYMBOL_PREFIX = "" });
    mod.addConfigHeader(header);
    const headers = b.addWriteFiles();
    _ = headers.addCopyFile(root.path(b, "zconf.h.in"), "zconf.h");
    _ = headers.addCopyFile(root.path(b, "zlib_name_mangling.h.empty"), "zlib_name_mangling.h");
    mod.addIncludePath(headers.getDirectory());
    mod.addIncludePath(root);
    const x86 = target.result.cpu.arch == .x86_64 and target.result.abi != .msvc;
    const base = [_][]const u8{ "-O3", "-DZLIB_COMPAT", "-DWITH_ALL_FALLBACKS", "-DHAVE_ATTRIBUTE_ALIGNED", "-DHAVE_BUILTIN_CTZ", "-DHAVE_BUILTIN_CTZLL", "-DHAVE_BUILTIN_ASSUME_ALIGNED" };
    const flags: []const []const u8 = if (x86)
        &(base ++ [_][]const u8{ "-DX86_FEATURES", "-DHAVE_CPUID_GNU", "-DX86_SSE2", "-DX86_SSSE3", "-DX86_SSE42", "-DX86_PCLMULQDQ_CRC", "-DX86_AVX2" })
    else
        &base;
    mod.addCSourceFiles(.{
        .root = root,
        .files = &.{
            "adler32.c",                   "compress.c",                  "crc32.c",
            "crc32_braid_comb.c",          "deflate.c",                   "deflate_fast.c",
            "deflate_huff.c",              "deflate_medium.c",            "deflate_quick.c",
            "deflate_rle.c",               "deflate_slow.c",              "deflate_stored.c",
            "functable.c",                 "infback.c",                   "inflate.c",
            "inftrees.c",                  "insert_string.c",             "insert_string_roll.c",
            "trees.c",                     "uncompr.c",                   "zutil.c",
            "cpu_features.c",              "arch/generic/adler32_c.c",    "arch/generic/adler32_fold_c.c",
            "arch/generic/chunkset_c.c",   "arch/generic/compare256_c.c", "arch/generic/crc32_braid_c.c",
            "arch/generic/crc32_fold_c.c", "arch/generic/slide_hash_c.c",
        },
        .flags = flags,
    });
    if (x86) {
        const impl = [_]struct { files: []const []const u8, isa: []const std.Target.x86.Feature }{
            .{ .files = &.{ "x86_features.c", "chunkset_sse2.c", "chorba_sse2.c", "compare256_sse2.c", "slide_hash_sse2.c" }, .isa = &.{} },
            .{ .files = &.{ "adler32_ssse3.c", "chunkset_ssse3.c" }, .isa = &.{.ssse3} },
            .{ .files = &.{"adler32_sse42.c"}, .isa = &.{.sse4_2} },
            .{ .files = &.{"crc32_pclmulqdq.c"}, .isa = &.{ .sse4_2, .pclmul } },
            .{ .files = &.{ "adler32_avx2.c", "chunkset_avx2.c", "compare256_avx2.c", "slide_hash_avx2.c" }, .isa = &.{.avx2} },
        };
        for (impl, 0..) |item, i| {
            const isa_mod = b.createModule(.{
                .target = isaTarget(b, target, item.isa),
                .optimize = .ReleaseFast,
                .link_libc = true,
            });
            isa_mod.addConfigHeader(header);
            isa_mod.addIncludePath(headers.getDirectory());
            isa_mod.addIncludePath(root);
            isa_mod.addCSourceFiles(.{ .root = root.path(b, "arch/x86"), .files = item.files, .flags = flags });
            mod.linkLibrary(b.addLibrary(.{ .name = b.fmt("zlib-ng-isa-{d}", .{i}), .root_module = isa_mod, .linkage = .static }));
        }
    }
}
