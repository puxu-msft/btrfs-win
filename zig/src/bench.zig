const std = @import("std");
const Io = std.Io;
const bw = @import("btrfs_win");
const blockdev = bw.blockdev;
const vhdx = bw.vhdx;
const btrfs = bw.btrfs;

extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceFrequency(lpFrequency: *i64) callconv(.winapi) i32;

const Timer = struct {
    freq: f64,
    start: i64,

    fn begin() Timer {
        var f: i64 = 1;
        var s: i64 = 0;
        _ = QueryPerformanceFrequency(&f);
        _ = QueryPerformanceCounter(&s);
        return .{ .freq = @floatFromInt(f), .start = s };
    }

    fn elapsedSec(self: Timer) f64 {
        var now: i64 = 0;
        _ = QueryPerformanceCounter(&now);
        return @as(f64, @floatFromInt(now - self.start)) / self.freq;
    }

    fn elapsedMs(self: Timer) f64 {
        return self.elapsedSec() * 1000.0;
    }
};

fn fillPattern(buf: []u8, seed: u64) void {
    var s = seed ^ 0x9e3779b97f4a7c15;
    var i: usize = 0;
    while (i + 8 <= buf.len) : (i += 8) {
        s ^= s >> 12;
        s ^= s << 25;
        s ^= s >> 27;
        std.mem.writeInt(u64, buf[i..][0..8], s *% 0x2545F4914F6CDD1D, .little);
    }
}

fn rate(bytes: usize, seconds: f64) f64 {
    return @as(f64, @floatFromInt(bytes)) / (seconds * 1024 * 1024);
}

fn benchBackends(alloc: std.mem.Allocator, out: *Io.Writer) !void {
    const comp = btrfs.compress;
    const csum = btrfs.csum;
    const c = btrfs.constants;
    var features: [256]u8 = undefined;
    try out.print("codec={s} hash={s} CPU={s}\n", .{
        @tagName(comp.codec_backend), @tagName(csum.hash_backend), btrfs.cpu_features.get().formatActive(&features),
    });
    var payload: [128 * 1024]u8 = undefined;
    var entropy: [8192]u8 = undefined;
    fillPattern(&entropy, 0x173ab);
    for (0..payload.len / 128) |i| {
        const line = payload[i * 128 ..][0..128];
        @memset(line, ' ');
        _ = try std.fmt.bufPrint(line, "file={d:0>5} type=application/octet-stream profile=default sector=4096", .{i});
        @memcpy(line[104..112], entropy[i * 8 ..][0..8]);
    }
    for ([_]u8{ c.compress_zstd, c.compress_zlib, c.compress_lzo }) |algo| {
        const encoded = try comp.compressExtent(alloc, algo, &payload, 4096);
        defer alloc.free(encoded);
        const n = 3000;
        const enc = Timer.begin();
        for (0..n) |_| {
            const result = try comp.compressExtent(alloc, algo, &payload, 4096);
            std.mem.doNotOptimizeAway(result.ptr);
            alloc.free(result);
        }
        const enc_sec = enc.elapsedSec();
        const dec = Timer.begin();
        for (0..n) |_| {
            const result = try comp.decompressExtent(alloc, algo, encoded, payload.len, 4096);
            std.mem.doNotOptimizeAway(result.ptr);
            alloc.free(result);
        }
        const dec_sec = dec.elapsedSec();
        try out.print("{s}: {d} B ({d:.2}x), encode {d:.1} MiB/s, decode {d:.1} MiB/s\n", .{
            comp.compressAlgoName(algo),
            encoded.len,
            @as(f64, @floatFromInt(payload.len)) / @as(f64, @floatFromInt(encoded.len)),
            rate(n * payload.len, enc_sec),
            rate(n * payload.len, dec_sec),
        });
    }

    const HashBench = struct {
        fn run(writer: *Io.Writer, comptime label: []const u8, comptime hash: anytype, bytes: []const u8) !void {
            const n = 250_000;
            const begin = Timer.begin();
            for (0..n) |_| {
                std.mem.doNotOptimizeAway(bytes.ptr);
                std.mem.doNotOptimizeAway(hash(bytes));
            }
            const seconds = begin.elapsedSec();
            try writer.print("{s}: {d:.1} MiB/s, {d:.1} ns/{d} B\n", .{ label, rate(n * bytes.len, seconds), seconds * 1e9 / n, bytes.len });
        }
    };
    try HashBench.run(out, "CRC32C dispatch (4 KiB)", csum.crc32c, payload[0..4096]);
    try HashBench.run(out, "CRC32C tables (4 KiB)", csum.crc32cTableCombine, payload[0..4096]);
    try HashBench.run(out, "CRC32C dispatch (16 KiB)", csum.crc32c, payload[0..16384]);
    try HashBench.run(out, "CRC32C tables (16 KiB)", csum.crc32cTableCombine, payload[0..16384]);
    try HashBench.run(out, "XXHash64 (4 KiB)", csum.xxhash64, payload[0..4096]);

    const ByteBench = struct {
        fn allZeroStd(bytes: []const u8) bool {
            return std.mem.allEqual(u8, bytes, 0);
        }

        fn lastBitmapSet(bytes: []const u8) ?usize {
            return btrfs.simd_bytes.nextBitmapSet(bytes, 0);
        }

        fn lastBitmapSetScalar(bytes: []const u8) ?usize {
            for (bytes, 0..) |byte, i| {
                if (byte != 0) return i * 8 + @ctz(byte);
            }
            return null;
        }

        fn lowerScalar(src: []const u8, dst: []u8) void {
            for (src, dst) |byte, *out_byte| out_byte.* = std.ascii.toLower(byte);
        }
    };
    var zero: [4096]u8 = @splat(0);
    try HashBench.run(out, "Zero scan SSE2", btrfs.simd_bytes.allZero, &zero);
    try HashBench.run(out, "Zero scan std", ByteBench.allZeroStd, &zero);
    zero[255] = 128;
    try HashBench.run(out, "Bitmap search SSE2", ByteBench.lastBitmapSet, zero[0..256]);
    try HashBench.run(out, "Bitmap search scalar", ByteBench.lastBitmapSetScalar, zero[0..256]);
    var lowered: [255]u8 = undefined;
    inline for (.{ .{ "ASCII fold SSE2", btrfs.simd_bytes.lowerAscii }, .{ "ASCII fold baseline loop", ByteBench.lowerScalar } }) |entry| {
        const n = 250_000;
        const begin = Timer.begin();
        for (0..n) |_| {
            std.mem.doNotOptimizeAway(&payload);
            entry[1](payload[0..lowered.len], &lowered);
            std.mem.doNotOptimizeAway(&lowered);
        }
        const seconds = begin.elapsedSec();
        try out.print("{s}: {d:.1} MiB/s, {d:.1} ns/{d} B\n", .{
            entry[0], rate(n * lowered.len, seconds), seconds * 1e9 / n, lowered.len,
        });
    }

    var output: [8][32]u8 = undefined;
    const pages: *const [8][4096]u8 = @ptrCast(payload[0 .. 8 * 4096]);
    inline for (.{
        .{ "SHA-256 dispatch", csum.sha256Pages },
        .{ "SHA-256 std scalar", csum.sha256PagesScalar },
        .{ "BLAKE2b dispatch", csum.blake2bPages },
        .{ "BLAKE2b std scalar", csum.blake2bPagesScalar },
    }) |entry| {
        const n = 12_000;
        const begin = Timer.begin();
        for (0..n) |_| {
            std.mem.doNotOptimizeAway(pages);
            entry[1](pages, &output);
            std.mem.doNotOptimizeAway(&output);
        }
        const seconds = begin.elapsedSec();
        try out.print("{s}: {d:.1} MiB/s, {d:.1} ns/page (8 pages/call)\n", .{
            entry[0], rate(n * 8 * 4096, seconds), seconds * 1e9 / (8 * n),
        });
    }
}

fn benchVhdxLog(alloc: std.mem.Allocator, io: Io, out: *Io.Writer) !void {
    try Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-vhdx-bench");
    const mib: u64 = 1024 * 1024;
    const disk_size: u64 = 128 * mib;
    const block_count: usize = 32; // 32 x 2 MiB = 64 MiB newly allocated blocks (32 BAT allocations)
    const block_stride: u64 = 2 * mib;

    const chunk_64k = try alloc.alloc(u8, 64 * 1024);
    defer alloc.free(chunk_64k);
    fillPattern(chunk_64k, 0x56484458);

    try out.print("=== [MS-VHDX] Dynamic Block-Alloc Write Microbenchmark ({d} x 2 MiB = {d} MiB) ===\n", .{
        block_count,
        block_count * 2,
    });

    inline for (.{ .{ "default (log=off)", false }, .{ "-vhdx-log (log=on) ", true } }) |mode| {
        const label = mode[0];
        const use_log = mode[1];
        const path = if (use_log) "..\\tmp\\zig-vhdx-bench\\bench_log_on.vhdx" else "..\\tmp\\zig-vhdx-bench\\bench_log_off.vhdx";
        defer Io.Dir.cwd().deleteFile(io, path) catch {};

        try vhdx.create(alloc, path, disk_size, false, true);

        // 1. Metadata-heavy allocation path: 32 x 64 KiB writes touching 32 distinct 2 MiB blocks (triggers 32 BAT allocations)
        const t_alloc = Timer.begin();
        {
            var d = try vhdx.VhdxDevice.openWithOptions(alloc, path, false, .{ .enable_log_journal = use_log });
            defer d.close();
            const dev = d.device();
            for (0..block_count) |i| {
                _ = try dev.writeAt(chunk_64k, @as(u64, i) * block_stride);
            }
            try dev.sync();
        }
        const alloc_sec = t_alloc.elapsedSec();

        // 2. Steady-state overwrite path on already-allocated blocks: 32 MiB sequential (512 x 64 KiB) + sync
        const t_seq = Timer.begin();
        {
            var d = try vhdx.VhdxDevice.openWithOptions(alloc, path, false, .{ .enable_log_journal = use_log });
            defer d.close();
            const dev = d.device();
            for (0..512) |i| {
                _ = try dev.writeAt(chunk_64k, @as(u64, i) * chunk_64k.len);
            }
            try dev.sync();
        }
        const seq_sec = t_seq.elapsedSec();

        try out.print("  {s} | 32-blk BAT alloc+sync: {d:7.2} ms ({d:6.2} ms/blk) | 32 MiB overwrite+sync: {d:7.2} ms ({d:7.1} MiB/s)\n", .{
            label,
            alloc_sec * 1000.0,
            (alloc_sec * 1000.0) / @as(f64, @floatFromInt(block_count)),
            seq_sec * 1000.0,
            32.0 / seq_sec,
        });
    }
    Io.Dir.cwd().deleteDir(io, "..\\tmp\\zig-vhdx-bench") catch {};
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;

    var out_buf: [8192]u8 = undefined;
    var out_fw: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_fw.interface;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "-backends")) {
        try benchBackends(alloc, out);
        try out.flush();
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "-vhdx-log")) {
        try benchVhdxLog(alloc, io, out);
        try out.flush();
        return;
    }
    if (args.len == 2 and (std.mem.eql(u8, args[1], "--concurrency") or std.mem.eql(u8, args[1], "-concurrency"))) {
        try runConcurrencyBench(alloc, out);
        try out.flush();
        return;
    }

    try out.print("=== btrfs-win-zig Phase 3 Local Microbenchmark (SSE4.2={}) ===\n", .{btrfs.csum.hasHardwareCrc32c()});

    // 1. CRC32C 4 KiB sector & 16 KiB node throughput
    {
        const buf = try alloc.alignedAlloc(u8, .@"64", 16384);
        defer alloc.free(buf);
        fillPattern(buf, 0x123456);

        var sink: u32 = 0;
        const iters_4k: usize = 200_000; // 800 MiB
        const t1 = Timer.begin();
        for (0..iters_4k) |_| sink ^= btrfs.csum.crc32c(buf[0..4096]);
        const s1 = t1.elapsedSec();
        const gb_4k = (@as(f64, @floatFromInt(iters_4k * 4096)) / (1024.0 * 1024.0 * 1024.0)) / s1;

        const iters_16k: usize = 100_000; // ~1.6 GiB
        const t2 = Timer.begin();
        for (0..iters_16k) |_| sink ^= btrfs.csum.crc32c(buf[0x20..16384]);
        const s2 = t2.elapsedSec();
        const gb_16k = (@as(f64, @floatFromInt(iters_16k * (16384 - 0x20))) / (1024.0 * 1024.0 * 1024.0)) / s2;

        std.mem.doNotOptimizeAway(sink);
        try out.print("[CRC32C]      4 KiB sector: {d:.2} GB/s ({d:.0} ns/4K) | 16 KiB node: {d:.2} GB/s\n", .{
            gb_4k,
            (s1 * 1e9) / @as(f64, @floatFromInt(iters_4k)),
            gb_16k,
        });
    }

    // Prepare bench working image
    try Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-opt");
    const rw_src = try Io.Dir.cwd().readFileAlloc(io, "..\\tests\\fixtures\\rw_base_default.img", alloc, .limited(256 * 1024 * 1024));
    defer alloc.free(rw_src);

    // 2. Writeback 32 MiB sequential write (64 KiB chunks) + Flush
    const wb_img = "..\\tmp\\zig-opt\\bench_wb_32m.img";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = wb_img, .data = rw_src });
    {
        const payload = try alloc.alloc(u8, 32 * 1024 * 1024);
        defer alloc.free(payload);
        fillPattern(payload, 0xabcdef);

        var dev_holder = try blockdev.OpenedDevice.open(alloc, wb_img, false);
        defer dev_holder.close();
        const fs = try btrfs.FS.openWithOptions(alloc, dev_holder.device(), .{
            .writeback = true,
            .dirty_threshold_bytes = 16 * 1024 * 1024,
        });
        defer fs.close();

        const t = Timer.begin();
        const st = try fs.createFileReturningStat("/bench_32m.bin", 0o644);
        var pos: usize = 0;
        while (pos < payload.len) : (pos += 65536) {
            _ = try fs.writeAtByInoExt(st.subvol_id, st.ino, payload[pos .. pos + 65536], pos, false, false);
        }
        try fs.flush(true);
        const sec = t.elapsedSec();
        try out.print("[Writeback]   32 MiB seq write (64K chunks + durable flush): {d:.2} ms ({d:.2} MB/s)\n", .{
            sec * 1000.0,
            32.0 / sec,
        });

        // 3. Single-thread & 8-thread concurrent read of 32 MiB file (64 KiB chunks, full CRC32C verify)
        var rbuf: [65536]u8 = undefined;
        const tr1 = Timer.begin();
        var rpos: usize = 0;
        while (rpos < payload.len) : (rpos += 65536) {
            _ = try fs.readAtByIno(st.subvol_id, st.ino, &rbuf, rpos);
        }
        const sr1 = tr1.elapsedSec();
        try out.print("[Read 1T]     32 MiB seq read (64K chunks + CRC32C):        {d:.2} ms ({d:.2} MB/s)\n", .{
            sr1 * 1000.0,
            32.0 / sr1,
        });

        // 8-thread parallel read (each thread reads 32 MiB = 256 MiB aggregate!)
        const ReadWorker = struct {
            fn run(f: *btrfs.FS, sv: u64, ino: u64, total: usize) void {
                var lb: [65536]u8 = undefined;
                var p: usize = 0;
                while (p < total) : (p += 65536) {
                    _ = f.readAtByIno(sv, ino, &lb, p) catch return;
                }
            }
        };
        const tr8 = Timer.begin();
        var threads: [8]std.Thread = undefined;
        for (&threads) |*th| {
            th.* = try std.Thread.spawn(.{}, ReadWorker.run, .{ fs, st.subvol_id, st.ino, payload.len });
        }
        for (&threads) |*th| th.join();
        const sr8 = tr8.elapsedSec();
        try out.print("[Read 8T]     256 MiB agg parallel read (8x32 MiB + CRC32C): {d:.2} ms ({d:.2} MB/s)\n", .{
            sr8 * 1000.0,
            256.0 / sr8,
        });

        // 4. Writeback 1000x 4K random overwrite + durable flush
        var blk4k: [4096]u8 = undefined;
        fillPattern(&blk4k, 0x55aa);
        var rng: u64 = 0x123456789abcdef;
        const trw = Timer.begin();
        for (0..1000) |_| {
            rng = rng *% 6364136223846793005 +% 1;
            const blk_idx: u64 = (rng >> 32) % 256;
            _ = try fs.writeAtByInoExt(st.subvol_id, st.ino, &blk4k, blk_idx * 4096, false, false);
        }
        try fs.flush(true);
        const srw = trw.elapsedSec();
        try out.print("[Rand 4K WB]  1000x 4K random overwrite + durable flush:    {d:.2} ms ({d:.0} IOPS)\n", .{
            srw * 1000.0,
            1000.0 / srw,
        });
    }

    // 5. Strict -sync mode 2 MiB sequential write (64 KiB chunks) for direct comparison
    const sync_img = "..\\tmp\\zig-opt\\bench_sync_2m.img";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = sync_img, .data = rw_src });
    {
        const payload = try alloc.alloc(u8, 2 * 1024 * 1024);
        defer alloc.free(payload);
        fillPattern(payload, 0x998877);

        var dev_holder = try blockdev.OpenedDevice.open(alloc, sync_img, false);
        defer dev_holder.close();
        const fs = try btrfs.FS.openWithOptions(alloc, dev_holder.device(), .{ .writeback = false });
        defer fs.close();

        const t = Timer.begin();
        const st = try fs.createFileReturningStat("/sync_2m.bin", 0o644);
        var pos: usize = 0;
        while (pos < payload.len) : (pos += 65536) {
            _ = try fs.writeAtByInoExt(st.subvol_id, st.ino, payload[pos .. pos + 65536], pos, false, false);
        }
        const sec = t.elapsedSec();
        try out.print("[Sync -sync]  2 MiB seq write (32x 64K durable COW txs):    {d:.2} ms ({d:.2} MB/s)\n", .{
            sec * 1000.0,
            2.0 / sec,
        });
    }

    // 6. Compressed read (cold vs CompressedExtentCache hit) & Metadata (statByIno + readDirWithStatsByIno)
    {
        var dev_holder = try blockdev.OpenedDevice.open(alloc, "..\\tests\\fixtures\\compressed.img", true);
        defer dev_holder.close();
        const fs = try btrfs.FS.open(alloc, dev_holder.device());
        defer fs.close();

        var zstd_fi = try fs.stat(alloc, "/zstd/large_text.txt");
        defer zstd_fi.deinit(alloc);

        var buf: [4096]u8 = undefined;
        const t_cold = Timer.begin();
        var off: u64 = 0;
        while (off < zstd_fi.size) : (off += 4096) {
            _ = try fs.readAtByIno(zstd_fi.subvol_id, zstd_fi.ino, &buf, off);
        }
        const cold_ms = t_cold.elapsedMs();

        const t_hot = Timer.begin();
        for (0..50) |_| {
            off = 0;
            while (off < zstd_fi.size) : (off += 4096) {
                _ = try fs.readAtByIno(zstd_fi.subvol_id, zstd_fi.ino, &buf, off);
            }
        }
        const hot_ms = t_hot.elapsedMs() / 50.0;
        try out.print("[Comp zstd]   256 KiB in 4K reads: cold={d:.3} ms | cached={d:.3} ms ({d:.1} MB/s)\n", .{
            cold_ms,
            hot_ms,
            (@as(f64, @floatFromInt(zstd_fi.size)) / (1024.0 * 1024.0)) / (hot_ms / 1000.0),
        });
    }

    {
        var dev_holder = try blockdev.OpenedDevice.open(alloc, "..\\tests\\fixtures\\default_crc32c.img", true);
        defer dev_holder.close();
        const fs = try btrfs.FS.open(alloc, dev_holder.device());
        defer fs.close();

        var fi = try fs.stat(alloc, "/many_files");
        defer fi.deinit(alloc);

        const t_stat = Timer.begin();
        const stat_iters: usize = 50_000;
        for (0..stat_iters) |_| {
            const st = try fs.statByIno(fi.subvol_id, fi.ino, false);
            std.mem.doNotOptimizeAway(st);
        }
        const stat_sec = t_stat.elapsedSec();

        const t_dir = Timer.begin();
        const dir_iters: usize = 500;
        for (0..dir_iters) |_| {
            const list = try fs.readDirWithStatsByIno(alloc, fi.subvol_id, fi.ino, false);
            btrfs.freeDirEntryStats(alloc, list);
        }
        const dir_sec = t_dir.elapsedSec();

        try out.print("[Metadata]    statByIno: {d:.0} ops/s ({d:.2} us/op) | readDirWithStats(160): {d:.2} us/dir\n", .{
            @as(f64, @floatFromInt(stat_iters)) / stat_sec,
            (stat_sec * 1e6) / @as(f64, @floatFromInt(stat_iters)),
            (dir_sec * 1e6) / @as(f64, @floatFromInt(dir_iters)),
        });
    }

    try out.flush();
}

fn runConcurrencyBench(alloc: std.mem.Allocator, out: *Io.Writer) !void {
    const builtin = @import("builtin");
    const winfsp = bw.winfsp;

    try out.writeAll("=== btrfs-win-zig Extreme Concurrency & Cacheline Optimization Benchmarks ===\n");
    try out.print("CPUs={d} codec={s} hash={s}\n", .{
        std.Thread.getCpuCount() catch 1,
        @tagName(btrfs.compress.codec_backend),
        @tagName(btrfs.csum.hash_backend),
    });

    // 1. ShardedNodeCache (align(64) 16 shards + shard-local atomic counters): 1T vs 8T hit scaling
    {
        var cache = try btrfs.cache.ShardedNodeCache.init(alloc, 16384);
        defer cache.deinit();
        const num_keys: usize = 2048;
        for (0..num_keys) |i| {
            const blk = try btrfs.btree.BlockNode.allocRaw(alloc, 4096);
            defer blk.release();
            blk.header.bytenr = @as(u64, i) * 4096;
            try cache.put(blk.header.bytenr, blk);
        }

        const iters_per_thread: usize = 400_000;
        const Worker = struct {
            cache: *btrfs.cache.ShardedNodeCache,
            seed: u64,
            iters: usize,
            fn run(ctx: @This()) void {
                var rng = ctx.seed;
                for (0..ctx.iters) |_| {
                    rng = rng *% 6364136223846793005 +% 1442695040888963407;
                    const k: u64 = ((rng >> 32) % num_keys) * 4096;
                    if (ctx.cache.get(k)) |n| n.release();
                }
            }
        };

        const t1 = Timer.begin();
        Worker.run(.{ .cache = &cache, .seed = 1, .iters = iters_per_thread });
        const s1 = t1.elapsedSec();
        const mops1 = (@as(f64, @floatFromInt(iters_per_thread)) / s1) / 1e6;

        const t8 = Timer.begin();
        var ths: [8]std.Thread = undefined;
        for (&ths, 0..) |*th, tid| {
            th.* = try std.Thread.spawn(.{}, Worker.run, .{Worker{
                .cache = &cache,
                .seed = @as(u64, tid + 1) * 0x9e3779b97f4a7c15,
                .iters = iters_per_thread,
            }});
        }
        for (&ths) |*th| th.join();
        const s8 = t8.elapsedSec();
        const mops8 = (@as(f64, @floatFromInt(iters_per_thread * 8)) / s8) / 1e6;

        try out.print("[NodeCache align(64)] 1T: {d:.2} Mops/s | 8T: {d:.2} Mops/s ({d:.2}x scaling, hits={d})\n", .{
            mops1, mops8, mops8 / mops1, cache.hits(),
        });
    }

    // 2. Parallel Sector Checksums (8 MiB extent: 1T vs Parallel for CRC32C, XXHash64, SHA256, BLAKE2b)
    {
        const sz: usize = 8 * 1024 * 1024;
        const buf = try alloc.alloc(u8, sz);
        defer alloc.free(buf);
        fillPattern(buf, 0x123456);
        const out_buf = try alloc.alloc(u8, (sz / 4096) * 32);
        defer alloc.free(out_buf);

        inline for ([_]struct { name: []const u8, ct: u16 }{
            .{ .name = "CRC32C ", .ct = btrfs.constants.csum_type_crc32c },
            .{ .name = "XXHash ", .ct = btrfs.constants.csum_type_xxhash },
            .{ .name = "SHA256 ", .ct = btrfs.constants.csum_type_sha256 },
            .{ .name = "BLAKE2b", .ct = btrfs.constants.csum_type_blake2 },
        }) |algo| {
            const loops: usize = 8;
            const t_seq = Timer.begin();
            for (0..loops) |_| try btrfs.csum.computeSectorCsums(algo.ct, buf, 4096, out_buf);
            const s_seq = t_seq.elapsedSec();

            const t_par = Timer.begin();
            for (0..loops) |_| try btrfs.csum.computeSectorCsumsParallel(algo.ct, buf, 4096, out_buf);
            const s_par = t_par.elapsedSec();

            const total_gb = (@as(f64, @floatFromInt(sz * loops))) / (1024.0 * 1024.0 * 1024.0);
            try out.print("[Csum {s}]        1T: {d:.2} GB/s | Parallel: {d:.2} GB/s ({d:.2}x)\n", .{
                algo.name, total_gb / s_seq, total_gb / s_par, s_seq / s_par,
            });
        }
    }

    // 3. Thread-local ZSTD_CCtx parallel compression + 4 KiB entropy micro-probe on 16 MiB compressible & random
    {
        const total_sz: usize = 16 * 1024 * 1024;
        const step: usize = 128 * 1024;
        const nchunks = total_sz / step;

        const comp_src = try alloc.alloc(u8, total_sz);
        defer alloc.free(comp_src);
        for (comp_src, 0..) |*b, i| b.* = @truncate((i % 96) + 32);

        const rand_src = try alloc.alloc(u8, total_sz);
        defer alloc.free(rand_src);
        var prng = std.Random.DefaultPrng.init(0xfeedface01234567);
        prng.random().bytes(rand_src);

        // Micro-probe speed on 16 MiB incompressible data
        const t_probe = Timer.begin();
        var skipped: usize = 0;
        for (0..nchunks) |i| {
            if (!btrfs.compress.isLikelyCompressible(rand_src[i * step .. (i + 1) * step])) skipped += 1;
        }
        const s_probe = t_probe.elapsedSec();
        try out.print("[Entropy 4K Probe]    16 MiB random: {d:.2} ms ({d:.2} GB/s, skipped={d}/{d})\n", .{
            s_probe * 1000.0,
            (16.0 / 1024.0) / s_probe,
            skipped,
            nchunks,
        });

        // 1T vs 8T reusable ZSTD_CCtx compression on 16 MiB compressible data
        const CompWorker = struct {
            alloc: std.mem.Allocator,
            src: []const u8,
            start_chunk: usize,
            end_chunk: usize,
            out_bytes: *std.atomic.Value(u64),
            fn run(ctx: @This()) void {
                var cctx = btrfs.compress.ThreadCompressCtx.init();
                defer cctx.deinit();
                var dst: [128 * 1024]u8 = undefined;
                var local_out: u64 = 0;
                for (ctx.start_chunk..ctx.end_chunk) |i| {
                    if (btrfs.compress.tryCompressExtentInto(&cctx, ctx.alloc, btrfs.constants.compress_zstd, ctx.src[i * step .. (i + 1) * step], 4096, &dst)) |n| {
                        local_out += n;
                    }
                }
                _ = ctx.out_bytes.fetchAdd(local_out, .monotonic);
            }
        };

        var out1: std.atomic.Value(u64) = .init(0);
        const tc1 = Timer.begin();
        CompWorker.run(.{ .alloc = alloc, .src = comp_src, .start_chunk = 0, .end_chunk = nchunks, .out_bytes = &out1 });
        const sc1 = tc1.elapsedSec();

        var out8: std.atomic.Value(u64) = .init(0);
        const tc8 = Timer.begin();
        var cths: [8]std.Thread = undefined;
        const per = nchunks / 8;
        for (&cths, 0..) |*th, tid| {
            th.* = try std.Thread.spawn(.{}, CompWorker.run, .{CompWorker{
                .alloc = alloc,
                .src = comp_src,
                .start_chunk = tid * per,
                .end_chunk = if (tid == 7) nchunks else (tid + 1) * per,
                .out_bytes = &out8,
            }});
        }
        for (&cths) |*th| th.join();
        const sc8 = tc8.elapsedSec();
        try out.print("[Zstd CCtx Reuse]     16 MiB 1T: {d:.1} MB/s | 8T: {d:.1} MB/s ({d:.2}x, ratio={d:.1}x)\n", .{
            16.0 / sc1,
            16.0 / sc8,
            sc1 / sc8,
            @as(f64, @floatFromInt(total_sz)) / @as(f64, @floatFromInt(@max(out8.load(.monotonic), 1))),
        });
    }

    // 4. DirCaseCache 2,000-file directory lookup throughput
    {
        var wf_m: btrfs.metrics.WinFspMetrics = .{};
        var dcc = winfsp.dir_case_cache.DirCaseCache.init(alloc, &wf_m, 1024, 262_144);
        defer dcc.deinit();

        const Scanner = struct {
            fn scan(_: void, a: std.mem.Allocator) anyerror![][]u8 {
                var list = try a.alloc([]u8, 2000);
                for (0..2000) |i| list[i] = try std.fmt.allocPrint(a, "SmallFile_{d:0>4}.Txt", .{i});
                return list;
            }
        };
        const stamp: btrfs.fs.DirStamp = .{ .inode_gen = 1, .sequence = 1, .size = 2000, .mtime_sec = 100, .mtime_nsec = 0 };
        const warm = (try dcc.lookupOrLoad(alloc, 5, 256, stamp, "smallfile_0000.txt", {}, Scanner.scan)).?;
        alloc.free(warm);

        const lookup_iters: usize = 50_000;
        const td = Timer.begin();
        for (0..lookup_iters) |i| {
            var qbuf: [32]u8 = undefined;
            const q = std.fmt.bufPrint(&qbuf, "SMALLFILE_{d:0>4}.TXT", .{i % 2000}) catch unreachable;
            if (try dcc.lookupOrLoad(alloc, 5, 256, stamp, q, {}, Scanner.scan)) |hit| alloc.free(hit);
        }
        const sd = td.elapsedSec();
        try out.print("[DirCaseCache 2000]   50k CI lookups: {d:.2} ms ({d:.0} ops/s, scans={d})\n", .{
            sd * 1000.0,
            @as(f64, @floatFromInt(lookup_iters)) / sd,
            wf_m.case_cache_dir_scans.load(.monotonic),
        });
    }

    // 5. Double-Buffered Async Writeback 64 MiB (MemoryDevice) with zstd on mixed compressible + random
    {
        const raw = try alloc.alloc(u8, 128 * 1024 * 1024);
        defer alloc.free(raw);
        @memset(raw, 0);
        var mem = blockdev.MemoryDevice.init(raw, 512, false);
        _ = try btrfs.mkfs.format(alloc, &.{mem.device()}, .{ .label = "bench-async" });

        const fs = try btrfs.FS.openWithOptions(alloc, mem.device(), .{
            .writeback = true,
            .async_writeback = true,
            .compress = btrfs.constants.compress_zstd,
            .dirty_threshold_bytes = 16 * 1024 * 1024,
            .dirty_backpressure_bytes = 64 * 1024 * 1024,
            .flush_interval_ms = 2000,
        });
        defer fs.close();

        const chunk = try alloc.alloc(u8, 65536);
        defer alloc.free(chunk);
        var prng = std.Random.DefaultPrng.init(0x99aabbcc);
        prng.random().bytes(chunk);

        const st = try fs.createFileReturningStat("/async_64m.bin", 0o644);
        const tw = Timer.begin();
        var off: u64 = 0;
        for (0..1024) |_| {
            _ = try fs.writeAtByInoExt(st.subvol_id, st.ino, chunk, off, false, false);
            off += chunk.len;
        }
        try fs.flush(true);
        const sw = tw.elapsedSec();
        try out.print("[Async WB + zstd]     64 MiB random (entropy skip + 8M coalesce): {d:.2} ms ({d:.1} MB/s, commits={d}, skips={d})\n", .{
            sw * 1000.0,
            64.0 / sw,
            fs.metrics.commits_total.load(.monotonic),
            fs.metrics.compress_heuristic_skips.load(.monotonic),
        });
    }

    // 6. Windows VHDX Delayed Batched BAT + 8T Concurrent Allocated-Block R/W
    if (comptime builtin.os.tag == .windows) {
        const vp = "C:\\Temp\\btrfs-zig-parity\\bench_conc.vhdx";
        vhdx.create(alloc, vp, 128 * 1024 * 1024, false, true) catch |err| {
            try out.print("[VHDX Concurrent]     skipped ({s})\n", .{@errorName(err)});
            return;
        };
        defer {
            const wvp = std.unicode.wtf8ToWtf16LeAllocZ(alloc, vp) catch null;
            if (wvp) |w| {
                defer alloc.free(w);
                const K32 = struct {
                    extern "kernel32" fn DeleteFileW([*:0]const u16) callconv(.winapi) i32;
                };
                _ = K32.DeleteFileW(w.ptr);
            }
        }

        var vd = try vhdx.VhdxDevice.open(alloc, vp, false);
        defer vd.close();

        const blk = try alloc.alloc(u8, 65536);
        defer alloc.free(blk);
        fillPattern(blk, 0x4242);

        const ta = Timer.begin();
        for (0..16) |i| {
            _ = try vd.device().writeAt(blk, @as(u64, i) * 2 * 1024 * 1024);
        }
        try vd.device().sync();
        const sa = ta.elapsedSec();

        const VhdxWorker = struct {
            dev: blockdev.Device,
            tid: usize,
            fn run(ctx: @This()) void {
                var lb: [65536]u8 = @splat(@truncate(ctx.tid + 1));
                const base = @as(u64, ctx.tid) * 2 * 1024 * 1024 + 65536;
                for (0..256) |_| {
                    _ = ctx.dev.writeAt(&lb, base) catch return;
                    _ = ctx.dev.readAt(&lb, base) catch return;
                }
            }
        };
        const tv = Timer.begin();
        var vths: [8]std.Thread = undefined;
        for (&vths, 0..) |*th, tid| {
            th.* = try std.Thread.spawn(.{}, VhdxWorker.run, .{VhdxWorker{ .dev = vd.device(), .tid = tid }});
        }
        for (&vths) |*th| th.join();
        const sv = tv.elapsedSec();
        // 8 threads * 256 * (64K W + 64K R) = 256 MiB total
        try out.print("[VHDX Batched+8T RW]  16-block alloc+sync: {d:.2} ms (bat_flushes={d}) | 8T 256 MiB RW: {d:.1} MB/s\n", .{
            sa * 1000.0,
            vd.metrics.bat_batch_flushes.load(.monotonic),
            256.0 / sv,
        });
    }
}
