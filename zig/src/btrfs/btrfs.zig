const std = @import("std");
pub const constants = @import("constants.zig");
pub const csum = @import("csum.zig");
pub const cpu_features = @import("cpu_features.zig");
pub const simd_bytes = @import("simd_bytes.zig");
pub const zstd_encode = @import("zstd_encode.zig");
pub const compress = @import("compress.zig");
pub const ondisk = @import("ondisk.zig");
pub const extent_ondisk = @import("extent_ondisk.zig");
pub const chunk = @import("chunk.zig");
pub const btree = @import("btree.zig");
pub const cache = @import("cache.zig");
pub const writeback = @import("writeback.zig");
pub const fs = @import("fs.zig");
pub const allocator_mod = @import("allocator.zig");
pub const btree_cow = @import("btree_cow.zig");
pub const tx = @import("tx.zig");
pub const write = @import("write.zig");
pub const subvol = @import("subvol.zig");
pub const ops = @import("ops.zig");
pub const quota = @import("quota.zig");
pub const verity = @import("verity.zig");
pub const sendrecv = @import("sendrecv.zig");
pub const mkfs = @import("mkfs.zig");

pub const ScrubReport = ops.ScrubReport;
pub const BalanceOptions = ops.BalanceOptions;
pub const BalanceReport = ops.BalanceReport;
pub const DiscardReport = ops.DiscardReport;
pub const QgroupStatus = quota.QgroupStatus;
pub const QgroupInfo = quota.QgroupInfo;
pub const QgroupLimit = quota.QgroupLimit;
pub const QgroupEntry = quota.QgroupEntry;
pub const QuotaReport = quota.QuotaReport;
pub const SendOptions = sendrecv.SendOptions;
pub const ReceiveReport = sendrecv.ReceiveReport;
pub const MkfsOptions = mkfs.MkfsOptions;
pub const MkfsReport = mkfs.MkfsReport;

pub fn freeXattrNames(allocator: std.mem.Allocator, names: [][]u8) void {
    for (names) |n| allocator.free(n);
    allocator.free(names);
}

pub const FS = fs.FS;
pub const OpenOptions = fs.OpenOptions;
pub const FsError = fs.FsError;
pub const StatInfo = fs.StatInfo;
pub const FileInfo = fs.FileInfo;
pub const DirEntry = fs.DirEntry;
pub const DirEntryStat = fs.DirEntryStat;
pub const SubvolInfo = fs.SubvolInfo;
pub const StatFSInfo = fs.StatFSInfo;
pub const VerifyReport = fs.VerifyReport;
pub const freeDirEntries = fs.freeDirEntries;
pub const freeDirEntryStats = fs.freeDirEntryStats;
pub const freeSubvolInfos = fs.freeSubvolInfos;

test {
    _ = csum;
    _ = simd_bytes;
    _ = zstd_encode;
    _ = compress;
    _ = chunk;
    _ = cache;
    _ = writeback;
    _ = @import("wsl_test_util.zig");
    _ = @import("readonly_test.zig");
    _ = @import("rw_test.zig");
    _ = @import("perf_test.zig");
    _ = @import("modern_test.zig");
    _ = @import("raid_test.zig");
    _ = @import("phase6_test.zig");
    _ = @import("mkfs_test.zig");
}
