const std = @import("std");
const Io = std.Io;
const bw = @import("btrfs_win");
const blockdev = bw.blockdev;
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

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;

    var out_buf: [8192]u8 = undefined;
    var out_fw: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_fw.interface;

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
