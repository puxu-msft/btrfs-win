const std = @import("std");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const ondisk = @import("ondisk.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const alloc_mod = @import("allocator.zig");
const cow_mod = @import("btree_cow.zig");
const CowTree = cow_mod.CowTree;
const tx_mod = @import("tx.zig");
const Tx = tx_mod.Tx;
const write = @import("write.zig");

fn generateUuidV4(fsid: [16]u8, subvol_id: u64, gen: u64) [16]u8 {
    var salt: [32]u8 = undefined;
    @memcpy(salt[0..16], &fsid);
    std.mem.writeInt(u64, salt[16..24], subvol_id, .little);
    std.mem.writeInt(u64, salt[24..32], gen, .little);
    return ondisk.randomUuidV4(&salt);
}

pub fn uuidToKey(uuid: [16]u8) ondisk.DiskKey {
    return .{
        .objectid = std.mem.readInt(u64, uuid[0..8], .little),
        .key_type = c.uuid_key_subvol,
        .offset = std.mem.readInt(u64, uuid[8..16], .little),
    };
}

pub fn uuidTreeAddWithType(t: *Tx, uuid: [16]u8, key_type: u8, subvol_id: u64) !void {
    if (!t.fs.has_uuid_tree) return;
    if (std.mem.allEqual(u8, &uuid, 0)) return;
    const ut = try t.tree(c.uuid_tree_objectid);
    var key = uuidToKey(uuid);
    key.key_type = key_type;

    var ids: std.ArrayList(u64) = .empty;
    if (try ut.get(key)) |hit| {
        defer hit.deinit();
        var off: usize = 0;
        while (off + 8 <= hit.data.len) : (off += 8) {
            const id = std.mem.readInt(u64, hit.data[off..][0..8], .little);
            if (id == subvol_id) return;
            try ids.append(t.allocator, id);
        }
    }
    try ids.append(t.allocator, subvol_id);
    const payload = try t.allocator.alloc(u8, ids.items.len * 8);
    for (ids.items, 0..) |id, i| {
        std.mem.writeInt(u64, payload[i * 8 ..][0..8], id, .little);
    }
    try ut.put(key, payload);
}

fn uuidTreeAddSubvol(t: *Tx, uuid: [16]u8, subvol_id: u64) !void {
    return uuidTreeAddWithType(t, uuid, c.uuid_key_subvol, subvol_id);
}

fn uuidTreeRemoveWithType(t: *Tx, uuid: [16]u8, key_type: u8, subvol_id: u64) !void {
    if (!t.fs.has_uuid_tree) return;
    if (std.mem.allEqual(u8, &uuid, 0)) return;
    const ut = try t.tree(c.uuid_tree_objectid);
    var key = uuidToKey(uuid);
    key.key_type = key_type;

    const hit = (try ut.get(key)) orelse return;
    const raw = blk: {
        defer hit.deinit();
        break :blk try t.allocator.dupe(u8, hit.data);
    };

    var rem: std.ArrayList(u64) = .empty;
    var found = false;
    var off: usize = 0;
    while (off + 8 <= raw.len) : (off += 8) {
        const id = std.mem.readInt(u64, raw[off..][0..8], .little);
        if (!found and id == subvol_id) {
            found = true;
        } else {
            try rem.append(t.allocator, id);
        }
    }
    if (!found) return;
    if (rem.items.len == 0) {
        _ = try ut.delete(key);
    } else {
        const payload = try t.allocator.alloc(u8, rem.items.len * 8);
        for (rem.items, 0..) |id, i| {
            std.mem.writeInt(u64, payload[i * 8 ..][0..8], id, .little);
        }
        try ut.put(key, payload);
    }
}

fn uuidTreeRemoveSubvol(t: *Tx, uuid: [16]u8, subvol_id: u64) !void {
    return uuidTreeRemoveWithType(t, uuid, c.uuid_key_subvol, subvol_id);
}

fn allocSubvolIdTx(root_tree: *CowTree) !u64 {
    const prev = try root_tree.searchLower(.{
        .objectid = c.last_free_objectid,
        .key_type = std.math.maxInt(u8),
        .offset = std.math.maxInt(u64),
    });
    if (prev) |p| {
        defer p.deinit();
        if (p.key.objectid < c.first_free_objectid) return c.first_free_objectid;
        const next = p.key.objectid + 1;
        if (next > c.last_free_objectid) return fs_mod.FsError.NoSpace;
        return next;
    }
    return c.first_free_objectid;
}

pub const FoundRootItem = struct {
    key: ondisk.DiskKey,
    item: ondisk.RootItem,
};

pub fn findRootItemTx(t: *Tx, root_tree: *CowTree, subvol_id: u64) !?FoundRootItem {
    const Ctx = struct {
        alloc: std.mem.Allocator,
        found: ?FoundRootItem = null,
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            const ri = try ondisk.RootItem.parse(item.data);
            ctx.found = .{ .key = item.key, .item = ri };
        }
    };
    var ctx: Ctx = .{ .alloc = t.allocator };
    try root_tree.scanRange(
        .{ .objectid = subvol_id, .key_type = c.root_item_key, .offset = 0 },
        .{ .objectid = subvol_id, .key_type = c.root_item_key, .offset = std.math.maxInt(u64) },
        &ctx,
        Ctx.onItem,
    );
    return ctx.found;
}

fn attachSubvolLinkInParentDirTx(
    t: *Tx,
    parent_tree: *CowTree,
    parent_dir_ino: u64,
    name: []const u8,
    child_subvol_id: u64,
    location_offset: u64,
    now: ondisk.Timespec,
) !u64 {
    const dir_idx = try write.nextDirIndexTx(parent_tree, parent_dir_ino);
    const di: ondisk.DirItem = .{
        .location = .{ .objectid = child_subvol_id, .key_type = c.root_item_key, .offset = location_offset },
        .transid = t.gen,
        .file_type = c.ft_dir,
        .name = name,
    };

    // 1. DIR_ITEM
    const di_key: ondisk.DiskKey = .{ .objectid = parent_dir_ino, .key_type = c.dir_item_key, .offset = csum.nameHash(name) };
    var existing_list: std.ArrayList(ondisk.DirItem) = .empty;
    if (try parent_tree.get(di_key)) |hit| {
        const raw = blk: {
            defer hit.deinit();
            break :blk try t.allocator.dupe(u8, hit.data);
        };
        const existing = try ondisk.DirItem.parseAll(t.allocator, raw);
        for (existing) |e| {
            if (std.mem.eql(u8, e.name, name)) return fs_mod.FsError.AlreadyExists;
        }
        try existing_list.appendSlice(t.allocator, existing);
    }
    try existing_list.append(t.allocator, di);
    const di_bytes = try ondisk.DirItem.marshalAll(t.allocator, existing_list.items);
    try parent_tree.put(di_key, di_bytes);

    // 2. DIR_INDEX
    const idx_bytes = try ondisk.DirItem.marshalAll(t.allocator, &.{di});
    try parent_tree.put(.{ .objectid = parent_dir_ino, .key_type = c.dir_index_key, .offset = dir_idx }, idx_bytes);

    // 3. Update parent dir size += 2*name.len
    var parent_in = try write.getInodeTx(parent_tree, parent_dir_ino);
    parent_in.size += 2 * @as(u64, name.len);
    parent_in.transid = t.gen;
    parent_in.sequence += 1;
    parent_in.mtime = now;
    parent_in.ctime = now;
    const p_bytes = parent_in.toBytes();
    try parent_tree.put(.{ .objectid = parent_dir_ino, .key_type = c.inode_item_key, .offset = 0 }, &p_bytes);
    try t.recordDirCacheOp(parent_tree.owner, parent_dir_ino, name, true);

    return dir_idx;
}

fn detachSubvolLinkInParentDirTx(
    t: *Tx,
    parent_tree: *CowTree,
    parent_dir_ino: u64,
    name: []const u8,
    dir_idx: u64,
    now: ondisk.Timespec,
) !void {
    // 1. Remove from DIR_ITEM
    const di_key: ondisk.DiskKey = .{ .objectid = parent_dir_ino, .key_type = c.dir_item_key, .offset = csum.nameHash(name) };
    if (try parent_tree.get(di_key)) |hit| {
        const raw = blk: {
            defer hit.deinit();
            break :blk try t.allocator.dupe(u8, hit.data);
        };
        const dis = try ondisk.DirItem.parseAll(t.allocator, raw);
        var rem: std.ArrayList(ondisk.DirItem) = .empty;
        var found = false;
        for (dis) |di| {
            if (!found and std.mem.eql(u8, di.name, name)) {
                found = true;
            } else {
                try rem.append(t.allocator, di);
            }
        }
        if (rem.items.len == 0) {
            _ = try parent_tree.delete(di_key);
        } else {
            const rb = try ondisk.DirItem.marshalAll(t.allocator, rem.items);
            try parent_tree.put(di_key, rb);
        }
    }

    // 2. Remove DIR_INDEX
    _ = try parent_tree.delete(.{ .objectid = parent_dir_ino, .key_type = c.dir_index_key, .offset = dir_idx });

    // 3. Update parent directory inode size -= 2*name.len
    var parent_in = try write.getInodeTx(parent_tree, parent_dir_ino);
    const delta: u64 = 2 * @as(u64, name.len);
    parent_in.size = if (parent_in.size >= delta) parent_in.size - delta else 0;
    parent_in.transid = t.gen;
    parent_in.sequence += 1;
    parent_in.mtime = now;
    parent_in.ctime = now;
    const p_bytes = parent_in.toBytes();
    try parent_tree.put(.{ .objectid = parent_dir_ino, .key_type = c.inode_item_key, .offset = 0 }, &p_bytes);
    try t.recordDirCacheOp(parent_tree.owner, parent_dir_ino, name, false);
}

/// Atomically renames a subvolume's directory entry and ROOT_REF/ROOT_BACKREF within the same parent
/// directory inside an open transaction (used by atomic staging publish in `sendrecv.zig`).
pub fn renameSubvolSameDirInTx(
    t: *Tx,
    subvol_id: u64,
    updated_ri: ondisk.RootItem,
    staging_path: []const u8,
    final_name: []const u8,
    now: ondisk.Timespec,
) !void {
    const parent = try write.resolveParent(t, t.fs.default_subvol, staging_path);
    const parent_sv = parent.parent.subvol_id;
    const parent_dir_ino = parent.parent.ino;
    const old_name = parent.name;
    const parent_tree = try t.tree(parent_sv);

    if (try write.lookupInDirTx(t, parent_tree, parent_dir_ino, final_name) != null) {
        return fs_mod.FsError.AlreadyExists;
    }

    const root_tree = try t.tree(c.root_tree_objectid);
    const rr_key: ondisk.DiskKey = .{ .objectid = parent_sv, .key_type = c.root_ref_key, .offset = subvol_id };
    const old_rr_hit = (try root_tree.get(rr_key)) orelse return fs_mod.FsError.NotFound;
    const old_rr_raw = blk: {
        defer old_rr_hit.deinit();
        break :blk try t.allocator.dupe(u8, old_rr_hit.data);
    };
    const old_rr = try ondisk.RootRef.parse(old_rr_raw);

    // 1. Detach old staging directory entry and attach final name entry in the same parent dir.
    try detachSubvolLinkInParentDirTx(t, parent_tree, parent_dir_ino, old_name, old_rr.sequence, now);
    const new_seq = try attachSubvolLinkInParentDirTx(
        t,
        parent_tree,
        parent_dir_ino,
        final_name,
        subvol_id,
        std.math.maxInt(u64),
        now,
    );

    // 2. Update ROOT_REF & ROOT_BACKREF in ROOT_TREE with new name and sequence.
    const new_rr: ondisk.RootRef = .{
        .dirid = parent_dir_ino,
        .sequence = new_seq,
        .name = final_name,
    };
    const new_rr_bytes = try new_rr.marshal(t.allocator);
    try root_tree.put(rr_key, new_rr_bytes);
    try root_tree.put(.{ .objectid = subvol_id, .key_type = c.root_backref_key, .offset = parent_sv }, new_rr_bytes);

    // 3. Queue atomic in-memory subvol_links + subvols update (pre-reserved before SB write!).
    try t.recordSubvolDeleted(subvol_id, parent_sv, parent_dir_ino, old_name);
    try t.recordSubvolAdded(subvol_id, updated_ri, parent_sv, parent_dir_ino, final_name);
}

// --- Public Subvolume & Snapshot Operations ---

/// Creates a new empty Btrfs subvolume at `p`, returning its assigned subvolume ID.
pub fn createSubvolume(fs: *FS, p: []const u8) !u64 {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try write.flushLocked(fs, false);

    var out_id: u64 = 0;
    const Ctx = struct { start_sv: u64, p: []const u8, out_id: *u64 };
    try write.runTxLocked(fs, true, Ctx{ .start_sv = fs.default_subvol, .p = p, .out_id = &out_id }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try write.resolveParent(t, ctx.start_sv, ctx.p);
            const parent_tree = try t.tree(parent.parent.subvol_id);
            if (try write.lookupInDirTx(t, parent_tree, parent.parent.ino, parent.name) != null) {
                return fs_mod.FsError.AlreadyExists;
            }

            const root_tree = try t.tree(c.root_tree_objectid);
            const new_sv_id = try allocSubvolIdTx(root_tree);
            const now = ondisk.Timespec.nowUtc();
            const uuid = generateUuidV4(t.fs.sb.fsid, new_sv_id, t.gen);

            // 1. Allocate fresh leaf node for the new subvolume with root dir inode 256 + self INODE_REF "..".
            const root_bytenr = try t.allocTreeBlock(new_sv_id);
            const leaf = try t.allocator.create(btree.TreeNode);
            leaf.* = .{
                .header = .{
                    .fsid = t.fs.sb.effectiveMetadataUuid(),
                    .bytenr = root_bytenr,
                    .flags = c.header_flag_written | c.header_backref_rev1,
                    .chunk_tree_uuid = t.fs.chunk_tree_uuid,
                    .generation = t.gen,
                    .owner = new_sv_id,
                    .level = 0,
                },
            };

            const root_dir_inode: ondisk.InodeItem = .{
                .generation = t.gen,
                .transid = t.gen,
                .size = 0,
                .nbytes = 0,
                .nlink = 1,
                .mode = c.mode_dir | 0o755,
                .sequence = 1,
                .atime = now,
                .ctime = now,
                .mtime = now,
                .otime = now,
            };
            const in_bytes = try t.allocator.dupe(u8, &root_dir_inode.toBytes());
            const iref_bytes = try ondisk.InodeRef.marshalAll(t.allocator, &.{.{ .index = 0, .name = ".." }});

            try leaf.items.append(t.allocator, .{
                .key = .{ .objectid = c.first_free_objectid, .key_type = c.inode_item_key, .offset = 0 },
                .data = in_bytes,
            });
            try leaf.items.append(t.allocator, .{
                .key = .{ .objectid = c.first_free_objectid, .key_type = c.inode_ref_key, .offset = c.first_free_objectid },
                .data = iref_bytes,
            });
            try t.dirty_nodes.put(t.allocator, root_bytenr, leaf);
            try t.queueTreeAlloc(root_bytenr, new_sv_id, 0, leaf.firstKey());

            // 2. Attach DIR_ITEM + DIR_INDEX in parent subvolume pointing to (new_sv_id, ROOT_ITEM, 0).
            const dir_idx = try attachSubvolLinkInParentDirTx(t, parent_tree, parent.parent.ino, parent.name, new_sv_id, 0, now);

            // 3. Insert ROOT_ITEM, ROOT_REF, ROOT_BACKREF in ROOT_TREE.
            const new_ri: ondisk.RootItem = .{
                .inode = .{
                    .generation = 1,
                    .size = 3,
                    .nlink = 1,
                    .mode = c.mode_dir | 0o755,
                    .atime = now,
                    .ctime = now,
                    .mtime = now,
                    .otime = now,
                },
                .generation = t.gen,
                .root_dirid = c.first_free_objectid,
                .bytenr = root_bytenr,
                .byte_limit = 0,
                .bytes_used = t.fs.sb.nodesize,
                .last_snapshot = 0,
                .flags = 0,
                .refs = 1,
                .level = 0,
                .is_v2 = true,
                .generation_v2 = t.gen,
                .uuid = uuid,
                .ctransid = t.gen,
                .otransid = t.gen,
                .ctime = now,
                .otime = now,
            };
            const ri_bytes = try new_ri.marshal(t.allocator);
            try root_tree.put(.{ .objectid = new_sv_id, .key_type = c.root_item_key, .offset = 0 }, ri_bytes);

            const rr: ondisk.RootRef = .{
                .dirid = parent.parent.ino,
                .sequence = dir_idx,
                .name = parent.name,
            };
            const rr_bytes = try rr.marshal(t.allocator);
            try root_tree.put(.{ .objectid = parent.parent.subvol_id, .key_type = c.root_ref_key, .offset = new_sv_id }, rr_bytes);
            try root_tree.put(.{ .objectid = new_sv_id, .key_type = c.root_backref_key, .offset = parent.parent.subvol_id }, rr_bytes);

            // 4. Maintain UUID_TREE if present.
            try uuidTreeAddSubvol(t, uuid, new_sv_id);

            try t.recordSubvolAdded(new_sv_id, new_ri, parent.parent.subvol_id, parent.parent.ino, parent.name);
            ctx.out_id.* = new_sv_id;
        }
    }.exec);
    return out_id;
}

/// Creates a true O(1) COW snapshot of subvolume `src_path` at `dst_path` (optionally read-only).
/// Copies only the single root block (matching Linux `create_pending_snapshot` / `btrfs_copy_root`),
/// sharing all child subtrees and physical data extents with full EXTENT_TREE reference counting!
pub fn createSnapshot(fs: *FS, src_path: []const u8, dst_path: []const u8, read_only: bool) !u64 {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try write.flushLocked(fs, false);

    var out_id: u64 = 0;
    const Ctx = struct { start_sv: u64, src_path: []const u8, dst_path: []const u8, read_only: bool, out_id: *u64 };
    try write.runTxLocked(fs, true, Ctx{
        .start_sv = fs.default_subvol,
        .src_path = src_path,
        .dst_path = dst_path,
        .read_only = read_only,
        .out_id = &out_id,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const src_res = try write.resolvePathTx(t, ctx.start_sv, ctx.src_path);
            if (src_res.is_empty_subvol_stub) return fs_mod.FsError.InvalidPath;
            const src_sv_id = src_res.subvol_id;
            const src_ri_mem = t.fs.subvols.get(src_sv_id) orelse return fs_mod.FsError.NotFound;
            if (src_res.ino != src_ri_mem.root_dirid) return fs_mod.FsError.InvalidPath;

            const dst_parent = try write.resolveParent(t, ctx.start_sv, ctx.dst_path);
            const root_tree = try t.tree(c.root_tree_objectid);
            const new_snap_id = try allocSubvolIdTx(root_tree);
            const now = ondisk.Timespec.nowUtc();
            const uuid = generateUuidV4(t.fs.sb.fsid, new_snap_id, t.gen);

            // 1. Read the source subvolume's current root block BEFORE modifying parent_tree
            // (so snapshotting `/` into `/snap` captures `/` cleanly without a recursive self-entry!).
            const src_found = (try findRootItemTx(t, root_tree, src_sv_id)) orelse return tx_mod.TxError.MissingRootItem;
            var src_ri = src_found.item;
            const src_root_blk = try t.fs.readNode(src_ri.bytenr);
            defer src_root_blk.release();

            // 2. O(1) root-block copy (`btrfs_copy_root`): allocate 1 new root block owned by `new_snap_id`,
            //    and increment refs on its direct children (level > 0) or leaf data extents (level == 0)!
            const snap_root_bytenr = try t.allocTreeBlock(new_snap_id);
            const snap_root = try src_root_blk.toMutable(t.allocator);
            snap_root.header.bytenr = snap_root_bytenr;
            snap_root.header.generation = t.gen;
            snap_root.header.owner = new_snap_id;
            snap_root.header.flags = c.header_flag_written | c.header_backref_rev1;
            snap_root.header.fsid = t.fs.sb.effectiveMetadataUuid();
            snap_root.header.chunk_tree_uuid = t.fs.chunk_tree_uuid;

            try t.dirty_nodes.put(t.allocator, snap_root_bytenr, snap_root);
            try t.queueTreeAlloc(snap_root_bytenr, new_snap_id, snap_root.header.level, snap_root.firstKey());

            if (src_root_blk.header.level > 0) {
                const child_level = src_root_blk.header.level - 1;
                for (0..src_root_blk.header.nritems) |i| {
                    const kp = src_root_blk.keyPtr(i);
                    try t.queueTreeRefAdd(kp.blockptr, new_snap_id, child_level);
                }
            } else {
                for (0..src_root_blk.header.nritems) |i| {
                    const it = src_root_blk.leafItem(i);
                    if (it.key.key_type != c.extent_data_key) continue;
                    const fe = try ondisk.FileExtent.parse(it.key.offset, it.data);
                    if ((fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0) {
                        try t.queueDataRefAdd(fe.disk_bytenr, fe.disk_num_bytes, new_snap_id, it.key.objectid, fe.file_offset -% fe.offset);
                    }
                }
            }

            // 3. Record `last_snapshot = t.gen` on source subvolume (crucial for NOCOW COW-fallback!).
            src_ri.last_snapshot = t.gen;
            const src_ri_bytes = try src_ri.marshal(t.allocator);
            try root_tree.put(src_found.key, src_ri_bytes);
            try t.recordSubvolLastSnapshot(src_sv_id, t.gen);

            // 4. Attach snapshot entry in destination parent directory (`location.offset = maxInt(u64)` matching Linux!).
            const parent_tree = try t.tree(dst_parent.parent.subvol_id);
            if (try write.lookupInDirTx(t, parent_tree, dst_parent.parent.ino, dst_parent.name) != null) {
                return fs_mod.FsError.AlreadyExists;
            }
            const dir_idx = try attachSubvolLinkInParentDirTx(
                t,
                parent_tree,
                dst_parent.parent.ino,
                dst_parent.name,
                new_snap_id,
                std.math.maxInt(u64),
                now,
            );

            // 5. Insert snapshot ROOT_ITEM (offset = t.gen), ROOT_REF, ROOT_BACKREF, and UUID_TREE entry.
            var snap_ri = src_ri;
            snap_ri.generation = t.gen;
            snap_ri.bytenr = snap_root_bytenr;
            snap_ri.level = snap_root.header.level;
            snap_ri.last_snapshot = t.gen;
            snap_ri.flags = if (ctx.read_only) c.root_subvol_readonly else 0;
            snap_ri.refs = 1;
            snap_ri.drop_progress = .{};
            snap_ri.drop_level = 0;
            snap_ri.is_v2 = true;
            snap_ri.generation_v2 = t.gen;
            snap_ri.parent_uuid = src_ri.uuid;
            snap_ri.uuid = uuid;
            snap_ri.received_uuid = @splat(0);
            snap_ri.ctransid = t.gen;
            snap_ri.otransid = t.gen;
            snap_ri.stransid = 0;
            snap_ri.rtransid = 0;
            snap_ri.ctime = now;
            snap_ri.otime = now;
            snap_ri.stime = .{};
            snap_ri.rtime = .{};

            const snap_ri_bytes = try snap_ri.marshal(t.allocator);
            try root_tree.put(.{ .objectid = new_snap_id, .key_type = c.root_item_key, .offset = t.gen }, snap_ri_bytes);

            const rr: ondisk.RootRef = .{
                .dirid = dst_parent.parent.ino,
                .sequence = dir_idx,
                .name = dst_parent.name,
            };
            const rr_bytes = try rr.marshal(t.allocator);
            try root_tree.put(.{ .objectid = dst_parent.parent.subvol_id, .key_type = c.root_ref_key, .offset = new_snap_id }, rr_bytes);
            try root_tree.put(.{ .objectid = new_snap_id, .key_type = c.root_backref_key, .offset = dst_parent.parent.subvol_id }, rr_bytes);

            try uuidTreeAddSubvol(t, uuid, new_snap_id);
            try t.recordSubvolAdded(new_snap_id, snap_ri, dst_parent.parent.subvol_id, dst_parent.parent.ino, dst_parent.name);
            ctx.out_id.* = new_snap_id;
        }
    }.exec);
    return out_id;
}

/// Converts a surviving shared tree block originally owned by `dead_owner` (and any owned non-full-backref
/// descendants) to BLOCK_FLAG_FULL_BACKREF so zero TREE_BLOCK_REF/EXTENT_DATA_REF entries remain pointing
/// at the deleted `dead_owner` root.
fn convertOwnedSubtreeToFullBackrefTx(t: *Tx, bytenr: u64, dead_owner: u64) anyerror!void {
    const ref_info = try t.queryBlockRefInfo(bytenr);
    if (ref_info.full_backref) return;

    const blk = try t.fs.readNode(bytenr);
    defer blk.release();
    if (blk.header.owner != dead_owner) return;

    try t.queueTreeSetFullBackref(bytenr);

    if (blk.header.level > 0) {
        const child_level = blk.header.level - 1;
        for (0..blk.header.nritems) |i| {
            const kp = blk.keyPtr(i);
            try t.queueSharedBlockRefAdd(kp.blockptr, bytenr, child_level);
            try convertOwnedSubtreeToFullBackrefTx(t, kp.blockptr, dead_owner);
            try t.queueTreeFree(kp.blockptr, dead_owner, child_level, kp.generation);
        }
    } else {
        for (0..blk.header.nritems) |i| {
            const it = blk.leafItem(i);
            if (it.key.key_type != c.extent_data_key) continue;
            const fe = try ondisk.FileExtent.parse(it.key.offset, it.data);
            if ((fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0) {
                try t.queueSharedDataRefAdd(fe.disk_bytenr, fe.disk_num_bytes, bytenr);
                try t.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, dead_owner, it.key.objectid, fe.file_offset -% fe.offset);
            }
        }
    }
}

/// Recursively decrements refs on a subvolume tree during `deleteSubvolume` (`btrfs_drop_snapshot`).
/// Stops descending whenever a shared block's refcount remains > 0 after dropping this subvol's ref!
/// If a surviving shared block is still owned by `drop_owner` without FULL_BACKREF, converts it to
/// FULL_BACKREF first so its children/data extents switch from dead-root refs to live SHARED refs!
fn dropTreeBlockTx(t: *Tx, bytenr: u64, level: u8, drop_owner: u64, is_shared_ref: bool) anyerror!void {
    const ref_info = try t.queryBlockRefInfo(bytenr);
    const blk = try t.fs.readNode(bytenr);
    defer blk.release();

    const orig_gen = blk.header.generation;
    const block_owner = blk.header.owner;
    const full_br = ref_info.full_backref;

    if (ref_info.refs > 1) {
        if (!is_shared_ref and !full_br and block_owner == drop_owner) {
            try convertOwnedSubtreeToFullBackrefTx(t, bytenr, drop_owner);
        }
        // Still referenced by another subvolume/snapshot: drop ONLY our ref and STOP!
        if (is_shared_ref) {
            try t.queueSharedBlockRefFree(bytenr, drop_owner, level, orig_gen);
        } else {
            try t.queueTreeFree(bytenr, drop_owner, level, orig_gen);
        }
        return;
    }

    // Refcount is reaching 0 -> recurse into children or free data extents BEFORE freeing this block!
    if (blk.header.level > 0) {
        const child_level = blk.header.level - 1;
        for (0..blk.header.nritems) |i| {
            const kp = blk.keyPtr(i);
            if (full_br) {
                try dropTreeBlockTx(t, kp.blockptr, child_level, bytenr, true);
            } else {
                try dropTreeBlockTx(t, kp.blockptr, child_level, block_owner, false);
            }
        }
    } else {
        for (0..blk.header.nritems) |i| {
            const it = blk.leafItem(i);
            if (it.key.key_type != c.extent_data_key) continue;
            const fe = try ondisk.FileExtent.parse(it.key.offset, it.data);
            if ((fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0) {
                if (full_br) {
                    try t.queueSharedDataRefFree(fe.disk_bytenr, fe.disk_num_bytes, bytenr);
                } else {
                    try t.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, block_owner, it.key.objectid, fe.file_offset -% fe.offset);
                }
            }
        }
    }

    // Free this tree block (refs 1 -> 0).
    if (is_shared_ref) {
        try t.queueSharedBlockRefFree(bytenr, drop_owner, level, orig_gen);
    } else {
        try t.queueTreeFree(bytenr, drop_owner, level, orig_gen);
    }
}

/// Deletes subvolume or snapshot at `p`.
/// Rejects root subvolume (5), default subvolume, or any subvolume containing nested child subvolumes.
pub fn deleteSubvolume(fs: *FS, p: []const u8) !void {
    if (std.mem.trim(u8, p, "/\\").len == 0) return fs_mod.FsError.Unsupported;
    fs.commit_lock.lockExclusive();
    defer fs.commit_lock.unlockExclusive();
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    fs.wb_lock.lockExclusive();
    _ = fs.wb_ro_subvol_transition.fetchAdd(1, .acq_rel);
    fs.wb_lock.unlockExclusive();
    defer _ = fs.wb_ro_subvol_transition.fetchSub(1, .release);

    if (fs.dirty_count_atomic.load(.acquire) > 0) try write.flushLocked(fs, false);

    const Ctx = struct { start_sv: u64, p: []const u8 };
    try write.runTxLocked(fs, true, Ctx{ .start_sv = fs.default_subvol, .p = p }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try write.resolveParent(t, ctx.start_sv, ctx.p);
            const parent_tree = try t.tree(parent.parent.subvol_id);
            const di = (try write.lookupInDirTx(t, parent_tree, parent.parent.ino, parent.name)) orelse return fs_mod.FsError.NotFound;
            if (di.location.key_type != c.root_item_key) return fs_mod.FsError.InvalidPath;

            const target_sv_id = di.location.objectid;
            if (target_sv_id == c.fs_tree_objectid or target_sv_id == t.fs.default_subvol) {
                return fs_mod.FsError.Unsupported;
            }

            const root_tree = try t.tree(c.root_tree_objectid);

            // Reject deleting a subvolume that contains nested child subvolumes (any ROOT_REF under target_sv_id).
            const ChildCheck = struct {
                has_child: bool = false,
                fn onItem(cctx: *@This(), _: btree.ConstLeafItem) anyerror!void {
                    cctx.has_child = true;
                    return fs_mod.ScanError.StopScan;
                }
            };
            var cchk: ChildCheck = .{};
            try root_tree.scanRange(
                .{ .objectid = target_sv_id, .key_type = c.root_ref_key, .offset = 0 },
                .{ .objectid = target_sv_id, .key_type = c.root_ref_key, .offset = std.math.maxInt(u64) },
                &cchk,
                ChildCheck.onItem,
            );
            if (cchk.has_child) return fs_mod.FsError.NotEmpty;

            const found_ri = (try findRootItemTx(t, root_tree, target_sv_id)) orelse return fs_mod.FsError.NotFound;

            // Find ROOT_BACKREF to recover exact dir_index sequence.
            const backref_key: ondisk.DiskKey = .{
                .objectid = target_sv_id,
                .key_type = c.root_backref_key,
                .offset = parent.parent.subvol_id,
            };
            const ref_key: ondisk.DiskKey = .{
                .objectid = parent.parent.subvol_id,
                .key_type = c.root_ref_key,
                .offset = target_sv_id,
            };
            var dir_idx: u64 = 0;
            if (try root_tree.get(backref_key)) |bhit| {
                defer bhit.deinit();
                const rr = try ondisk.RootRef.parse(bhit.data);
                dir_idx = rr.sequence;
            } else return fs_mod.FsError.NotFound;

            const now = ondisk.Timespec.nowUtc();

            // 1. Recursively drop tree blocks & data extents belonging exclusively to target_sv_id.
            try dropTreeBlockTx(t, found_ri.item.bytenr, found_ri.item.level, target_sv_id, false);

            // 2. Detach DIR_ITEM + DIR_INDEX from parent subvolume directory.
            try detachSubvolLinkInParentDirTx(t, parent_tree, parent.parent.ino, parent.name, dir_idx, now);

            // 3. Remove ROOT_ITEM, ROOT_REF, ROOT_BACKREF from ROOT_TREE, and clean UUID_TREE.
            _ = try root_tree.delete(found_ri.key);
            _ = try root_tree.delete(ref_key);
            _ = try root_tree.delete(backref_key);
            try uuidTreeRemoveSubvol(t, found_ri.item.uuid, target_sv_id);
            try uuidTreeRemoveWithType(t, found_ri.item.received_uuid, c.uuid_key_received_subvol, target_sv_id);

            try t.recordSubvolDeleted(target_sv_id, parent.parent.subvol_id, parent.parent.ino, parent.name);
        }
    }.exec);
}

/// Toggles the read-only flag (`ROOT_SUBVOL_RDONLY`) on the subvolume or snapshot at `p`.
pub fn setSubvolumeReadOnly(fs: *FS, p: []const u8, read_only: bool) !void {
    fs.commit_lock.lockExclusive();
    defer fs.commit_lock.unlockExclusive();
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;
    if (read_only) {
        // Close wb_lock-only admission gate under commit_lock + fs.lock BEFORE draining writeback so
        // neither fast-path nor cold-path writes can slip past the drain into a newly read-only subvolume!
        fs.wb_lock.lockExclusive();
        _ = fs.wb_ro_subvol_transition.fetchAdd(1, .acq_rel);
        fs.wb_lock.unlockExclusive();
    }
    defer if (read_only) {
        _ = fs.wb_ro_subvol_transition.fetchSub(1, .release);
    };
    if (fs.dirty_count_atomic.load(.acquire) > 0) try write.flushLocked(fs, false);

    const Ctx = struct { start_sv: u64, p: []const u8, read_only: bool };
    try write.runTxLocked(fs, true, Ctx{ .start_sv = fs.default_subvol, .p = p, .read_only = read_only }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const target = try write.resolvePathTx(t, ctx.start_sv, ctx.p);
            if (target.is_empty_subvol_stub) return fs_mod.FsError.InvalidPath;
            const sv_id = target.subvol_id;
            const sv_mem = t.fs.subvols.get(sv_id) orelse return fs_mod.FsError.NotFound;
            if (target.ino != sv_mem.root_dirid) return fs_mod.FsError.InvalidPath;

            const root_tree = try t.tree(c.root_tree_objectid);
            const found = (try findRootItemTx(t, root_tree, sv_id)) orelse return tx_mod.TxError.MissingRootItem;
            var ri = found.item;
            const now = ondisk.Timespec.nowUtc();
            if (ctx.read_only) {
                ri.flags |= c.root_subvol_readonly;
            } else {
                ri.flags &= ~c.root_subvol_readonly;
            }
            // Preserve `ri.generation` / `ri.generation_v2` matching the unchanged root block's header.generation!
            if (ri.is_v2) {
                ri.ctransid = t.gen;
                ri.ctime = now;
            }
            const ri_bytes = try ri.marshal(t.allocator);
            try root_tree.put(found.key, ri_bytes);
            try t.recordSubvolFlagsChanged(sv_id, ri.flags);
        }
    }.exec);
}

/// Sets the filesystem's default subvolume (accepting numeric ID like "5"/"256" or path like "/sv1").
pub fn setDefaultSubvol(fs: *FS, id_or_path: []const u8) !u64 {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try write.flushLocked(fs, false);

    const trimmed = std.mem.trim(u8, id_or_path, " \t\r\n");
    if (trimmed.len == 0) return fs_mod.FsError.InvalidPath;

    var target_id: u64 = 0;
    if (std.fmt.parseInt(u64, trimmed, 10)) |id| {
        if (!fs.subvols.contains(id)) return fs_mod.FsError.NotFound;
        target_id = id;
    } else |_| {
        var r = try fs.resolvePathLocked(fs.allocator, c.fs_tree_objectid, trimmed);
        defer r.deinit(fs.allocator);
        if (r.is_empty_subvol_stub) return fs_mod.FsError.InvalidPath;
        const ri = fs.subvols.get(r.subvol_id) orelse return fs_mod.FsError.NotFound;
        if (r.ino != ri.root_dirid) return fs_mod.FsError.InvalidPath;
        target_id = r.subvol_id;
    }

    const Ctx = struct { target_id: u64 };
    try write.runTxLocked(fs, true, Ctx{ .target_id = target_id }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const root_tree = try t.tree(c.root_tree_objectid);
            const def_key: ondisk.DiskKey = .{
                .objectid = t.fs.sb.root_dir_objectid,
                .key_type = c.dir_item_key,
                .offset = csum.nameHash("default"),
            };
            const di: ondisk.DirItem = .{
                .location = .{ .objectid = ctx.target_id, .key_type = c.root_item_key, .offset = 0 },
                .transid = 0,
                .file_type = c.ft_dir,
                .name = "default",
            };
            const di_bytes = try ondisk.DirItem.marshalAll(t.allocator, &.{di});
            try root_tree.put(def_key, di_bytes);
        }
    }.exec);

    fs.default_subvol = target_id;
    return target_id;
}

/// Atomically updates the filesystem volume label across all member devices and all superblock copies,
/// keeping `sb.generation == ROOT_TREE.generation`.
pub fn setVolumeLabel(fs: *FS, new_label: []const u8) !void {
    if (new_label.len > 255) return fs_mod.FsError.InvalidPath;
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try write.flushLocked(fs, false);

    var lbl_buf: [256]u8 = @splat(0);
    @memcpy(lbl_buf[0..new_label.len], new_label);

    const Ctx = struct { lbl: [256]u8 };
    try write.runTxLocked(fs, true, Ctx{ .lbl = lbl_buf }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const root_tree = try t.tree(c.root_tree_objectid);
            if (!root_tree.dirty) try root_tree.touchRoot();
            t.label_override = ctx.lbl;
        }
    }.exec);
}

// --- Zero-Copy Reflink Cloning (cloneFile / cloneRange / cloneRangeByIno) ---

/// Zero-copy clones the entire file `src_path` to `dst_path` (creating or replacing `dst_path`).
pub fn cloneFile(fs: *FS, src_path: []const u8, dst_path: []const u8) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try write.flushLocked(fs, false);

    const Ctx = struct { start_sv: u64, src_path: []const u8, dst_path: []const u8 };
    try write.runTxLocked(fs, true, Ctx{ .start_sv = fs.default_subvol, .src_path = src_path, .dst_path = dst_path }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const src = try write.resolvePathTx(t, ctx.start_sv, ctx.src_path);
            if (src.is_empty_subvol_stub) return fs_mod.FsError.IsDir;
            if (!src.item.isRegular()) return fs_mod.FsError.IsDir;

            const dst_parent = try write.resolveParent(t, ctx.start_sv, ctx.dst_path);
            const dst_tree = try t.tree(dst_parent.parent.subvol_id);
            const now = ondisk.Timespec.nowUtc();

            var dst_ino: u64 = 0;
            if (try write.lookupInDirTx(t, dst_tree, dst_parent.parent.ino, dst_parent.name)) |di| {
                if (di.location.key_type == c.root_item_key or di.file_type == c.ft_dir) return fs_mod.FsError.IsDir;
                dst_ino = di.location.objectid;
                if (dst_parent.parent.subvol_id == src.subvol_id and dst_ino == src.ino) return; // cloning file onto itself
                const cur_din = try write.getInodeTx(dst_tree, dst_ino);
                if ((cur_din.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;
                try write.truncateInodeTx(t, dst_parent.parent.subvol_id, dst_tree, dst_ino, 0, now);
                // Sync NODATASUM/NODATACOW flags so shared extents have matching CSUM_TREE semantics.
                var din = try write.getInodeTx(dst_tree, dst_ino);
                din.flags = (din.flags & ~(c.inode_nodatasum | c.inode_nodatacow)) |
                    (src.item.flags & (c.inode_nodatasum | c.inode_nodatacow));
                const dib = din.toBytes();
                try dst_tree.put(.{ .objectid = dst_ino, .key_type = c.inode_item_key, .offset = 0 }, &dib);
            } else {
                const created = try write.createInodeInDir(t, dst_tree, dst_parent.parent.ino, dst_parent.name, src.item.mode, c.ft_reg_file, now);
                dst_ino = created.ino;
                var din = created.inode;
                din.flags = (din.flags & ~(c.inode_nodatasum | c.inode_nodatacow)) |
                    (src.item.flags & (c.inode_nodatasum | c.inode_nodatacow));
                const dib = din.toBytes();
                try dst_tree.put(.{ .objectid = dst_ino, .key_type = c.inode_item_key, .offset = 0 }, &dib);
            }

            try cloneRangeTx(t, src.subvol_id, src.ino, dst_parent.parent.subvol_id, dst_ino, 0, 0, src.item.size, true, now);
        }
    }.exec);
}

/// Zero-copy clones byte range `[src_off, src_off + length)` from `src_path` to `dst_path` at `dst_off`.
pub fn cloneRange(fs: *FS, src_path: []const u8, dst_path: []const u8, src_off: u64, dst_off: u64, length: u64) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try write.flushLocked(fs, false);

    const Ctx = struct { start_sv: u64, src_path: []const u8, dst_path: []const u8, src_off: u64, dst_off: u64, length: u64 };
    try write.runTxLocked(fs, true, Ctx{
        .start_sv = fs.default_subvol,
        .src_path = src_path,
        .dst_path = dst_path,
        .src_off = src_off,
        .dst_off = dst_off,
        .length = length,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const src = try write.resolvePathTx(t, ctx.start_sv, ctx.src_path);
            if (src.is_empty_subvol_stub or !src.item.isRegular()) return fs_mod.FsError.IsDir;

            const dst_parent = try write.resolveParent(t, ctx.start_sv, ctx.dst_path);
            const dst_tree = try t.tree(dst_parent.parent.subvol_id);
            const now = ondisk.Timespec.nowUtc();

            var dst_ino: u64 = 0;
            if (try write.lookupInDirTx(t, dst_tree, dst_parent.parent.ino, dst_parent.name)) |di| {
                if (di.location.key_type == c.root_item_key or di.file_type == c.ft_dir) return fs_mod.FsError.IsDir;
                dst_ino = di.location.objectid;
            } else {
                const created = try write.createInodeInDir(t, dst_tree, dst_parent.parent.ino, dst_parent.name, src.item.mode, c.ft_reg_file, now);
                dst_ino = created.ino;
                var din = created.inode;
                din.flags = (din.flags & ~(c.inode_nodatasum | c.inode_nodatacow)) |
                    (src.item.flags & (c.inode_nodatasum | c.inode_nodatacow));
                const dib = din.toBytes();
                try dst_tree.put(.{ .objectid = dst_ino, .key_type = c.inode_item_key, .offset = 0 }, &dib);
            }

            try cloneRangeTx(t, src.subvol_id, src.ino, dst_parent.parent.subvol_id, dst_ino, ctx.src_off, ctx.dst_off, ctx.length, false, now);
        }
    }.exec);
}

/// Inode-bound zero-copy range clone (used directly by WinFsp `FSCTL_DUPLICATE_EXTENTS_TO_FILE` / `cbControl`).
pub fn cloneRangeByIno(fs: *FS, src_subvol: u64, src_ino: u64, dst_subvol: u64, dst_ino: u64, src_off: u64, dst_off: u64, length: u64) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try write.flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    const Ctx = struct { src_sv: u64, src_ino: u64, dst_sv: u64, dst_ino: u64, src_off: u64, dst_off: u64, length: u64 };
    try write.runTxLocked(fs, do_sync, Ctx{
        .src_sv = src_subvol,
        .src_ino = src_ino,
        .dst_sv = dst_subvol,
        .dst_ino = dst_ino,
        .src_off = src_off,
        .dst_off = dst_off,
        .length = length,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const now = ondisk.Timespec.nowUtc();
            try cloneRangeTx(t, ctx.src_sv, ctx.src_ino, ctx.dst_sv, ctx.dst_ino, ctx.src_off, ctx.dst_off, ctx.length, false, now);
        }
    }.exec);
}

fn cloneRangeTx(
    t: *Tx,
    src_subvol: u64,
    src_ino: u64,
    dst_subvol: u64,
    dst_ino: u64,
    src_off: u64,
    dst_off: u64,
    length: u64,
    replace_entire_dst: bool,
    now: ondisk.Timespec,
) !void {
    const sector_size: u64 = t.fs.sb.sectorsize;
    if (src_off % sector_size != 0 or dst_off % sector_size != 0) return fs_mod.FsError.InvalidPath;

    var src_tree_val = try write.readOnlyOrActiveTree(t, src_subvol);
    const src_inode = try write.getInodeTx(&src_tree_val, src_ino);
    if (!src_inode.isRegular()) return fs_mod.FsError.IsDir;

    const dst_tree = try t.tree(dst_subvol);
    var dst_inode = try write.getInodeTx(dst_tree, dst_ino);
    if (!dst_inode.isRegular()) return fs_mod.FsError.IsDir;
    if ((dst_inode.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;

    // DATASUM vs NODATASUM files cannot share physical extents because CSUM_TREE applies per physical extent.
    if ((src_inode.flags & c.inode_nodatasum) != (dst_inode.flags & c.inode_nodatasum)) {
        return fs_mod.FsError.Unsupported;
    }

    if (length == 0) return;
    if (src_off > src_inode.size or length > src_inode.size - src_off) return fs_mod.FsError.InvalidPath;

    const clones_to_eof = (src_off + length == src_inode.size);
    if (!clones_to_eof and length % sector_size != 0) return fs_mod.FsError.InvalidPath;

    const aligned_len = alloc_mod.alignUp(length, sector_size);
    const src_end_aligned = src_off + aligned_len;
    const dst_end_aligned = dst_off + aligned_len;

    // Reject overlapping self-clone ranges.
    if (src_subvol == dst_subvol and src_ino == dst_ino) {
        if (src_off < dst_end_aligned and dst_off < src_end_aligned) {
            return fs_mod.FsError.InvalidPath;
        }
    }

    // Snapshot source extents BEFORE mutating dst (safe even for non-overlapping self-clones).
    const src_exts = try write.listInodeExtentsTx(t, &src_tree_val, src_ino);

    // Inline source extent handling (inline extents have no physical disk block to share).
    if (src_exts.items.len == 1 and src_exts.items[0].extent_type == c.file_extent_inline) {
        const ex = src_exts.items[0];
        if (replace_entire_dst and src_off == 0 and dst_off == 0 and length == src_inode.size and
            (dst_inode.flags & (c.inode_nocompress | c.inode_nodatacow)) == 0)
        {
            var copy_fe = ex;
            copy_fe.generation = t.gen;
            const feb = try copy_fe.marshal(t.allocator);
            try dst_tree.put(.{ .objectid = dst_ino, .key_type = c.extent_data_key, .offset = 0 }, feb);
            dst_inode.size = src_inode.size;
            dst_inode.nbytes = src_inode.nbytes;
            dst_inode.transid = t.gen;
            dst_inode.sequence += 1;
            dst_inode.mtime = now;
            dst_inode.ctime = now;
            const in_b = dst_inode.toBytes();
            try dst_tree.put(.{ .objectid = dst_ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
            return;
        }
        // Copy decompressed inline bytes into dst via writeInodeDataTx.
        const plain = if (ex.compression != c.compress_none)
            try @import("compress.zig").decompressExtent(t.allocator, ex.compression, ex.inline_data, @intCast(ex.ram_bytes), @intCast(sector_size))
        else
            ex.inline_data;
        const start_u: usize = @intCast(@min(src_off, plain.len));
        const end_u: usize = @intCast(@min(src_off + length, plain.len));
        if (end_u > start_u) {
            const clone_comp = if (ex.compression != c.compress_none) ex.compression else t.fs.default_compress;
            try write.writeInodeDataTxWithOpts(t, dst_subvol, dst_tree, dst_ino, plain[start_u..end_u], dst_off, now, .{ .compress = clone_comp });
        }
        return;
    }

    // Promote destination inline extent if it currently has one.
    var dst_exts = try write.listInodeExtentsTx(t, dst_tree, dst_ino);
    if (dst_exts.items.len == 1 and dst_exts.items[0].extent_type == c.file_extent_inline) {
        _ = try write.promoteInlineToRegularTx(t, dst_subvol, dst_tree, dst_ino, dst_inode);
        dst_exts = try write.listInodeExtentsTx(t, dst_tree, dst_ino);
    }

    // Split / trim / drop existing destination extents overlapping [dst_off, dst_end_aligned).
    for (dst_exts.items) |fe| {
        const ext_start = fe.file_offset;
        const ext_end = fe.file_offset + fe.num_bytes;
        if (ext_end <= dst_off or ext_start >= dst_end_aligned) continue;

        const is_real = (fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0;
        if (ext_start >= dst_off and ext_end <= dst_end_aligned) {
            _ = try dst_tree.delete(.{ .objectid = dst_ino, .key_type = c.extent_data_key, .offset = ext_start });
            if (is_real) {
                try t.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, dst_subvol, dst_ino, ext_start -% fe.offset);
            }
        } else if (ext_start < dst_off and ext_end <= dst_end_aligned) {
            var trimmed = fe;
            trimmed.generation = t.gen;
            trimmed.num_bytes = dst_off - ext_start;
            if (!is_real) trimmed.ram_bytes = trimmed.num_bytes;
            const tb = try trimmed.marshal(t.allocator);
            try dst_tree.put(.{ .objectid = dst_ino, .key_type = c.extent_data_key, .offset = ext_start }, tb);
        } else if (ext_start >= dst_off and ext_end > dst_end_aligned) {
            _ = try dst_tree.delete(.{ .objectid = dst_ino, .key_type = c.extent_data_key, .offset = ext_start });
            const delta = dst_end_aligned - ext_start;
            var trimmed = fe;
            trimmed.file_offset = dst_end_aligned;
            trimmed.generation = t.gen;
            trimmed.num_bytes = ext_end - dst_end_aligned;
            if (is_real) {
                trimmed.offset += delta;
            } else {
                trimmed.ram_bytes = trimmed.num_bytes;
            }
            const tb = try trimmed.marshal(t.allocator);
            try dst_tree.put(.{ .objectid = dst_ino, .key_type = c.extent_data_key, .offset = dst_end_aligned }, tb);
        } else {
            var left_fe = fe;
            left_fe.generation = t.gen;
            left_fe.num_bytes = dst_off - ext_start;
            if (!is_real) left_fe.ram_bytes = left_fe.num_bytes;
            const lb = try left_fe.marshal(t.allocator);
            try dst_tree.put(.{ .objectid = dst_ino, .key_type = c.extent_data_key, .offset = ext_start }, lb);

            var right_fe = fe;
            right_fe.file_offset = dst_end_aligned;
            right_fe.generation = t.gen;
            right_fe.num_bytes = ext_end - dst_end_aligned;
            if (is_real) {
                right_fe.offset += dst_end_aligned - ext_start;
                try t.queueDataRefAdd(fe.disk_bytenr, fe.disk_num_bytes, dst_subvol, dst_ino, ext_start -% fe.offset);
            } else {
                right_fe.ram_bytes = right_fe.num_bytes;
            }
            const rb = try right_fe.marshal(t.allocator);
            try dst_tree.put(.{ .objectid = dst_ino, .key_type = c.extent_data_key, .offset = dst_end_aligned }, rb);
        }
    }

    // Share every physical source extent overlapping [src_off, src_end_aligned) with zero data copy!
    for (src_exts.items) |fe| {
        const ext_start = fe.file_offset;
        const ext_end = fe.file_offset + fe.num_bytes;
        if (ext_end <= src_off or ext_start >= src_end_aligned) continue;
        if (fe.disk_bytenr == 0) continue; // sparse hole (filled by ensureExplicitHolesIfNeededTx if !no_holes)

        const ov_start = @max(ext_start, src_off);
        const ov_end = @min(ext_end, src_end_aligned);
        const ov_len = ov_end - ov_start;
        const new_file_off = dst_off + (ov_start - src_off);
        const new_ext_off = fe.offset + (ov_start - ext_start);

        const cloned_fe: ondisk.FileExtent = .{
            .file_offset = new_file_off,
            .generation = t.gen,
            .ram_bytes = fe.ram_bytes,
            .compression = fe.compression,
            .encryption = fe.encryption,
            .other_encoding = fe.other_encoding,
            .extent_type = fe.extent_type,
            .disk_bytenr = fe.disk_bytenr,
            .disk_num_bytes = fe.disk_num_bytes,
            .offset = new_ext_off,
            .num_bytes = ov_len,
        };
        const feb = try cloned_fe.marshal(t.allocator);
        try dst_tree.put(.{ .objectid = dst_ino, .key_type = c.extent_data_key, .offset = new_file_off }, feb);

        // Wrapping subtraction matches Linux `btrfs_extent_data_ref.offset = file_offset - fe.offset`!
        try t.queueDataRefAdd(fe.disk_bytenr, fe.disk_num_bytes, dst_subvol, dst_ino, new_file_off -% new_ext_off);
    }

    dst_inode.size = if (replace_entire_dst) length else @max(dst_inode.size, dst_off + length);
    try write.ensureExplicitHolesIfNeededTx(t, dst_tree, dst_ino, dst_inode.size);
    dst_inode.nbytes = try write.computeInodeNBytesTx(t, dst_tree, dst_ino);
    dst_inode.transid = t.gen;
    dst_inode.sequence += 1;
    dst_inode.mtime = now;
    dst_inode.ctime = now;
    const in_b = dst_inode.toBytes();
    try dst_tree.put(.{ .objectid = dst_ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
}

// --- Dirty Log Tree (sb.log_root != 0) Detection, Safe Replay & Cleanup ---

fn collectLogBlockAddrs(
    fs: *FS,
    alloc: std.mem.Allocator,
    bytenr: u64,
    exp: btree.NodeExpectation,
    depth: u8,
    visited: *std.AutoHashMapUnmanaged(u64, void),
    addrs: *std.ArrayList(u64),
) anyerror!void {
    if (depth >= c.max_level) return btree.TreeError.CorruptTreeBlock;
    if (visited.contains(bytenr)) return btree.TreeError.CorruptTreeBlock;
    const blk = try fs.readNodeExpected(bytenr, exp);
    defer blk.release();
    try visited.put(alloc, bytenr, {});
    try addrs.append(alloc, bytenr);
    if (blk.header.level > 0) {
        for (0..blk.header.nritems) |i| {
            const kp = blk.keyPtr(i);
            try collectLogBlockAddrs(fs, alloc, kp.blockptr, .{
                .level = blk.header.level - 1,
                .gen = kp.generation,
                .first_key = kp.key,
            }, depth + 1, visited, addrs);
        }
    }
}

/// Safely replays and clears a dirty fsync log tree (`sb.log_root != 0`) on RW open.
/// 1. Walks `sb.log_root` + per-subvolume log trees, pinning all log tree block addresses in SpaceAllocator
///    so new COW metadata never overwrites them before commit (automatically reclaimed on `onTxCommitted()`).
/// 2. Replays valid fsync'd inodes, inode refs / dir entries, xattrs, file extents, and CSUM_TREE entries.
/// 3. If the log tree is corrupt/unreadable (e.g. torn power-loss write), returns an error WITHOUT mutating
///    disk state so `FS.openMulti` degrades cleanly to forced read-only mode (`read_only_forced = true`).
pub fn recoverLogTreeLocked(fs: *FS) !void {
    if (fs.read_only or fs.sb.log_root == 0) return;

    const gen_override: ?u64 = if (fs.sb.log_root_transid > fs.sb.generation)
        fs.sb.log_root_transid
    else
        null;

    const t = try Tx.beginWithGen(fs, gen_override);
    defer t.deinit();
    t.clear_log_root = true;

    try replayLogTreesBestEffort(t, fs.sb.log_root);

    // Ensure ROOT_TREE root block is COWed at `t.gen` so `sb.root` header.generation == `new_sb.generation`!
    const root_tree = try t.tree(c.root_tree_objectid);
    if (!root_tree.dirty) {
        try root_tree.touchRoot();
    }

    try t.commit(true);
}

fn replayLogTreesBestEffort(t: *Tx, log_root_bytenr: u64) !void {
    const node_size: u64 = t.fs.sb.nodesize;
    var log_blocks: std.ArrayList(u64) = .empty;
    var visited_log: std.AutoHashMapUnmanaged(u64, void) = .empty;

    // 1. Collect & pin root-of-log-trees blocks with strict level/generation/depth bounds.
    try collectLogBlockAddrs(t.fs, t.allocator, log_root_bytenr, .{
        .level = t.fs.sb.log_root_level,
        .gen = if (t.fs.sb.log_root_transid != 0) t.fs.sb.log_root_transid else null,
    }, 0, &visited_log, &log_blocks);

    // 2. Discover per-subvolume log ROOT_ITEMs.
    const SubvolLog = struct { subvol_id: u64, log_bytenr: u64, level: u8, gen: u64 };
    var sv_logs: std.ArrayList(SubvolLog) = .empty;
    const RootScanCtx = struct {
        alloc: std.mem.Allocator,
        list: *std.ArrayList(SubvolLog),
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            if (item.key.key_type != c.root_item_key) return;
            const ri = try ondisk.RootItem.parse(item.data);
            if (ri.bytenr != 0) {
                try ctx.list.append(ctx.alloc, .{
                    .subvol_id = item.key.objectid,
                    .log_bytenr = ri.bytenr,
                    .level = ri.level,
                    .gen = ri.generation,
                });
            }
        }
    };
    var rctx: RootScanCtx = .{ .alloc = t.allocator, .list = &sv_logs };
    try t.fs.scanRange(
        log_root_bytenr,
        .{ .objectid = 0, .key_type = 0, .offset = 0 },
        .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
        &rctx,
        RootScanCtx.onItem,
    );

    for (sv_logs.items) |sl| {
        try collectLogBlockAddrs(t.fs, t.allocator, sl.log_bytenr, .{
            .level = sl.level,
            .gen = if (sl.gen != 0) sl.gen else null,
        }, 0, &visited_log, &log_blocks);
    }
    for (log_blocks.items) |addr| {
        try t.space.pinRange(addr, node_size);
    }

    // 3. Replay each subvolume's fsync log items strictly (fail without clearing log_root if any item cannot be replayed 100%).
    for (sv_logs.items) |sl| {
        const sv_ri = t.fs.subvols.get(sl.subvol_id) orelse return error.LogReplayIncomplete;
        if ((sv_ri.flags & c.root_subvol_readonly) != 0) return error.LogReplayIncomplete;

        var items: std.ArrayList(btree.LeafItem) = .empty;
        const LogScanCtx = struct {
            alloc: std.mem.Allocator,
            list: *std.ArrayList(btree.LeafItem),
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                const dup: []u8 = if (item.data.len > 0) try ctx.alloc.dupe(u8, item.data) else &.{};
                try ctx.list.append(ctx.alloc, .{ .key = item.key, .data = dup });
            }
        };
        var lctx: LogScanCtx = .{ .alloc = t.allocator, .list = &items };
        try t.fs.scanRange(
            sl.log_bytenr,
            .{ .objectid = 0, .key_type = 0, .offset = 0 },
            .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
            &lctx,
            LogScanCtx.onItem,
        );

        const fs_tree = try t.tree(sl.subvol_id);
        const now = ondisk.Timespec.nowUtc();

        // Pass A: Validate all log item types & replay logged EXTENT_CSUM / reserve new logged data extents BEFORE COWing!
        for (items.items) |it| {
            if (it.key.objectid == c.extent_csum_objectid and it.key.key_type == c.extent_csum_key) {
                try t.queueRawCsumWrite(it.key.offset, it.data);
            } else if (it.key.key_type == c.extent_data_key) {
                const fe = ondisk.FileExtent.parse(it.key.offset, it.data) catch return error.LogReplayIncomplete;
                if ((fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0) {
                    const existing_refs = try t.queryDataExtentRefs(fe.disk_bytenr, fe.disk_num_bytes);
                    if (existing_refs == 0) {
                        try t.space.reserveRange(fe.disk_bytenr, fe.disk_num_bytes);
                    }
                }
            } else switch (it.key.key_type) {
                c.inode_item_key, c.xattr_item_key, c.inode_ref_key => {},
                else => {
                    // Reject any log item type we cannot replay with 100% fidelity so sb.log_root is preserved
                    // and the volume degrades cleanly to read-only without losing fsync'd data!
                    return error.LogReplayIncomplete;
                },
            }
        }

        // Pass B: Replay INODE_ITEMs, XATTR_ITEMs, INODE_REFs (ensuring DIR_ITEM/DIR_INDEX), and EXTENT_DATAs.
        var touched_inodes: std.AutoHashMapUnmanaged(u64, void) = .empty;

        for (items.items) |it| {
            switch (it.key.key_type) {
                c.inode_item_key => {
                    var in = ondisk.InodeItem.parse(it.data) catch return error.LogReplayIncomplete;
                    in.transid = t.gen;
                    const ib = in.toBytes();
                    try fs_tree.put(it.key, &ib);
                    try touched_inodes.put(t.allocator, it.key.objectid, {});
                },
                c.xattr_item_key => {
                    try fs_tree.put(it.key, it.data);
                },
                c.inode_ref_key => {
                    const child_ino = it.key.objectid;
                    const parent_ino = it.key.offset;
                    const refs = ondisk.InodeRef.parseAll(t.allocator, it.data) catch return error.LogReplayIncomplete;
                    for (refs) |r| {
                        if (std.mem.eql(u8, r.name, "..")) continue;
                        const child_in = write.getInodeTx(fs_tree, child_ino) catch return error.LogReplayIncomplete;
                        const ftype: u8 = if (child_in.isDir())
                            c.ft_dir
                        else if (child_in.isSymlink())
                            c.ft_symlink
                        else
                            c.ft_reg_file;

                        if (try write.lookupInDirTx(t, fs_tree, parent_ino, r.name)) |existing| {
                            if (existing.location.key_type == c.inode_item_key and existing.location.objectid == child_ino) {
                                // Already linked to the exact same inode -> idempotent no-op.
                                continue;
                            }
                            // ZIG-LOG-NAME-CONFLICT: Name collides with a DIFFERENT inode or subvolume!
                            // Per Linux 6.18 tree-log semantics, non-directory conflicts are resolved by unlinking the
                            // old non-directory dentry first; directory/subvolume conflicts cannot be resolved here so
                            // fail replay strictly to preserve sb.log_root and force read-only!
                            if (existing.location.key_type != c.inode_item_key or existing.file_type == c.ft_dir or child_in.isDir()) {
                                return error.LogReplayIncomplete;
                            }
                            try write.unlinkInDirTx(t, sl.subvol_id, fs_tree, parent_ino, r.name, now);
                            try write.attachDirEntryTx(t, fs_tree, parent_ino, r.name, child_ino, ftype, now);
                        } else {
                            try write.attachDirEntryTx(t, fs_tree, parent_ino, r.name, child_ino, ftype, now);
                        }
                    }
                },
                c.extent_data_key => {
                    const ino = it.key.objectid;
                    const fe = ondisk.FileExtent.parse(it.key.offset, it.data) catch return error.LogReplayIncomplete;

                    // Drop/trim any old extents in fs_tree overlapping [fe.file_offset, fe.file_offset + fe.num_bytes).
                    if (fe.extent_type == c.file_extent_inline) {
                        const old_exts = try write.listInodeExtentsTx(t, fs_tree, ino);
                        for (old_exts.items) |ofe| {
                            _ = try fs_tree.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ofe.file_offset });
                            if ((ofe.extent_type == c.file_extent_reg or ofe.extent_type == c.file_extent_prealloc) and ofe.disk_bytenr != 0) {
                                try t.queueDataFree(ofe.disk_bytenr, ofe.disk_num_bytes, sl.subvol_id, ino, ofe.file_offset -% ofe.offset);
                            }
                        }
                        var new_fe = fe;
                        new_fe.generation = t.gen;
                        const feb = try new_fe.marshal(t.allocator);
                        try fs_tree.put(it.key, feb);
                    } else {
                        const win_start = fe.file_offset;
                        const win_end = fe.file_offset + fe.num_bytes;
                        const old_exts = try write.listInodeExtentsTx(t, fs_tree, ino);
                        var already_same = false;
                        for (old_exts.items) |ofe| {
                            if (ofe.file_offset == fe.file_offset and ofe.disk_bytenr == fe.disk_bytenr and
                                ofe.disk_num_bytes == fe.disk_num_bytes and ofe.offset == fe.offset and
                                ofe.num_bytes == fe.num_bytes and ofe.extent_type == fe.extent_type)
                            {
                                already_same = true;
                                break;
                            }
                        }
                        if (!already_same) {
                            for (old_exts.items) |ofe| {
                                const ext_start = ofe.file_offset;
                                const ext_end = ofe.file_offset + ofe.num_bytes;
                                if (ext_end <= win_start or ext_start >= win_end) continue;
                                const is_real = (ofe.extent_type == c.file_extent_reg or ofe.extent_type == c.file_extent_prealloc) and ofe.disk_bytenr != 0;
                                if (ext_start >= win_start and ext_end <= win_end) {
                                    _ = try fs_tree.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start });
                                    if (is_real) try t.queueDataFree(ofe.disk_bytenr, ofe.disk_num_bytes, sl.subvol_id, ino, ext_start -% ofe.offset);
                                } else if (ext_start < win_start and ext_end <= win_end) {
                                    var trimmed = ofe;
                                    trimmed.generation = t.gen;
                                    trimmed.num_bytes = win_start - ext_start;
                                    if (!is_real) trimmed.ram_bytes = trimmed.num_bytes;
                                    const tb = try trimmed.marshal(t.allocator);
                                    try fs_tree.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start }, tb);
                                } else if (ext_start >= win_start and ext_end > win_end) {
                                    _ = try fs_tree.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start });
                                    var trimmed = ofe;
                                    trimmed.file_offset = win_end;
                                    trimmed.generation = t.gen;
                                    trimmed.num_bytes = ext_end - win_end;
                                    if (is_real) trimmed.offset += win_end - ext_start else trimmed.ram_bytes = trimmed.num_bytes;
                                    const tb = try trimmed.marshal(t.allocator);
                                    try fs_tree.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = win_end }, tb);
                                } else {
                                    var left_fe = ofe;
                                    left_fe.generation = t.gen;
                                    left_fe.num_bytes = win_start - ext_start;
                                    if (!is_real) left_fe.ram_bytes = left_fe.num_bytes;
                                    const lb = try left_fe.marshal(t.allocator);
                                    try fs_tree.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start }, lb);

                                    var right_fe = ofe;
                                    right_fe.file_offset = win_end;
                                    right_fe.generation = t.gen;
                                    right_fe.num_bytes = ext_end - win_end;
                                    if (is_real) {
                                        right_fe.offset += win_end - ext_start;
                                        try t.queueDataRefAdd(ofe.disk_bytenr, ofe.disk_num_bytes, sl.subvol_id, ino, ext_start -% ofe.offset);
                                    } else {
                                        right_fe.ram_bytes = right_fe.num_bytes;
                                    }
                                    const rb = try right_fe.marshal(t.allocator);
                                    try fs_tree.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = win_end }, rb);
                                }
                            }

                            var new_fe = fe;
                            new_fe.generation = t.gen;
                            const feb = try new_fe.marshal(t.allocator);
                            try fs_tree.put(it.key, feb);
                            if (fe.disk_bytenr != 0) {
                                try t.queueDataRefAdd(fe.disk_bytenr, fe.disk_num_bytes, sl.subvol_id, ino, fe.file_offset -% fe.offset);
                            }
                        }
                    }
                    try touched_inodes.put(t.allocator, ino, {});
                },
                else => {},
            }
        }

        // Reconcile nbytes & explicit holes for all replayed inodes.
        var tit = touched_inodes.keyIterator();
        while (tit.next()) |ino_ptr| {
            var in = write.getInodeTx(fs_tree, ino_ptr.*) catch continue;
            if (!in.isRegular()) continue;
            try write.ensureExplicitHolesIfNeededTx(t, fs_tree, ino_ptr.*, in.size);
            in.nbytes = try write.computeInodeNBytesTx(t, fs_tree, ino_ptr.*);
            const ib = in.toBytes();
            try fs_tree.put(.{ .objectid = ino_ptr.*, .key_type = c.inode_item_key, .offset = 0 }, &ib);
        }
    }
}
