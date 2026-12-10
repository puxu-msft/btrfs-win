const std = @import("std");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const ondisk = @import("ondisk.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const tx_mod = @import("tx.zig");
const Tx = tx_mod.Tx;
const write = @import("write.zig");

pub const VerityError = error{
    VerityCorrupt,
    NotVerity,
};

pub const fs_verity_version: u8 = 1;
pub const fs_verity_hash_alg_sha256: u8 = 1;
pub const fs_verity_log_block_size: u8 = 12;
pub const fs_verity_block_size: usize = 1 << fs_verity_log_block_size; // 4096
pub const fs_verity_digest_size: usize = 32;
pub const fs_verity_hashes_per_block: usize = fs_verity_block_size / fs_verity_digest_size; // 128
pub const fs_verity_descriptor_size: usize = 256;
pub const verity_desc_item_size: usize = 24;

/// Formatted fs-verity file measurement: `"sha256:" ++ 64 lowercase hex chars` (71 bytes).
pub const DigestString = [7 + 64]u8;

pub fn formatSha256Digest(digest: [32]u8) DigestString {
    var out: DigestString = undefined;
    @memcpy(out[0..7], "sha256:");
    const hex_chars = "0123456789abcdef";
    for (digest, 0..) |b, i| {
        out[7 + i * 2] = hex_chars[b >> 4];
        out[7 + i * 2 + 1] = hex_chars[b & 0x0f];
    }
    return out;
}

/// Linux `struct fsverity_descriptor` (256 bytes).
pub const FsVerityDescriptor = struct {
    version: u8 = fs_verity_version,
    hash_algorithm: u8 = fs_verity_hash_alg_sha256,
    log_blocksize: u8 = fs_verity_log_block_size,
    salt_size: u8 = 0,
    data_size: u64 = 0,
    root_hash: [32]u8 = @splat(0),
    salt: [32]u8 = @splat(0),
    raw: [fs_verity_descriptor_size]u8 = @splat(0),

    pub fn marshal(data_size: u64, root_hash: [32]u8) [fs_verity_descriptor_size]u8 {
        var raw: [fs_verity_descriptor_size]u8 = @splat(0);
        raw[0] = fs_verity_version;
        raw[1] = fs_verity_hash_alg_sha256;
        raw[2] = fs_verity_log_block_size;
        raw[3] = 0; // salt_size = 0
        std.mem.writeInt(u64, raw[8..16], data_size, .little);
        @memcpy(raw[16..48], &root_hash);
        return raw;
    }

    pub fn parse(b: []const u8) VerityError!FsVerityDescriptor {
        if (b.len < fs_verity_descriptor_size) return VerityError.VerityCorrupt;
        var d: FsVerityDescriptor = .{
            .version = b[0],
            .hash_algorithm = b[1],
            .log_blocksize = b[2],
            .salt_size = b[3],
            .data_size = std.mem.readInt(u64, b[8..16], .little),
        };
        @memcpy(&d.raw, b[0..fs_verity_descriptor_size]);
        @memcpy(&d.root_hash, b[16..48]);
        @memcpy(&d.salt, b[80..112]);
        if (d.version != fs_verity_version or
            d.hash_algorithm != fs_verity_hash_alg_sha256 or
            d.log_blocksize != fs_verity_log_block_size)
        {
            return VerityError.VerityCorrupt;
        }
        return d;
    }
};

const VerityLevelInfo = struct {
    block_count: u64,
    byte_offset: u64,
};

/// Computes top-down Merkle tree level geometry (max 8 levels covers > 2^56 bytes).
fn computeVerityLayout(data_size: u64, out_buf: *[8]VerityLevelInfo) []VerityLevelInfo {
    if (data_size <= fs_verity_block_size) return out_buf[0..0];

    const num_data_blocks = (data_size + fs_verity_block_size - 1) / fs_verity_block_size;
    var bottom_up: [8]u64 = undefined;
    var depth: usize = 0;
    var cur = num_data_blocks;
    while (cur > 1) {
        const next = (cur + fs_verity_hashes_per_block - 1) / fs_verity_hashes_per_block;
        bottom_up[depth] = next;
        depth += 1;
        cur = next;
    }

    var off: u64 = 0;
    for (0..depth) |i| {
        const cnt = bottom_up[depth - 1 - i];
        out_buf[i] = .{ .block_count = cnt, .byte_offset = off };
        off += cnt * fs_verity_block_size;
    }
    return out_buf[0..depth];
}

pub const MerkleBuildResult = struct {
    root_hash: [32]u8,
    merkle_bytes: []u8,

    pub fn deinit(self: *MerkleBuildResult, allocator: std.mem.Allocator) void {
        if (self.merkle_bytes.len > 0) allocator.free(self.merkle_bytes);
        self.merkle_bytes = &.{};
    }
};

/// Builds the standard Linux fs-verity SHA-256 4 KiB Merkle tree & root hash for `data`.
/// Uses Phase 6A's 8-way AVX2 `csum.sha256Pages` for high-throughput batch hashing!
pub fn buildFsVerityMerkle(allocator: std.mem.Allocator, data: []const u8) std.mem.Allocator.Error!MerkleBuildResult {
    if (data.len == 0) {
        return .{ .root_hash = @splat(0), .merkle_bytes = &.{} };
    }

    const num_data_blocks = (data.len + fs_verity_block_size - 1) / fs_verity_block_size;
    const pages = try allocator.alloc([fs_verity_block_size]u8, num_data_blocks);
    defer allocator.free(pages);

    for (0..num_data_blocks) |i| {
        const start = i * fs_verity_block_size;
        const end = @min(start + fs_verity_block_size, data.len);
        const slice = data[start..end];
        @memcpy(pages[i][0..slice.len], slice);
        if (slice.len < fs_verity_block_size) {
            @memset(pages[i][slice.len..], 0);
        }
    }

    const cur_digests = try allocator.alloc([32]u8, num_data_blocks);
    defer allocator.free(cur_digests);
    csum.sha256Pages(pages, cur_digests);

    return buildMerkleFromLeafDigests(allocator, cur_digests);
}

/// Computes the standard Linux fs-verity file measurement (`"sha256:<64-hex>"`) for `data`.
pub fn computeFsVerityDigest(allocator: std.mem.Allocator, data: []const u8) std.mem.Allocator.Error!DigestString {
    var built = try buildFsVerityMerkle(allocator, data);
    defer built.deinit(allocator);
    const desc_raw = FsVerityDescriptor.marshal(data.len, built.root_hash);
    var file_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&desc_raw, &file_digest, .{});
    return formatSha256Digest(file_digest);
}

const batch_blocks: usize = 256; // 1 MiB bounded sliding window (prevents OOM on huge sparse files!)
const max_verity_file_size: u64 = 16 * 1024 * 1024 * 1024; // 16 GiB sanity cap on leaf digest buffer

/// Builds the SHA-256 4 KiB Merkle tree from leaf data-block digests using 8-way AVX2 `csum.sha256Pages`.
fn buildMerkleFromLeafDigests(allocator: std.mem.Allocator, initial_digests: [][32]u8) std.mem.Allocator.Error!MerkleBuildResult {
    if (initial_digests.len == 0) {
        return .{ .root_hash = @splat(0), .merkle_bytes = &.{} };
    }
    if (initial_digests.len == 1) {
        return .{ .root_hash = initial_digests[0], .merkle_bytes = &.{} };
    }

    var owned_cur = false;
    var cur_digests: [][32]u8 = initial_digests;
    defer if (owned_cur) allocator.free(cur_digests);

    var bottom_up_levels: std.ArrayList([][fs_verity_block_size]u8) = .empty;
    defer {
        for (bottom_up_levels.items) |lv| allocator.free(lv);
        bottom_up_levels.deinit(allocator);
    }

    var root_hash: [32]u8 = undefined;
    while (true) {
        const num_blocks = (cur_digests.len + fs_verity_hashes_per_block - 1) / fs_verity_hashes_per_block;
        const level_pages = try allocator.alloc([fs_verity_block_size]u8, num_blocks);
        // ZIG-VERITY-OWNERSHIP: release local errdefer ownership immediately upon transferring to bottom_up_levels!
        {
            errdefer allocator.free(level_pages);
            @memset(std.mem.sliceAsBytes(level_pages), 0);

            for (cur_digests, 0..) |d, i| {
                const blk_idx = i / fs_verity_hashes_per_block;
                const slot = i % fs_verity_hashes_per_block;
                @memcpy(level_pages[blk_idx][slot * fs_verity_digest_size ..][0..fs_verity_digest_size], &d);
            }
            try bottom_up_levels.append(allocator, level_pages);
        }

        if (num_blocks == 1) {
            std.crypto.hash.sha2.Sha256.hash(&level_pages[0], &root_hash, .{});
            break;
        }

        const next_digests = try allocator.alloc([32]u8, num_blocks);
        csum.sha256Pages(level_pages, next_digests);
        if (owned_cur) allocator.free(cur_digests);
        cur_digests = next_digests;
        owned_cur = true;
    }

    var total_bytes: usize = 0;
    for (bottom_up_levels.items) |lv| total_bytes += lv.len * fs_verity_block_size;

    const merkle_bytes = try allocator.alloc(u8, total_bytes);
    var pos: usize = 0;
    var i: usize = bottom_up_levels.items.len;
    while (i > 0) {
        i -= 1;
        const lv_bytes = std.mem.sliceAsBytes(bottom_up_levels.items[i]);
        @memcpy(merkle_bytes[pos .. pos + lv_bytes.len], lv_bytes);
        pos += lv_bytes.len;
    }

    return .{ .root_hash = root_hash, .merkle_bytes = merkle_bytes };
}

    /// Streams file data in bounded 1 MiB chunks to build the SHA-256 4 KiB Merkle tree without loading
    /// the entire file into memory (safe against multi-GiB sparse files).
    fn buildFsVerityMerkleStreamingLocked(
        fs: *FS,
        subvol_id: u64,
        ino: u64,
        inode: ondisk.InodeItem,
    ) !MerkleBuildResult {
        if (inode.size == 0) {
            return .{ .root_hash = @splat(0), .merkle_bytes = &.{} };
        }
        if (inode.size > max_verity_file_size) return fs_mod.FsError.NoSpace;

        const total_blocks: usize = @intCast((inode.size + fs_verity_block_size - 1) / fs_verity_block_size);
        const leaf_digests = try fs.allocator.alloc([32]u8, total_blocks);
        defer fs.allocator.free(leaf_digests);

        const win_blocks = @min(batch_blocks, total_blocks);
        const pages = try fs.allocator.alloc([fs_verity_block_size]u8, win_blocks);
        defer fs.allocator.free(pages);

        var done_blocks: usize = 0;
        while (done_blocks < total_blocks) {
            const take_blocks = @min(win_blocks, total_blocks - done_blocks);
            const byte_off: u64 = @as(u64, done_blocks) * fs_verity_block_size;
            const max_read: u64 = @as(u64, take_blocks) * fs_verity_block_size;
            const read_len: usize = @intCast(@min(max_read, inode.size - byte_off));

            const raw_win = std.mem.sliceAsBytes(pages[0..take_blocks]);
            @memset(raw_win, 0);
            if (read_len > 0) {
                try fs.readDiskExtentsLocked(subvol_id, ino, inode, raw_win[0..read_len], byte_off);
            }
            csum.sha256Pages(pages[0..take_blocks], leaf_digests[done_blocks .. done_blocks + take_blocks]);
            done_blocks += take_blocks;
        }

        return buildMerkleFromLeafDigests(fs.allocator, leaf_digests);
    }

/// Builds the SHA-256 4 KiB Merkle tree & 256B `fsverity_descriptor` for regular file `p`,
/// writes `VERITY_DESC_ITEM (36)` / `VERITY_MERKLE_ITEM (37)`, sets `InodeROVerity` & `CompatROVerity`,
/// and returns `"sha256:<64-hex>"`.
pub fn enableVerity(fs: *FS, p: []const u8) !DigestString {
    // Hold commit_lock -> fs.lock and close fast-path writeback admission so no concurrent buffered
    // write or decoupled flush can race with Merkle tree computation and sealing!
    fs.commit_lock.lockExclusive();
    defer fs.commit_lock.unlockExclusive();
    _ = fs.wb_ro_subvol_transition.fetchAdd(1, .acq_rel);
    defer _ = fs.wb_ro_subvol_transition.fetchSub(1, .acq_rel);

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_count_atomic.load(.acquire) > 0 or fs.flushing_count_atomic.load(.acquire) > 0 or fs.staged_tx != null) {
        try write.flushLocked(fs, false);
    }

    var r = try fs.resolvePathLocked(fs.allocator, fs.default_subvol, p);
    defer r.deinit(fs.allocator);
    if (r.is_empty_subvol_stub or !r.item.isRegular()) return fs_mod.FsError.InvalidPath;

    if ((r.item.flags & c.inode_ro_verity) != 0) {
        return measureVerityLocked(fs, r.subvol_id, r.ino, r.item);
    }

    var built = try buildFsVerityMerkleStreamingLocked(fs, r.subvol_id, r.ino, r.item);
    defer built.deinit(fs.allocator);

    const desc_raw = FsVerityDescriptor.marshal(r.item.size, built.root_hash);
    var file_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&desc_raw, &file_digest, .{});

    const Ctx = struct {
        subvol_id: u64,
        ino: u64,
        desc_raw: [fs_verity_descriptor_size]u8,
        merkle_bytes: []const u8,
    };
    try write.runTxLocked(fs, true, Ctx{
        .subvol_id = r.subvol_id,
        .ino = r.ino,
        .desc_raw = desc_raw,
        .merkle_bytes = built.merkle_bytes,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);

            // 1. VERITY_DESC_ITEM offset 0 (24B header: size=256) and offset 1 (256B descriptor).
            var desc_hdr: [verity_desc_item_size]u8 = @splat(0);
            std.mem.writeInt(u64, desc_hdr[0..8], fs_verity_descriptor_size, .little);
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.verity_desc_item_key, .offset = 0 }, &desc_hdr);
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.verity_desc_item_key, .offset = 1 }, &ctx.desc_raw);

            // 2. VERITY_MERKLE_ITEM chunks (4 KiB on 16 KiB nodes; 1 KiB on 4 KiB mixed-bg nodes to stay < half-leaf).
            const max_half = (@as(usize, t.fs.sb.nodesize) - c.header_size) / 2 - c.item_size - 64;
            const chunk_sz: usize = if (fs_verity_block_size <= max_half) fs_verity_block_size else 1024;
            var off: usize = 0;
            while (off < ctx.merkle_bytes.len) : (off += chunk_sz) {
                const end = @min(off + chunk_sz, ctx.merkle_bytes.len);
                try fs_tree.put(.{
                    .objectid = ctx.ino,
                    .key_type = c.verity_merkle_item_key,
                    .offset = @intCast(off),
                }, ctx.merkle_bytes[off..end]);
            }

            // 3. Set InodeROVerity on inode and CompatROVerity on superblock.
            var inode = try write.getInodeTx(fs_tree, ctx.ino);
            inode.flags |= c.inode_ro_verity;
            inode.transid = t.gen;
            inode.sequence += 1;
            const in_b = inode.toBytes();
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
            t.setCompatRoFlag(c.compat_ro_verity);
        }
    }.exec);

    return formatSha256Digest(file_digest);
}

/// Verifies the full Merkle tree & data integrity of verity-enabled file `p`, returning `"sha256:<64-hex>"`.
pub fn measureVerity(fs: *FS, p: []const u8) !DigestString {
    fs.lock.lockShared();
    defer fs.lock.unlockShared();

    var r = try fs.resolvePathLocked(fs.allocator, fs.default_subvol, p);
    defer r.deinit(fs.allocator);
    if (r.is_empty_subvol_stub or !r.item.isRegular()) return fs_mod.FsError.InvalidPath;
    if ((r.item.flags & c.inode_ro_verity) == 0) return VerityError.NotVerity;

    return measureVerityLocked(fs, r.subvol_id, r.ino, r.item);
}

pub fn loadVerityDescriptorLocked(fs: *FS, subvol_id: u64, ino: u64) !FsVerityDescriptor {
    const ri = fs.subvols.get(subvol_id) orelse return fs_mod.FsError.NotFound;

    const hdr_hit = (try fs.search(ri.bytenr, .{
        .objectid = ino,
        .key_type = c.verity_desc_item_key,
        .offset = 0,
    })) orelse return VerityError.VerityCorrupt;
    const desc_size = blk: {
        defer hdr_hit.deinit();
        if (hdr_hit.data.len < verity_desc_item_size) return VerityError.VerityCorrupt;
        break :blk std.mem.readInt(u64, hdr_hit.data[0..8], .little);
    };
    if (desc_size < fs_verity_descriptor_size) return VerityError.VerityCorrupt;

    const desc_hit = (try fs.search(ri.bytenr, .{
        .objectid = ino,
        .key_type = c.verity_desc_item_key,
        .offset = 1,
    })) orelse return VerityError.VerityCorrupt;
    defer desc_hit.deinit();
    return try FsVerityDescriptor.parse(desc_hit.data);
}

fn readVerityMerkleBlockLocked(fs: *FS, subvol_id: u64, ino: u64, byte_offset: u64) ![fs_verity_block_size]u8 {
    const ri = fs.subvols.get(subvol_id) orelse return fs_mod.FsError.NotFound;

    // Fast path: single 4 KiB VERITY_MERKLE_ITEM at exact byte_offset.
    if (try fs.search(ri.bytenr, .{
        .objectid = ino,
        .key_type = c.verity_merkle_item_key,
        .offset = byte_offset,
    })) |hit| {
        defer hit.deinit();
        if (hit.data.len == fs_verity_block_size) {
            var out: [fs_verity_block_size]u8 = undefined;
            @memcpy(&out, hit.data);
            return out;
        }
    }

    // Multi-item assembly (for 4 KiB nodes where Merkle blocks are split into smaller items).
    var out: [fs_verity_block_size]u8 = @splat(0);
    const Ctx = struct {
        base_off: u64,
        out: *[fs_verity_block_size]u8,
        filled: usize = 0,
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            if (item.key.offset < ctx.base_off) return;
            const rel: usize = @intCast(item.key.offset - ctx.base_off);
            if (rel >= fs_verity_block_size) return fs_mod.ScanError.StopScan;
            const n = @min(item.data.len, fs_verity_block_size - rel);
            @memcpy(ctx.out[rel .. rel + n], item.data[0..n]);
            ctx.filled += n;
        }
    };
    var ctx: Ctx = .{ .base_off = byte_offset, .out = &out };
    try fs.scanRange(
        ri.bytenr,
        .{ .objectid = ino, .key_type = c.verity_merkle_item_key, .offset = byte_offset },
        .{ .objectid = ino, .key_type = c.verity_merkle_item_key, .offset = byte_offset + fs_verity_block_size - 1 },
        &ctx,
        Ctx.onItem,
    );
    if (ctx.filled != fs_verity_block_size) return VerityError.VerityCorrupt;
    return out;
}

/// Verifies every 4 KiB data page `[start_block .. start_block + pages.len)` against the on-disk Merkle tree.
pub fn verifyVerityBlocksLocked(
    fs: *FS,
    subvol_id: u64,
    ino: u64,
    inode: ondisk.InodeItem,
    start_block: u64,
    pages: []const [fs_verity_block_size]u8,
) !void {
    const desc = try loadVerityDescriptorLocked(fs, subvol_id, ino);
    if (desc.data_size != inode.size) return VerityError.VerityCorrupt;

    if (desc.data_size == 0) {
        if (!std.mem.allEqual(u8, &desc.root_hash, 0)) return VerityError.VerityCorrupt;
        return;
    }

    var levels_buf: [8]VerityLevelInfo = undefined;
    const levels = computeVerityLayout(desc.data_size, &levels_buf);

    if (levels.len == 0) {
        if (start_block == 0 and pages.len >= 1) {
            var h: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(&pages[0], &h, .{});
            if (!std.mem.eql(u8, &h, &desc.root_hash)) return VerityError.VerityCorrupt;
        }
        return;
    }

    const digests = try fs.allocator.alloc([32]u8, pages.len);
    defer fs.allocator.free(digests);
    csum.sha256Pages(pages, digests);

    var verified_blocks: std.AutoHashMapUnmanaged(u64, [fs_verity_block_size]u8) = .empty;
    defer verified_blocks.deinit(fs.allocator);

    const Helper = struct {
        fs: *FS,
        subvol_id: u64,
        ino: u64,
        desc: FsVerityDescriptor,
        levels: []const VerityLevelInfo,
        cache: *std.AutoHashMapUnmanaged(u64, [fs_verity_block_size]u8),

        fn getVerifiedBlock(self: *@This(), level_idx: usize, blk_idx: u64) anyerror![fs_verity_block_size]u8 {
            const lv = self.levels[level_idx];
            if (blk_idx >= lv.block_count) return VerityError.VerityCorrupt;
            const byte_off = lv.byte_offset + blk_idx * fs_verity_block_size;
            if (self.cache.get(byte_off)) |cached| return cached;

            const raw = try readVerityMerkleBlockLocked(self.fs, self.subvol_id, self.ino, byte_off);
            var h: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(&raw, &h, .{});

            if (level_idx == 0) {
                if (!std.mem.eql(u8, &h, &self.desc.root_hash)) return VerityError.VerityCorrupt;
            } else {
                const parent_blk_idx = blk_idx / fs_verity_hashes_per_block;
                const slot: usize = @intCast(blk_idx % fs_verity_hashes_per_block);
                const parent_raw = try self.getVerifiedBlock(level_idx - 1, parent_blk_idx);
                const exp = parent_raw[slot * fs_verity_digest_size ..][0..fs_verity_digest_size];
                if (!std.mem.eql(u8, &h, exp)) return VerityError.VerityCorrupt;
            }
            try self.cache.put(self.fs.allocator, byte_off, raw);
            return raw;
        }
    };

    var helper: Helper = .{
        .fs = fs,
        .subvol_id = subvol_id,
        .ino = ino,
        .desc = desc,
        .levels = levels,
        .cache = &verified_blocks,
    };
    const leaf_level_idx = levels.len - 1;
    for (digests, 0..) |d, i| {
        const data_blk_idx = start_block + i;
        const leaf_blk_idx = data_blk_idx / fs_verity_hashes_per_block;
        const slot: usize = @intCast(data_blk_idx % fs_verity_hashes_per_block);
        const leaf_raw = try helper.getVerifiedBlock(leaf_level_idx, leaf_blk_idx);
        const exp = leaf_raw[slot * fs_verity_digest_size ..][0..fs_verity_digest_size];
        if (!std.mem.eql(u8, &d, exp)) return VerityError.VerityCorrupt;
    }
}

pub fn measureVerityLocked(fs: *FS, subvol_id: u64, ino: u64, inode: ondisk.InodeItem) !DigestString {
    const desc = try loadVerityDescriptorLocked(fs, subvol_id, ino);
    if (desc.data_size != inode.size) return VerityError.VerityCorrupt;

    if (desc.data_size > 0) {
        if (desc.data_size > max_verity_file_size) return VerityError.VerityCorrupt;
        const total_blocks: usize = @intCast((desc.data_size + fs_verity_block_size - 1) / fs_verity_block_size);
        const win_blocks = @min(batch_blocks, total_blocks);
        const pages = try fs.allocator.alloc([fs_verity_block_size]u8, win_blocks);
        defer fs.allocator.free(pages);

        var done_blocks: usize = 0;
        while (done_blocks < total_blocks) {
            const take_blocks = @min(win_blocks, total_blocks - done_blocks);
            const byte_off: u64 = @as(u64, done_blocks) * fs_verity_block_size;
            const max_read: u64 = @as(u64, take_blocks) * fs_verity_block_size;
            const read_len: usize = @intCast(@min(max_read, desc.data_size - byte_off));

            const raw_win = std.mem.sliceAsBytes(pages[0..take_blocks]);
            @memset(raw_win, 0);
            if (read_len > 0) {
                try fs.readDiskExtentsLocked(subvol_id, ino, inode, raw_win[0..read_len], byte_off);
            }
            try verifyVerityBlocksLocked(fs, subvol_id, ino, inode, done_blocks, pages[0..take_blocks]);
            done_blocks += take_blocks;
        }
    } else {
        if (!std.mem.allEqual(u8, &desc.root_hash, 0)) return VerityError.VerityCorrupt;
    }

    var file_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&desc.raw, &file_digest, .{});
    return formatSha256Digest(file_digest);
}

test "ZIG-VERITY-OWNERSHIP: OOM at every allocation point during multi-level Merkle build has zero double-free or leak" {
    const base_alloc = std.testing.allocator;
    // 130 blocks (> 128 hashes per 4 KiB block) forces a 2-level Merkle tree so `next_digests` is allocated after `level_pages`!
    const data = try base_alloc.alloc(u8, 130 * fs_verity_block_size);
    defer base_alloc.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 13 +% 5);

    var fail_index: usize = 0;
    while (fail_index < 32) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_index });
        const res = buildFsVerityMerkle(failing.allocator(), data);
        if (res) |built_val| {
            var built = built_val;
            built.deinit(failing.allocator());
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

