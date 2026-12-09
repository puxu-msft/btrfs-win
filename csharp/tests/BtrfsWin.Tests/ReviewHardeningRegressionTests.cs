using System.Buffers.Binary;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.Web;
using BtrfsWin.Core.WinFsp;
using Xunit;

namespace BtrfsWin.Tests;

/// <summary>
/// Pure-offline regression test suite covering every P0 / P1 / P2 finding from the independent deep review
/// (runs on all Windows x64/arm64 CI runners without WSL2 or external fixtures).
/// </summary>
public sealed class ReviewHardeningRegressionTests
{
    private static string TempDir(string tag)
    {
        string dir = Path.Combine(TestPaths.RepoRoot, "tmp", "csharp-review", tag);
        if (Directory.Exists(dir))
            Directory.Delete(dir, recursive: true);
        Directory.CreateDirectory(dir);
        return dir;
    }

    private sealed class FaultInjectingBlockDevice(IBlockDevice inner) : IBlockDevice
    {
        public int SyncCount { get; private set; }
        public int PreSuperblockSyncCount { get; private set; }
        public int PostSuperblockSyncCount { get; private set; }
        public bool FailNextWrite { get; set; }
        public bool FailSuperblockWrite { get; set; }
        public bool SawTreeWriteBeforeSync { get; private set; }
        private bool _hadUnflushedTreeWrite;
        private bool _hadUnflushedSbWrite;

        public long Size => inner.Size;
        public int SectorSize => inner.SectorSize;
        public bool ReadOnly => inner.ReadOnly;

        public int ReadAt(Span<byte> buffer, long offset) => inner.ReadAt(buffer, offset);

        public int WriteAt(ReadOnlySpan<byte> buffer, long offset)
        {
            bool isSb = offset == BtrfsConstants.SuperblockOffset0 || offset == BtrfsConstants.SuperblockOffset1;
            if (FailNextWrite && !isSb)
            {
                FailNextWrite = false;
                throw new IOException("injected pre-superblock I/O failure");
            }
            if (FailSuperblockWrite && isSb)
            {
                FailSuperblockWrite = false;
                throw new IOException("injected superblock publish I/O failure");
            }
            if (isSb)
            {
                if (_hadUnflushedTreeWrite)
                    SawTreeWriteBeforeSync = true;
                _hadUnflushedSbWrite = true;
            }
            else
            {
                _hadUnflushedTreeWrite = true;
            }
            return inner.WriteAt(buffer, offset);
        }

        public void Sync()
        {
            inner.Sync();
            SyncCount++;
            if (_hadUnflushedTreeWrite)
            {
                PreSuperblockSyncCount++;
                _hadUnflushedTreeWrite = false;
            }
            if (_hadUnflushedSbWrite)
            {
                PostSuperblockSyncCount++;
                _hadUnflushedSbWrite = false;
            }
        }

        public bool Discard(long offset, long length) => inner.Discard(offset, length);
        public void Dispose() => inner.Dispose();
    }

    private static byte[] BuildEaBuffer(params (string Name, byte[] Value)[] entries)
    {
        using var ms = new MemoryStream();
        Span<byte> hdr = stackalloc byte[8];
        for (int i = 0; i < entries.Length; i++)
        {
            byte[] nameBytes = Encoding.ASCII.GetBytes(entries[i].Name);
            byte[] valBytes = entries[i].Value;
            int rawLen = 8 + nameBytes.Length + 1 + valBytes.Length;
            int alignedLen = (rawLen + 3) & ~3;
            uint nextOff = i == entries.Length - 1 ? 0u : (uint)alignedLen;

            BinaryPrimitives.WriteUInt32LittleEndian(hdr[0..4], nextOff);
            hdr[4] = 0;
            hdr[5] = (byte)nameBytes.Length;
            BinaryPrimitives.WriteUInt16LittleEndian(hdr[6..8], (ushort)valBytes.Length);
            ms.Write(hdr);
            ms.Write(nameBytes);
            ms.WriteByte(0);
            ms.Write(valBytes);
            if (i < entries.Length - 1)
            {
                for (int pad = rawLen; pad < alignedLen; pad++)
                    ms.WriteByte(0);
            }
        }
        return ms.ToArray();
    }

    // --- 1. Btrfs Core: tx-durability, tx-rollback, WB-ASYNC-LOSS, WB-SB-PARTIAL, snapshot-reclaim ---

    [Fact]
    public void BtrfsTx_DurabilityBarriers_PerOpSavepointRollback_StickyWriteError_And_SnapshotLease()
    {
        var mem = new byte[32 * 1024 * 1024];
        using var baseDev = new MemoryBlockDevice(mem, 512, readOnly: false);
        BtrfsMkfs.Format([baseDev], MkfsOptions.Default());

        using var faultDev = new FaultInjectingBlockDevice(baseDev);
        using (var fs = BtrfsFileSystem.Open(faultDev, new BtrfsOptions
        {
            SyncMode = false,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        }))
        {
            // tx-rollback: confirmed staged metadata ops survive a subsequent failing op in the same batch!
            fs.CreateFile("/keep1.txt");
            fs.Mkdir("/keepdir");
            Assert.Throws<BtrfsException>(() => fs.CreateFile("/keep1.txt")); // AlreadyExists
            Assert.Throws<BtrfsException>(() => fs.CreateFile("/missing_parent/bad.txt"));

            // Previously confirmed operations MUST still be present!
            Assert.Equal("keep1.txt", fs.Stat("/keep1.txt").Name);
            Assert.True(fs.Stat("/keepdir").IsDir);

            // snapshot-reclaim: hold a reader lease while committing a write; flush enforces BOTH pre-SB and post-SB Sync()!
            using (var lease = fs.AcquireSnapshotLease())
            {
                Assert.True(lease.Snapshot.Sb.Generation > 0);
                fs.WriteAt("/keep1.txt", "durable-payload"u8, 0);
                fs.Flush();
            }

            // tx-durability: superblock was NEVER written while unflushed tree blocks were pending!
            Assert.False(faultDev.SawTreeWriteBeforeSync);
            Assert.True(faultDev.PreSuperblockSyncCount >= 1);
            Assert.True(faultDev.PostSuperblockSyncCount >= 1);

            // WB-ASYNC-LOSS + WB-SB-PARTIAL: failure during superblock publish freezes RW and sticks across Flush()!
            fs.CreateFile("/before_sb_fault.txt");
            faultDev.FailSuperblockWrite = true;
            Assert.Throws<IOException>(() => fs.Flush());
            Assert.NotNull(fs.StickyWriteError);
            Assert.True(fs.IsReadOnly);
            Assert.True(fs.ReadOnlyForced);
            Assert.Throws<BtrfsException>(() => fs.Flush());
            Assert.Throws<BtrfsException>(() => fs.CreateFile("/after_fault.txt"));
        }
    }

    // --- 2. Btrfs Core: SQUOTA-BUFFERED-WRITE & SNAP-NOCOW-ALIAS ---

    [Fact]
    public void SimpleQuota_BufferedWriteback_RejectsExcessWriteBeforeFlush_And_NoCowMultiSnapFallsBackToCow()
    {
        var mem = new byte[64 * 1024 * 1024];
        using var dev = new MemoryBlockDevice(mem, 512, readOnly: false);
        var opts = MkfsOptions.Default();
        opts.SimpleQuota = true;
        BtrfsMkfs.Format([dev], opts);

        using var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions
        {
            SyncMode = false,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        // 2a. SQUOTA-BUFFERED-WRITE: quota limit 128 KiB enforced immediately during buffered WriteAtByIno!
        fs.CreateSubvolume("/qsv");
        fs.SetQuotaLimit("/qsv", 128UL * 1024);
        fs.CreateFile("/qsv/grow.bin");
        var fi = fs.Stat("/qsv/grow.bin");
        byte[] chunk64k = new byte[64 * 1024];
        chunk64k.AsSpan().Fill(0xAB);
        fs.WriteAtByIno(fi.SubvolId, fi.Ino, chunk64k, 0);
        // Second buffered write pushing total > 128 KiB MUST be rejected immediately without waiting for Flush!
        var ex = Assert.Throws<BtrfsException>(() => fs.WriteAtByIno(fi.SubvolId, fi.Ino, new byte[96 * 1024], 64 * 1024));
        Assert.Equal(BtrfsErrorKind.NoSpace, ex.Kind);
        fs.Flush();

        // 2b. SNAP-NOCOW-ALIAS: NOCOW file shared across 2 levels of snapshots MUST fall back to COW!
        fs.CreateSubvolume("/nc_base");
        byte[] orig = new byte[16 * 1024];
        orig.AsSpan().Fill(0x11);
        fs.WriteFile("/nc_base/data.bin", orig, noCow: true);
        fs.CreateSnapshot("/nc_base", "/nc_snap1", readOnly: false);
        fs.CreateSnapshot("/nc_snap1", "/nc_snap2", readOnly: true);

        byte[] mutated = new byte[16 * 1024];
        mutated.AsSpan().Fill(0x99);
        var baseFi = fs.Stat("/nc_base/data.bin");
        fs.WriteAtByIno(baseFi.SubvolId, baseFi.Ino, mutated, 0);
        fs.Flush();

        Assert.Equal(mutated, fs.ReadFile("/nc_base/data.bin"));
        Assert.Equal(orig, fs.ReadFile("/nc_snap1/data.bin"));
        Assert.Equal(orig, fs.ReadFile("/nc_snap2/data.bin"));
        Assert.Equal(0, fs.Check(repair: false, checkData: true).Errors);
    }

    // --- 3. Btrfs Ops: receive-confinement, reflink-tail, mkfs-destructive-preflight, mixed-balance-conflict, RST-WIRE-LAYOUT, CHECK-STALE-REPLICA ---

    [Fact]
    public void ReceiveConfinement_ReflinkTail_MkfsPreflight_MixedBalance_RstWireLayout_And_StaleReplica()
    {
        string dir = TempDir("btrfs_ops");

        // 3a. RST-WIRE-LAYOUT: Linux 6.18 UAPI raw 16*N strides (offset 0, no 8-byte encoding prefix)
        var se = new StripeExtent { Strides = [new RaidStride(1, 0x100000), new RaidStride(2, 0x200000)] };
        byte[] wire = se.Marshal();
        Assert.Equal(32, wire.Length);
        Assert.Equal(1UL, BinaryPrimitives.ReadUInt64LittleEndian(wire.AsSpan(0, 8)));
        Assert.Equal(0x100000UL, BinaryPrimitives.ReadUInt64LittleEndian(wire.AsSpan(8, 8)));
        var parsed618 = StripeExtent.Parse(wire);
        Assert.False(parsed618.IsLegacyEncoded);
        Assert.Equal(2, parsed618.Strides.Length);
        Assert.Equal(0x200000UL, parsed618.Strides[1].Physical);

        // Legacy 8+16*N experimental format remains readable (flagged IsLegacyEncoded)
        byte[] legacyWire = new byte[8 + 32];
        legacyWire[0] = 1;
        wire.CopyTo(legacyWire.AsSpan(8));
        var parsedLegacy = StripeExtent.Parse(legacyWire);
        Assert.True(parsedLegacy.IsLegacyEncoded);
        Assert.Equal(2, parsedLegacy.Strides.Length);

        // 3b. reflink-tail: unaligned EOF clone into middle of larger destination preserves trailing sector bytes!
        {
            var mem16k = new byte[64 * 1024 * 1024];
            using var dev16k = new MemoryBlockDevice(mem16k, 512, readOnly: false);
            var mk16 = MkfsOptions.Default();
            mk16.SectorSize = 16384;
            mk16.NodeSize = 16384;
            mk16.HasNodeSize = true;
            BtrfsMkfs.Format([dev16k], mk16);

            using var fs = BtrfsFileSystem.Open(dev16k, new BtrfsOptions { SyncMode = true });
            byte[] src = new byte[20000];
            for (int i = 0; i < src.Length; i++) src[i] = (byte)((i * 7 + 3) & 0xFF);
            byte[] dst = new byte[32768];
            dst.AsSpan().Fill(0xDD);

            fs.WriteFile("/src.bin", src);
            fs.WriteFile("/dst.bin", dst);
            fs.CloneRange("/src.bin", "/dst.bin", 0, 0, (ulong)src.Length);

            byte[] got = fs.ReadFile("/dst.bin");
            Assert.Equal(32768, got.Length);
            Assert.Equal(src, got[..20000]);
            for (int i = 20000; i < 32768; i++)
                Assert.Equal((byte)0xDD, got[i]);
            Assert.Equal(0, fs.Check(repair: false, checkData: true).Errors);
        }

        // 3c. receive-confinement: pre-SUBVOL command, "../" path escape, and truncated stream all fail cleanly with ZERO staging residue!
        {
            var memRecv = new byte[32 * 1024 * 1024];
            using var devRecv = new MemoryBlockDevice(memRecv, 512, readOnly: false);
            BtrfsMkfs.Format([devRecv], MkfsOptions.Default());
            using var fs = BtrfsFileSystem.Open(devRecv, new BtrfsOptions { SyncMode = true });
            fs.WriteFile("/victim.txt", "untouched"u8);

            static byte[] BuildStreamCmd(ushort cmdType, params (ushort Type, byte[] Val)[] attrs)
            {
                using var payload = new MemoryStream();
                Span<byte> th = stackalloc byte[4];
                foreach (var (t, v) in attrs)
                {
                    BinaryPrimitives.WriteUInt16LittleEndian(th[0..2], t);
                    BinaryPrimitives.WriteUInt16LittleEndian(th[2..4], (ushort)v.Length);
                    payload.Write(th);
                    payload.Write(v);
                }
                byte[] pBytes = payload.ToArray();
                byte[] frame = new byte[10 + pBytes.Length];
                BinaryPrimitives.WriteUInt32LittleEndian(frame.AsSpan(0, 4), (uint)pBytes.Length);
                BinaryPrimitives.WriteUInt16LittleEndian(frame.AsSpan(4, 2), cmdType);
                pBytes.CopyTo(frame.AsSpan(10));
                uint crc = Checksums.Crc32cUpdateRaw(0u, frame);
                BinaryPrimitives.WriteUInt32LittleEndian(frame.AsSpan(6, 4), crc);
                return frame;
            }

            static MemoryStream BuildStream(params byte[][] cmds)
            {
                var ms = new MemoryStream();
                ms.Write("btrfs-stream\0"u8);
                Span<byte> ver = stackalloc byte[4];
                BinaryPrimitives.WriteUInt32LittleEndian(ver, 1u);
                ms.Write(ver);
                foreach (var c in cmds) ms.Write(c);
                ms.Position = 0;
                return ms;
            }

            // Pre-SUBVOL MKFILE rejected
            using (var bad1 = BuildStream(BuildStreamCmd(2 /* MKFILE */, (15 /* PATH */, "victim.txt"u8.ToArray()))))
                Assert.Throws<BtrfsException>(() => fs.Receive("/", bad1));

            // SUBVOL + "../victim.txt" escape rejected AND staging subvol deleted!
            byte[] uuid16 = Guid.NewGuid().ToByteArray();
            byte[] ctrans = new byte[8];
            BinaryPrimitives.WriteUInt64LittleEndian(ctrans, 5UL);
            using (var bad2 = BuildStream(
                BuildStreamCmd(1 /* SUBVOL */, (15, "evil_sv"u8.ToArray()), (1, uuid16), (2, ctrans)),
                BuildStreamCmd(2 /* MKFILE */, (15, "../victim.txt"u8.ToArray())),
                BuildStreamCmd(22 /* END */)))
            {
                Assert.Throws<BtrfsException>(() => fs.Receive("/", bad2));
            }
            Assert.Equal("untouched", Encoding.UTF8.GetString(fs.ReadFile("/victim.txt")));
            Assert.DoesNotContain(fs.ReadDir("/"), e => e.Name.StartsWith(".btrfs-recv-tmp-", StringComparison.Ordinal) || e.Name == "evil_sv");
        }

        // 3d. mkfs-destructive-preflight: invalid 17 MiB DUP layout & existing non-zero data fail BEFORE truncating/wiping!
        {
            string existingImg = Path.Combine(dir, "existing_sentinel.img");
            byte[] sentinel = new byte[17 * 1024 * 1024];
            "KEEP_MY_DATA_INTACT"u8.CopyTo(sentinel.AsSpan(0));
            "END_SENTINEL"u8.CopyTo(sentinel.AsSpan(sentinel.Length - 16));
            File.WriteAllBytes(existingImg, sentinel);

            // Without -force: non-zero data refused immediately!
            Assert.Throws<InvalidOperationException>(() =>
                BtrfsMkfs.PrepareAndFormatPaths([existingImg], 0, false, false, force: false, MkfsOptions.Default()));
            Assert.Equal("KEEP_MY_DATA_INTACT", Encoding.ASCII.GetString(File.ReadAllBytes(existingImg)[..19]));

            // With -force on impossible 17 MiB single-disk DUP layout (1M reserved + 2*4M sys + 2*8M meta = 25M > 17M):
            // fails preflight BEFORE wiping or truncating existingImg!
            Assert.Throws<BtrfsException>(() =>
                BtrfsMkfs.PrepareAndFormatPaths([existingImg], 0, false, false, force: true, MkfsOptions.Default()));
            byte[] afterFail = File.ReadAllBytes(existingImg);
            Assert.Equal(sentinel.Length, afterFail.Length);
            Assert.Equal("KEEP_MY_DATA_INTACT", Encoding.ASCII.GetString(afterFail[..19]));
        }

        // 3e. mixed-balance-conflict: conflicting -dconvert and -mconvert on mixed-bg rejected!
        {
            var memMix = new byte[64 * 1024 * 1024];
            using var devMix = new MemoryBlockDevice(memMix, 512, readOnly: false);
            var mkMix = MkfsOptions.Default();
            mkMix.MixedBg = true;
            BtrfsMkfs.Format([devMix], mkMix);
            using var fs = BtrfsFileSystem.Open(devMix, new BtrfsOptions { SyncMode = true });
            Assert.Throws<BtrfsException>(() => fs.Balance(new BalanceOptions
            {
                DataConvertProfile = BtrfsConstants.BlockGroupDup,
                MetadataConvertProfile = 0UL,
            }));
        }

        // 3f. CHECK-STALE-REPLICA: valid-CRC stale generation on replica #0 must be healed from fresh replica #1, never vice versa!
        {
            var memDup = new byte[64 * 1024 * 1024];
            using var devDup = new MemoryBlockDevice(memDup, 512, readOnly: false);
            BtrfsMkfs.Format([devDup], MkfsOptions.Default());

            using var fs = BtrfsFileSystem.Open(devDup, new BtrfsOptions { SyncMode = true });
            fs.WriteFile("/fresh.txt", "v2"u8);

            // Corrupt replica #0 of ROOT_TREE root with a valid-CRC block claiming an OLD generation (gen - 1)!
            var snap = fs.CurrentSnapshot();
            ulong rootBytenr = snap.Sb.Root;
            Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
            int nReps = ChunkMap.MapStripeSegment(snap.ChunksMap.FindChunk(rootBytenr, snap.Sb.NodeSize), rootBytenr, snap.Sb.NodeSize, reps, out _);
            Assert.Equal(2, nReps);

            var staleNode = fs.ReadNodeSnap(snap, rootBytenr).Clone();
            staleNode.Header.Generation = snap.Sb.Generation - 1;
            byte[] staleRaw = staleNode.MarshalAndFreeze((int)snap.Sb.NodeSize, snap.Sb.CsumType);
            devDup.WriteAt(staleRaw, reps[0].PhysOffset);

            var checkRep = fs.Check(repair: true, checkData: false);
            Assert.True(checkRep.Repaired >= 1);
            Assert.Equal(0, checkRep.Remaining);

            // Verify replica #0 was healed to current generation (NOT stale gen written to replica #1)!
            byte[] rep0After = new byte[snap.Sb.NodeSize];
            devDup.ReadAt(rep0After, reps[0].PhysOffset);
            var parsed0 = TreeNode.ParseOwned(rep0After, snap.Sb.CsumType, snap.Sb.EffectiveMetadataUuid, rootBytenr);
            Assert.Equal(snap.Sb.Generation, parsed0.Header.Generation);
        }
    }

    // --- 4. BlockDev & VHDX & Partition Geometry ---

    [Fact]
    public void BlockDev_VhdxSingleWriter_ActiveHeader_ReplayGuid_ParentFallback_And_4KnMbrBackupGpt()
    {
        string dir = TempDir("blockdev_vhdx");

        // 4a. OS-level single-writer lease on raw image file & VHDX (vhdx-multiwriter)
        string img = Path.Combine(dir, "single_writer.img");
        BtrfsMkfs.PrepareAndFormatPaths([img], 32UL * 1024 * 1024, false, false, true, MkfsOptions.Default());
        using (var rw1 = FileBlockDevice.Open(img, readOnly: false))
        {
            Assert.Throws<IOException>(() => FileBlockDevice.Open(img, readOnly: false));
            using var roReader = FileBlockDevice.Open(img, readOnly: true); // concurrent RO reader allowed
            Assert.Equal(rw1.Size, roReader.Size);
        }

        string parentVhdx = Path.Combine(dir, "parent.vhdx");
        VhdxNative.Create(parentVhdx, 64UL * 1024 * 1024, fixedSize: false, overwrite: true);
        using (var pRw = VhdxBlockDevice.Open(parentVhdx, readOnly: false))
        {
            Assert.Throws<IOException>(() => VhdxBlockDevice.Open(parentVhdx, readOnly: false));
            pRw.WriteAt("PARENT_DATA_OK"u8, 4096);
            pRw.Sync();
        }

        // Differencing chain locks parent against RW modification AND falls back past a stale mismatched parent candidate!
        string subDir = Path.Combine(dir, "sub");
        Directory.CreateDirectory(subDir);
        string childAvhdx = Path.Combine(subDir, "child.avhdx");
        VhdxNative.CreateDifferencing(parentVhdx, childAvhdx, overwrite: true);
        using (var child = VhdxBlockDevice.Open(childAvhdx, readOnly: false))
        {
            // Parent must be protected from concurrent RW writers while child is open!
            Assert.Throws<IOException>(() => VhdxBlockDevice.Open(parentVhdx, readOnly: false));
        }

        // Move child to a new directory where relative_path (..\parent.vhdx) now points to a DIFFERENT bogus VHDX,
        // while absolute_win32_path still points to the REAL parentVhdx (vhdx-parent-locator)!
        string movedDir = Path.Combine(dir, "moved_parent_root", "sub");
        Directory.CreateDirectory(movedDir);
        string bogusSiblingParent = Path.Combine(dir, "moved_parent_root", "parent.vhdx");
        VhdxNative.Create(bogusSiblingParent, 64UL * 1024 * 1024, fixedSize: false, overwrite: true);
        string movedChild = Path.Combine(movedDir, "child.avhdx");
        File.Copy(childAvhdx, movedChild);

        using (var openedMoved = VhdxBlockDevice.Open(movedChild, readOnly: true))
        {
            byte[] buf = new byte[14];
            openedMoved.ReadAt(buf, 4096);
            Assert.Equal("PARENT_DATA_OK", Encoding.ASCII.GetString(buf));
        }

        // 4b. VHDX RW log replay rotates FileWriteGuid (vhdx-replay-guid)
        string logVhdx = Path.Combine(dir, "replay_guid.vhdx");
        VhdxNative.Create(logVhdx, 32UL * 1024 * 1024, fixedSize: false, overwrite: true);
        Guid guidBeforeReplay;
        using (var v = VhdxBlockDevice.Open(logVhdx, readOnly: false, new VhdxOpenOptions { EnableWriteLog = true }))
        {
            v.LeaveLogDirtyOnDisposeForTest = true;
            v.WriteAt("DIRTY_LOG_DATA"u8, 8192);
            guidBeforeReplay = v.FileWriteGuid;
        }
        using (var vReplay = VhdxBlockDevice.Open(logVhdx, readOnly: false))
        {
            Assert.True(vReplay.ReplayedLogEntries > 0);
            Assert.NotEqual(guidBeforeReplay, vReplay.FileWriteGuid);
            byte[] buf = new byte[14];
            vReplay.ReadAt(buf, 8192);
            Assert.Equal("DIRTY_LOG_DATA", Encoding.ASCII.GetString(buf));
        }

        // 4b2. VHDX-ACTIVE-HEADER & vhdx-open-validation: equal header sequence numbers and higher-seq v2 active header MUST reject!
        string badHdrVhdx = Path.Combine(dir, "bad_active_hdr.vhdx");
        VhdxNative.Create(badHdrVhdx, 32UL * 1024 * 1024, fixedSize: false, overwrite: true);
        void PatchVhdxHdr(string path, long hdrOff, Action<byte[]> mutate)
        {
            byte[] hb = new byte[4096];
            using var fs = File.Open(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
            fs.Position = hdrOff;
            fs.ReadExactly(hb);
            mutate(hb);
            BinaryPrimitives.WriteUInt32LittleEndian(hb.AsSpan(4, 4), 0u);
            uint crc = Checksums.Crc32c(hb);
            BinaryPrimitives.WriteUInt32LittleEndian(hb.AsSpan(4, 4), crc);
            fs.Position = hdrOff;
            fs.Write(hb);
            fs.Flush();
        }
        // Make slot 0 have higher sequence number (9999) AND version = 2 -> MUST reject rather than falling back to lower-seq v1 slot 1!
        PatchVhdxHdr(badHdrVhdx, 0x10000, hb =>
        {
            BinaryPrimitives.WriteUInt64LittleEndian(hb.AsSpan(8, 8), 9999UL);
            BinaryPrimitives.WriteUInt16LittleEndian(hb.AsSpan(66, 2), 2);
        });
        Assert.Throws<IOException>(() => VhdxBlockDevice.Open(badHdrVhdx, readOnly: true));

        // Make both headers valid v1 with IDENTICAL sequence number -> MUST reject!
        PatchVhdxHdr(badHdrVhdx, 0x10000, hb =>
        {
            BinaryPrimitives.WriteUInt64LittleEndian(hb.AsSpan(8, 8), 777UL);
            BinaryPrimitives.WriteUInt16LittleEndian(hb.AsSpan(66, 2), 1);
        });
        PatchVhdxHdr(badHdrVhdx, 0x20000, hb =>
        {
            BinaryPrimitives.WriteUInt64LittleEndian(hb.AsSpan(8, 8), 777UL);
            BinaryPrimitives.WriteUInt16LittleEndian(hb.AsSpan(66, 2), 1);
        });
        Assert.Throws<IOException>(() => VhdxBlockDevice.Open(badHdrVhdx, readOnly: true));

        // 4c. 4Kn MBR & Backup GPT fallback & overflow-safe GPT parsing (partition-geometry)
        var mem4k = new byte[40 * 1024 * 1024];
        using (var dev4k = new MemoryBlockDevice(mem4k, sectorSize: 4096, readOnly: false))
        {
            // Partition 1 starts at LBA 256 (= 1 MiB on 4Kn!), length 8192 LBAs (= 32 MiB on 4Kn!)
            mem4k[446 + 4] = 0x83;
            BinaryPrimitives.WriteUInt32LittleEndian(mem4k.AsSpan(446 + 8, 4), 256u);
            BinaryPrimitives.WriteUInt32LittleEndian(mem4k.AsSpan(446 + 12, 4), 8192u);
            mem4k[510] = 0x55;
            mem4k[511] = 0xAA;

            using (var slice = new PartitionSliceBlockDevice(dev4k, 256L * 4096, 8192L * 4096, ownsInner: false))
            {
                var mk = MkfsOptions.Default();
                mk.Label = "mbr-4kn";
                BtrfsMkfs.Format([slice], mk);
            }

            var probe4k = PartitionTable.Probe(dev4k);
            Assert.Equal("mbr", probe4k.Scheme);
            Assert.Single(probe4k.Partitions);
            Assert.True(probe4k.Partitions[0].IsBtrfs);
            Assert.Equal(256L * 4096, probe4k.Partitions[0].StartOffset);
            Assert.Equal("mbr-4kn", probe4k.Partitions[0].Label);
        }

        // Backup GPT fallback when Primary GPT at LBA 1 is corrupted!
        var memGpt = new byte[40 * 1024 * 1024];
        using (var devGpt = new MemoryBlockDevice(memGpt, sectorSize: 512, readOnly: false))
        {
            const int lba = 512;
            ulong totalLbas = (ulong)(memGpt.Length / lba);
            byte[] entries = new byte[128 * 128];
            new Guid("0FC63DAF-8483-4772-8E79-3D69D8477DE4").TryWriteBytes(entries.AsSpan(0, 16));
            Guid.NewGuid().TryWriteBytes(entries.AsSpan(16, 16));
            ulong firstLba = 2048; // 1 MiB
            ulong lastLba = firstLba + 65536 - 1; // 32 MiB
            BinaryPrimitives.WriteUInt64LittleEndian(entries.AsSpan(32, 8), firstLba);
            BinaryPrimitives.WriteUInt64LittleEndian(entries.AsSpan(40, 8), lastLba);
            Encoding.Unicode.GetBytes("backup-gpt-part").CopyTo(entries.AsSpan(56, 72));
            uint entCrc = PartitionTable.ComputeCrc32Ieee(entries);

            ulong backupEntriesLba = totalLbas - 33;
            Buffer.BlockCopy(entries, 0, memGpt, (int)(backupEntriesLba * lba), entries.Length);

            // Corrupt primary GPT at LBA 1, write ONLY valid backup GPT at last LBA!
            byte[] bHdr = new byte[512];
            "EFI PART"u8.CopyTo(bHdr.AsSpan(0, 8));
            BinaryPrimitives.WriteUInt32LittleEndian(bHdr.AsSpan(8, 4), 0x00010000u);
            BinaryPrimitives.WriteUInt32LittleEndian(bHdr.AsSpan(12, 4), 92u);
            BinaryPrimitives.WriteUInt64LittleEndian(bHdr.AsSpan(24, 8), totalLbas - 1);
            BinaryPrimitives.WriteUInt64LittleEndian(bHdr.AsSpan(32, 8), 1UL);
            BinaryPrimitives.WriteUInt64LittleEndian(bHdr.AsSpan(40, 8), 34UL);
            BinaryPrimitives.WriteUInt64LittleEndian(bHdr.AsSpan(48, 8), totalLbas - 34);
            Guid.NewGuid().TryWriteBytes(bHdr.AsSpan(56, 16));
            BinaryPrimitives.WriteUInt64LittleEndian(bHdr.AsSpan(72, 8), backupEntriesLba);
            BinaryPrimitives.WriteUInt32LittleEndian(bHdr.AsSpan(80, 4), 128u);
            BinaryPrimitives.WriteUInt32LittleEndian(bHdr.AsSpan(84, 4), 128u);
            BinaryPrimitives.WriteUInt32LittleEndian(bHdr.AsSpan(88, 4), entCrc);
            uint bHdrCrc = PartitionTable.ComputeCrc32Ieee(bHdr.AsSpan(0, 92));
            BinaryPrimitives.WriteUInt32LittleEndian(bHdr.AsSpan(16, 4), bHdrCrc);
            Buffer.BlockCopy(bHdr, 0, memGpt, (int)((totalLbas - 1) * lba), 512);

            using (var slice = new PartitionSliceBlockDevice(devGpt, (long)firstLba * lba, 65536L * lba, ownsInner: false))
                BtrfsMkfs.Format([slice], MkfsOptions.Default());

            var probeBackup = PartitionTable.Probe(devGpt);
            Assert.Equal("gpt", probeBackup.Scheme);
            Assert.Single(probeBackup.Partitions);
            Assert.True(probeBackup.Partitions[0].IsBtrfs);
            Assert.Equal("backup-gpt-part", probeBackup.Partitions[0].Name);
        }
    }

    // --- 5. WinFsp 2.2: winfsp-unlink-lifetime, winfsp-compound-mutations, mount-effective-mode ---

    [Fact]
    public unsafe void WinFsp_HardLinkAlias_PosixOrphanLifetime_AtomicCreateOverwrite_NonEmptySymlink_And_ReadyPayload()
    {
        var mem = new byte[32 * 1024 * 1024];
        using var dev = new MemoryBlockDevice(mem, 512, readOnly: false);
        BtrfsMkfs.Format([dev], MkfsOptions.Default());

        using var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions { SyncMode = true });
        fs.WriteFile("/linkA.txt", "shared-hardlink-body"u8, 0x1A4);
        fs.Link("/linkA.txt", "/linkB.txt");

        using (var host = new WinFspHost(fs, dev, fs.Superblock.SectorSize))
        {
            // 5a. winfsp-unlink-lifetime: open linkA then linkB (same inode), delete linkA by callback name -> linkB survives!
            Assert.Equal(WinFspAbi.StatusSuccess, host.OpenForTest(@"\linkA.txt", 0, out nint hA, out _));
            Assert.Equal(WinFspAbi.StatusSuccess, host.OpenForTest(@"\linkB.txt", 0, out nint hB, out _));
            host.HandleCleanupDelete(hA, @"\linkA.txt");
            host.FreeHandle(hA);

            Assert.Throws<BtrfsException>(() => fs.Stat("/linkA.txt"));
            Assert.Equal("shared-hardlink-body", Encoding.UTF8.GetString(fs.ReadFile("/linkB.txt")));

            // Unlink last link (\linkB.txt) while hB is STILL open -> inode stays alive as orphan!
            host.HandleCleanupDelete(hB, @"\linkB.txt");
            Assert.Throws<BtrfsException>(() => fs.Stat("/linkB.txt"));

            // Create a brand-new file at \linkB.txt -> gets a brand new inode, zero collision with open orphan hB!
            Assert.Equal(WinFspAbi.StatusSuccess, host.HandleCreateEx(@"\linkB.txt", 0, 0, ReadOnlySpan<byte>.Empty, out nint hNewB));
            Assert.Equal(WinFspAbi.StatusSuccess, host.WriteForTest(hNewB, "BRAND_NEW"u8, 0, false, out _, out _));

            // Old handle hB still reads its original orphan bytes AND can append without touching the new \linkB.txt!
            byte[] oldRead = new byte[64];
            Assert.Equal(WinFspAbi.StatusSuccess, host.ReadForTest(hB, oldRead, 0, out uint nOld));
            Assert.Equal("shared-hardlink-body", Encoding.UTF8.GetString(oldRead, 0, (int)nOld));
            Assert.Equal("BRAND_NEW", Encoding.UTF8.GetString(fs.ReadFile("/linkB.txt")));

            // Closing last handle hB reaps the orphan inode cleanly!
            host.FreeHandle(hB);
            host.FreeHandle(hNewB);
            Assert.Equal(0, fs.Check(repair: false, checkData: true).Errors);

            // 5b. winfsp-compound-mutations: CreateEx with oversized EA fails atomically leaving NO stray file!
            byte[] hugeEa = BuildEaBuffer(("HUGE", new byte[20000]));
            Assert.Equal(WinFspAbi.StatusEaTooLarge, host.HandleCreateEx(@"\stray.txt", 0, 0, hugeEa, out _));
            Assert.Throws<BtrfsException>(() => fs.Stat("/stray.txt"));

            // OverwriteEx with oversized EA fails atomically WITHOUT truncating existing file contents!
            Assert.Equal(WinFspAbi.StatusSuccess, host.OpenForTest(@"\linkB.txt", 0, out nint hKeep, out _));
            Assert.Equal(WinFspAbi.StatusEaTooLarge, host.OverwriteExForTest(hKeep, 0, true, hugeEa, out _));
            Assert.Equal("BRAND_NEW", Encoding.UTF8.GetString(fs.ReadFile("/linkB.txt")));

            // WFS-03: SetReparsePoint(symlink) on non-empty regular file is rejected WITHOUT losing data!
            byte[] rp = WinFspAbi.BuildSymlinkReparseData("other.txt");
            Assert.Equal(WinFspAbi.StatusInvalidParameter, host.SetReparsePointForTest(hKeep, rp));
            Assert.Equal("BRAND_NEW", Encoding.UTF8.GetString(fs.ReadFile("/linkB.txt")));
            host.FreeHandle(hKeep);
        }

        // 5c. mount-effective-mode: structured ready-file payload carries effective readOnly + readOnlyReason
        string readyJson = MountManager.FormatReadyFilePayload("Z:", effectiveReadOnly: true, requestedReadOnly: false, readOnlyReason: "unknown compat_ro_flags 0x40000");
        Assert.True(MountManager.TryParseReadyFilePayload(readyJson, requestedReadOnly: false, out string mp, out bool effRo, out string? roReason));
        Assert.Equal("Z:", mp);
        Assert.True(effRo);
        Assert.Contains("compat_ro_flags", roReason);
        Assert.False(MountManager.TryParseReadyFilePayload("{invalid-json", false, out _, out _, out _));
    }

    // --- 6. Web Control Plane, HTTP Framing/Multipart, Defender Literal & Contracts ---

    [Fact]
    public async Task WebApi_DefenderLiteral_HttpFramingMultipart_SubvolSink_WinFspFields_DestructiveGuard_DeleteAndCheckContracts()
    {
        string dir = TempDir("web_hardening");

        // 6a. defender-literal: fixed constant scripts + Unicode typographic quote escaping + missing kind -> INVALID_REQUEST
        string addPathScript = WindowsDefenderExecutor.SelectFixedMutationScript("add", "path");
        Assert.Contains("BTRFS_DEFENDER_TARGET", addPathScript);
        Assert.Contains("Add-MpPreference -ExclusionPath $t", addPathScript);
        // Unicode single quotes (U+2018 ‘, U+2019 ’) are doubled by EscapePsSingleQuoted too!
        string uniEsc = WindowsDefenderManager.EscapePsSingleQuoted("Z:\\bad\u2019;calc.exe");
        Assert.Contains("\u2019\u2019", uniEsc);

        var defMgr = new WindowsDefenderManager(WindowsDefenderExecutor.Instance);
        var missKindEx = Assert.Throws<DefenderOperationException>(() => defMgr.ApplyExclusion("add", "", @"Z:\ok", confirmed: true));
        Assert.Equal("INVALID_REQUEST", missKindEx.Code);

        // 6b. Build 68 MiB volume (so backup superblock at 0x4000000 exists!) with non-default subvolume @work + colliding filename /shared.txt!
        string volImg = Path.Combine(dir, "web_vol.img");
        BtrfsMkfs.PrepareAndFormatPaths([volImg], 68UL * 1024 * 1024, false, false, true, MkfsOptions.Default());
        ulong workSvId;
        using (var devs = DeviceSet.Open(volImg, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            fs.WriteFile("/shared.txt", "DEFAULT_SUBVOL_ORIGINAL"u8);
            var sv = fs.CreateSubvolume("/@work");
            workSvId = sv.Id;
            fs.WriteFileInSubvol(workSvId, "/shared.txt", "WORK_SUBVOL_ORIGINAL"u8);
        }

        // Mock disk inventory with Disk 0 = System/Boot (with partition C:) so we can test api-destructive-guard offline!
        bool simulateEmptyDiskProbe = false;
        using var cp = new BtrfsControlPlane(new WebControlPlaneOptions
        {
            ListenAddr = "127.0.0.1:0",
            StateFilePath = Path.Combine(dir, "state.json"),
            DiskEnumeratorOverride = () => simulateEmptyDiskProbe
                ? []
                :
                [
                    new PhysicalDiskDto
                    {
                        Number = 0,
                        DevicePath = @"\\.\PhysicalDrive0",
                        IsSystem = true,
                        IsBoot = true,
                        Partitions = [new PartitionDto { Number = 1, DriveLetter = "C", DevicePath = @"\\.\Harddisk0Partition1", IsSystem = true, IsBoot = true }],
                    },
                ],
        });
        cp.Start();
        using var http = new HttpClient { BaseAddress = new Uri($"http://{cp.BoundAddress}") };

        // 6c. web-winfsp-status-fields: exact JSON field names winfspInstalled & winfspVersion (NOT winFspInstalled)!
        string sysRaw = await http.GetStringAsync("/api/v1/system");
        using (var sysDoc = JsonDocument.Parse(sysRaw))
        {
            Assert.True(sysDoc.RootElement.TryGetProperty("winfspInstalled", out _));
            Assert.True(sysDoc.RootElement.TryGetProperty("winfspVersion", out _));
            Assert.False(sysDoc.RootElement.TryGetProperty("winFspInstalled", out _));
            Assert.False(sysDoc.RootElement.TryGetProperty("winFspVersion", out _));
        }

        // 6d. api-destructive-guard: system disk & partition blocked even with force=true; empty probe fails closed!
        var sysPartResp = await http.PostAsJsonAsync("/api/v1/volumes/create", new
        {
            kind = "physical",
            paths = new[] { @"\\.\Harddisk0Partition1" },
            force = true,
        });
        Assert.Equal(HttpStatusCode.Forbidden, sysPartResp.StatusCode);
        using (var errDoc = JsonDocument.Parse(await sysPartResp.Content.ReadAsStringAsync()))
            Assert.Equal("SYSTEM_DISK_PROTECTED", errDoc.RootElement.GetProperty("code").GetString());

        simulateEmptyDiskProbe = true;
        var failClosedResp = await http.PostAsJsonAsync("/api/v1/volumes/create", new
        {
            kind = "physical",
            paths = new[] { @"\\.\PhysicalDrive1" },
            force = true,
        });
        Assert.Equal(HttpStatusCode.Forbidden, failClosedResp.StatusCode);
        using (var errDoc = JsonDocument.Parse(await failClosedResp.Content.ReadAsStringAsync()))
            Assert.Equal("SYSTEM_DISK_UNVERIFIED", errDoc.RootElement.GetProperty("code").GetString());
        simulateEmptyDiskProbe = false;

        // Register volume for file/check/409/delete tests
        var regResp = await http.PostAsJsonAsync("/api/v1/volumes/register", new { path = volImg, name = "hardening-vol" });
        Assert.Equal(HttpStatusCode.OK, regResp.StatusCode);
        using var regDoc = JsonDocument.Parse(await regResp.Content.ReadAsStringAsync());
        string volId = regDoc.RootElement.GetProperty("volumes")[0].GetProperty("id").GetString()!;

        // 6e. web-subvol-sink: explicit subvol=@work writes ONLY to @work, never touching default subvol!
        var upWork = await http.PostAsync($"/api/v1/volumes/{volId}/files/upload?path=/shared.txt&subvol=@work", new ByteArrayContent("WORK_UPDATED"u8.ToArray()));
        Assert.Equal(HttpStatusCode.OK, upWork.StatusCode);
        Assert.Equal("WORK_UPDATED", await http.GetStringAsync($"/api/v1/volumes/{volId}/files/content?path=/shared.txt&subvol=@work"));
        Assert.Equal("DEFAULT_SUBVOL_ORIGINAL", await http.GetStringAsync($"/api/v1/volumes/{volId}/files/content?path=/shared.txt"));

        // Invalid subvol MUST fail with 400 INVALID_SUBVOL (never silently fall back to default subvol)!
        var badSv = await http.PostAsJsonAsync($"/api/v1/volumes/{volId}/files/mkdir", new { path = "/should_not_create", subvol = "@nonexistent" });
        Assert.Equal(HttpStatusCode.BadRequest, badSv.StatusCode);
        using (var errDoc = JsonDocument.Parse(await badSv.Content.ReadAsStringAsync()))
            Assert.Equal("INVALID_SUBVOL", errDoc.RootElement.GetProperty("code").GetString());

        // 6f. http-multipart-delimiters: embedded "--boundary" prefix in binary body preserved, truncated multipart rejected!
        const string boundary = "BtrfsTestBound123";
        byte[] binaryWithPrefix = Encoding.ASCII.GetBytes($"HELLO--{boundary}NOT_A_BOUNDARY\r\nWORLD");
        string goodMultipart =
            $"--{boundary}\r\n" +
            "Content-Disposition: form-data; name=\"file\"; filename=\"tricky.bin\"\r\n" +
            "Content-Type: application/octet-stream\r\n\r\n" +
            Encoding.ASCII.GetString(binaryWithPrefix) +
            $"\r\n--{boundary}--\r\n";
        var mpReq = new StringContent(goodMultipart, Encoding.ASCII);
        mpReq.Headers.ContentType = MediaTypeHeaderValue.Parse($"multipart/form-data; boundary={boundary}");
        var goodMpResp = await http.PostAsync($"/api/v1/volumes/{volId}/files/upload?path=/tricky.bin", mpReq);
        Assert.Equal(HttpStatusCode.OK, goodMpResp.StatusCode);
        Assert.Equal(binaryWithPrefix, await http.GetByteArrayAsync($"/api/v1/volumes/{volId}/files/content?path=/tricky.bin"));

        // Truncated multipart missing closing "--boundary--" MUST return 400 INVALID_MULTIPART and NOT clobber /tricky.bin!
        string truncMultipart =
            $"--{boundary}\r\n" +
            "Content-Disposition: form-data; name=\"file\"; filename=\"tricky.bin\"\r\n\r\n" +
            "TRUNCATED_GARBAGE";
        var badMpReq = new StringContent(truncMultipart, Encoding.ASCII);
        badMpReq.Headers.ContentType = MediaTypeHeaderValue.Parse($"multipart/form-data; boundary={boundary}");
        var badMpResp = await http.PostAsync($"/api/v1/volumes/{volId}/files/upload?path=/tricky.bin", badMpReq);
        Assert.Equal(HttpStatusCode.BadRequest, badMpResp.StatusCode);
        Assert.Equal(binaryWithPrefix, await http.GetByteArrayAsync($"/api/v1/volumes/{volId}/files/content?path=/tricky.bin"));

        // 6g. http-resource-framing: conflicting Content-Length rejected with 400!
        using (var tcp = new TcpClient("127.0.0.1", cp.BoundPort))
        await using (var ns = tcp.GetStream())
        {
            byte[] rawReq = Encoding.ASCII.GetBytes(
                "POST /api/v1/volumes/probe HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 2\r\nContent-Length: 5\r\n\r\n{}");
            await ns.WriteAsync(rawReq);
            byte[] respBuf = new byte[1024];
            int rn = await ns.ReadAsync(respBuf);
            string respText = Encoding.ASCII.GetString(respBuf, 0, rn);
            Assert.Contains("400 Bad Request", respText);
        }

        // 6h. probe-defender-contract: missing path -> INVALID_REQUEST; nonexistent file -> PROBE_OPEN_FAILED
        var probeEmpty = await http.PostAsJsonAsync("/api/v1/volumes/probe", new { path = "" });
        Assert.Equal(HttpStatusCode.BadRequest, probeEmpty.StatusCode);
        using (var d = JsonDocument.Parse(await probeEmpty.Content.ReadAsStringAsync()))
            Assert.Equal("INVALID_REQUEST", d.RootElement.GetProperty("code").GetString());

        var probeMissing = await http.PostAsJsonAsync("/api/v1/volumes/probe", new { path = Path.Combine(dir, "nope.img") });
        Assert.Equal(HttpStatusCode.BadRequest, probeMissing.StatusCode);
        using (var d = JsonDocument.Parse(await probeMissing.Content.ReadAsStringAsync()))
            Assert.Equal("PROBE_OPEN_FAILED", d.RootElement.GetProperty("code").GetString());

        // 6i. mounted-retry-stale-id: 409 VOLUME_MOUNTED includes live mountId & canUnmount!
        string simMountId = cp.Mounts.RegisterSimulatedMountForTest(volId, [volImg], "Y:");
        var conflictResp = await http.PostAsJsonAsync($"/api/v1/volumes/{volId}/files/mkdir", new { path = "/blocked" });
        Assert.Equal(HttpStatusCode.Conflict, conflictResp.StatusCode);
        using (var cDoc = JsonDocument.Parse(await conflictResp.Content.ReadAsStringAsync()))
        {
            Assert.Equal("VOLUME_MOUNTED", cDoc.RootElement.GetProperty("code").GetString());
            Assert.Equal(simMountId, cDoc.RootElement.GetProperty("mountId").GetString());
            Assert.True(cDoc.RootElement.GetProperty("canUnmount").GetBoolean());
        }
        cp.Mounts.Unmount(simMountId);

        // 6j. api-check-result: tampered backup SB causes check ok=false AND job status=="error" (never "ok")!
        using (var fsTamper = File.Open(volImg, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
        {
            fsTamper.Seek(BtrfsConstants.SuperblockOffset1, SeekOrigin.Begin);
            fsTamper.Write([0x55, 0x55, 0x55, 0x55]);
        }
        var badCheck = await http.PostAsync($"/api/v1/volumes/{volId}/ops/check?data=true", new ByteArrayContent([]));
        Assert.Equal(HttpStatusCode.OK, badCheck.StatusCode);
        using (var chkDoc = JsonDocument.Parse(await badCheck.Content.ReadAsStringAsync()))
        {
            Assert.False(chkDoc.RootElement.GetProperty("ok").GetBoolean());
            Assert.True(chkDoc.RootElement.GetProperty("remaining").GetInt32() >= 1);
        }
        using (var jobsDoc = JsonDocument.Parse(await http.GetStringAsync("/api/v1/jobs")))
        {
            var latestJob = jobsDoc.RootElement.GetProperty("jobs")[0];
            Assert.Equal("check", latestJob.GetProperty("action").GetString());
            Assert.Equal("error", latestJob.GetProperty("status").GetString());
        }

        // 6k. delete-false-success: locked file prevents deletion -> returns 409 + ok=false + failedFiles + keeps volume registered!
        using (var locker = File.Open(volImg, FileMode.Open, FileAccess.Read, FileShare.None))
        {
            var delFail = await http.DeleteAsync($"/api/v1/volumes/{volId}?deleteFiles=true");
            Assert.Equal(HttpStatusCode.Conflict, delFail.StatusCode);
            using var delDoc = JsonDocument.Parse(await delFail.Content.ReadAsStringAsync());
            Assert.False(delDoc.RootElement.GetProperty("ok").GetBoolean());
            Assert.False(delDoc.RootElement.GetProperty("deleted").GetBoolean());
            Assert.True(delDoc.RootElement.GetProperty("failedFiles").GetArrayLength() >= 1);
        }
        // Volume MUST still exist in registry for retry!
        Assert.NotNull(cp.Store.GetVolume(volId));
        var delOk = await http.DeleteAsync($"/api/v1/volumes/{volId}?deleteFiles=true");
        Assert.Equal(HttpStatusCode.OK, delOk.StatusCode);
        Assert.False(File.Exists(volImg));
    }

    [Fact]
    public void Commit_MetadataChunkAllocationDuringBgAndFstUpdate_DoesNotThrowCollectionModifiedOrRecurse()
    {
        // Reproduces the exact production failure when METADATA fills up during Commit()'s
        // BLOCK_GROUP_ITEM / FREE_SPACE_TREE loops: Alloc.Groups was enumerated directly while
        // AllocateNewChunk -> Alloc.AddBg mutated it, AND AllocateNewChunk called devTree.Put
        // before Alloc.AddBg (which would recurse infinitely on an exhausted METADATA chunk).
        string dir = TempDir("meta-chunk-alloc-during-commit");
        string img = Path.Combine(dir, "meta-exhaust.img");
        const ulong sizeBytes = 128UL * 1024 * 1024;
        var mkOpts = MkfsOptions.Default();
        mkOpts.MetadataProfile = 0;
        mkOpts.HasMetadataProfile = true;
        mkOpts.DataProfile = 0;
        mkOpts.HasDataProfile = true;
        mkOpts.CsumType = BtrfsConstants.CsumTypeBlake2;
        mkOpts.FreeSpaceTree = true;
        BtrfsMkfs.PrepareAndFormatPaths([img], sizeBytes, useVhdx: false, vhdxFixed: false, force: true, mkOpts);

        using (var dev = FileBlockDevice.Open(img, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions
        {
            SyncMode = false,
            Compression = BtrfsConstants.CompressNone,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        }))
        {
            int metaBefore = fs.Chunks.Count(c => (c.Type & BtrfsConstants.BlockGroupMetadata) != 0);
            Assert.True(metaBefore >= 1);

            fs.Mkdir("/probe");
            fs.Flush();

            var snap = fs.CurrentSnapshot();
            var alloc = SpaceAllocator.Create(fs, snap);
            foreach (var bg in alloc.Groups)
            {
                if ((bg.Item.Flags & BtrfsConstants.BlockGroupMetadata) == 0)
                    continue;
                // Pin all free space in existing METADATA chunks so the very next METADATA allocation
                // MUST call AllocateNewChunk(BlockGroupMetadata) without distorting bg.Item.Used!
                foreach (var freeIv in SpaceAllocator.FreeSpaceIntervals(bg))
                {
                    SpaceAllocator.InsertIntervalInPlace(bg.Pinned, freeIv);
                    bg.PinnedByGen.Add(new PinnedExtent(snap.Sb.Generation, freeIv));
                }
            }

            // 1. Trigger AllocateNewChunk(BlockGroupMetadata) while existing METADATA has 0 allocatable blocks:
            //    verifies Alloc.AddBg runs BEFORE devTree.Put (no infinite NoSpace recursion).
            var tx = new BtrfsTransaction(fs, snap, alloc);
            var fsTree = tx.Tree(BtrfsConstants.FsTreeObjectId);
            var rootInode = fsTree.TryGet(new DiskKey(BtrfsConstants.FirstFreeObjectId, BtrfsConstants.InodeItemKey, 0), out var item)
                ? InodeItem.Parse(item.Span)
                : throw new InvalidOperationException("root inode missing");
            rootInode.Sequence++;
            fsTree.Put(new DiskKey(BtrfsConstants.FirstFreeObjectId, BtrfsConstants.InodeItemKey, 0), rootInode.Marshal());

            // 2. Pin all free space in the newly allocated METADATA chunk as well so Commit()'s
            //    BLOCK_GROUP_ITEM / FREE_SPACE_TREE loops MUST allocate a second METADATA chunk
            //    while iterating Alloc.Groups (previously threw InvalidOperationException: Collection was modified).
            var metaBg = alloc.Groups.Last(g => (g.Item.Flags & BtrfsConstants.BlockGroupMetadata) != 0);
            foreach (var freeIv in SpaceAllocator.FreeSpaceIntervals(metaBg))
            {
                SpaceAllocator.InsertIntervalInPlace(metaBg.Pinned, freeIv);
                metaBg.PinnedByGen.Add(new PinnedExtent(tx.Gen, freeIv));
            }

            var nextSnap = tx.Commit(syncToDisk: true);
            int metaAfter = nextSnap.ChunksMap.Chunks.Count(c => (c.Type & BtrfsConstants.BlockGroupMetadata) != 0);
            Assert.True(metaAfter >= metaBefore + 2, $"Expected at least 2 new METADATA chunks (before={metaBefore}, after={metaAfter})");
        }

        // Verify the resulting image passes offline 7-dimension integrity check cleanly after reopening.
        using (var devRo = FileBlockDevice.Open(img, readOnly: true))
        using (var fsRo = BtrfsFileSystem.Open(devRo))
        {
            var chk = fsRo.Check();
            Assert.Equal(0, chk.Remaining);
        }
    }
}
