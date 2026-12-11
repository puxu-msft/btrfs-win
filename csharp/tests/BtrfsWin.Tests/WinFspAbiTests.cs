using System.Runtime.InteropServices;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.WinFsp;
using Xunit;

namespace BtrfsWin.Tests;

public sealed unsafe class WinFspAbiTests
{
    [Fact]
    public void WinFsp22_X64StructSizesAndOffsets_MatchHeaders()
    {
        Assert.Equal(8, IntPtr.Size);

        // FSP_FSCTL_VOLUME_PARAMS = 504 bytes
        Assert.Equal(504, sizeof(FspVolumeParams));
        Assert.Equal(504, Marshal.SizeOf<FspVolumeParams>());
        Assert.Equal((nint)0x24, Marshal.OffsetOf<FspVolumeParams>(nameof(FspVolumeParams.Flags)));
        Assert.Equal((nint)0x28, Marshal.OffsetOf<FspVolumeParams>(nameof(FspVolumeParams.Prefix)));
        Assert.Equal((nint)0x1A8, Marshal.OffsetOf<FspVolumeParams>(nameof(FspVolumeParams.FileSystemName)));
        Assert.Equal((nint)456, Marshal.OffsetOf<FspVolumeParams>(nameof(FspVolumeParams.FlagsV1)));

        // FSP_FSCTL_VOLUME_INFO = 88 bytes
        Assert.Equal(88, sizeof(FspVolumeInfo));
        Assert.Equal(88, Marshal.SizeOf<FspVolumeInfo>());
        Assert.Equal((nint)16, Marshal.OffsetOf<FspVolumeInfo>(nameof(FspVolumeInfo.VolumeLabelLength)));
        Assert.Equal((nint)18, Marshal.OffsetOf<FspVolumeInfo>(nameof(FspVolumeInfo.VolumeLabel)));

        // FSP_FSCTL_FILE_INFO = 72 bytes
        Assert.Equal(72, sizeof(FspFileInfo));
        Assert.Equal(72, Marshal.SizeOf<FspFileInfo>());
        Assert.Equal((nint)8, Marshal.OffsetOf<FspFileInfo>(nameof(FspFileInfo.AllocationSize)));
        Assert.Equal((nint)56, Marshal.OffsetOf<FspFileInfo>(nameof(FspFileInfo.IndexNumber)));

        // FSP_FSCTL_OPEN_FILE_INFO = 88 bytes
        Assert.Equal(88, sizeof(FspOpenFileInfo));
        Assert.Equal(88, Marshal.SizeOf<FspOpenFileInfo>());
        Assert.Equal((nint)72, Marshal.OffsetOf<FspOpenFileInfo>(nameof(FspOpenFileInfo.NormalizedName)));
        Assert.Equal((nint)80, Marshal.OffsetOf<FspOpenFileInfo>(nameof(FspOpenFileInfo.NormalizedNameSize)));

        // FSP_FSCTL_DIR_INFO = 104 bytes (with 6B padding after Size before FileInfo)
        Assert.Equal(104, sizeof(FspDirInfoHeader));
        Assert.Equal(104, Marshal.SizeOf<FspDirInfoHeader>());
        Assert.Equal((nint)0, Marshal.OffsetOf<FspDirInfoHeader>(nameof(FspDirInfoHeader.Size)));
        Assert.Equal((nint)8, Marshal.OffsetOf<FspDirInfoHeader>(nameof(FspDirInfoHeader.FileInfo)));
        Assert.Equal((nint)80, Marshal.OffsetOf<FspDirInfoHeader>(nameof(FspDirInfoHeader.Padding)));

        // FSP_FSCTL_STREAM_INFO = 24 bytes (with 6B padding after Size before StreamSize)
        Assert.Equal(24, sizeof(FspStreamInfoHeader));
        Assert.Equal(24, Marshal.SizeOf<FspStreamInfoHeader>());
        Assert.Equal((nint)0, Marshal.OffsetOf<FspStreamInfoHeader>(nameof(FspStreamInfoHeader.Size)));
        Assert.Equal((nint)8, Marshal.OffsetOf<FspStreamInfoHeader>(nameof(FspStreamInfoHeader.StreamSize)));
        Assert.Equal((nint)16, Marshal.OffsetOf<FspStreamInfoHeader>(nameof(FspStreamInfoHeader.StreamAllocationSize)));

        // IO_STATUS_BLOCK = 16 bytes on 64-bit (Status + 4B align + Information)
        Assert.Equal(16, sizeof(IoStatusBlock));
        Assert.Equal(16, Marshal.SizeOf<IoStatusBlock>());
        Assert.Equal((nint)0, Marshal.OffsetOf<IoStatusBlock>(nameof(IoStatusBlock.Status)));
        Assert.Equal((nint)8, Marshal.OffsetOf<IoStatusBlock>(nameof(IoStatusBlock.Information)));

        // FSP_FILE_SYSTEM = 792 bytes
        Assert.Equal(792, sizeof(FspFileSystem));
        Assert.Equal(792, Marshal.SizeOf<FspFileSystem>());
        Assert.Equal((nint)8, Marshal.OffsetOf<FspFileSystem>(nameof(FspFileSystem.UserContext)));
        Assert.Equal((nint)16, Marshal.OffsetOf<FspFileSystem>(nameof(FspFileSystem.VolumeName)));
        Assert.Equal((nint)528, Marshal.OffsetOf<FspFileSystem>(nameof(FspFileSystem.VolumeHandle)));
        Assert.Equal((nint)552, Marshal.OffsetOf<FspFileSystem>(nameof(FspFileSystem.Operations)));
        Assert.Equal((nint)728, Marshal.OffsetOf<FspFileSystem>(nameof(FspFileSystem.Interface)));
        Assert.Equal((nint)752, Marshal.OffsetOf<FspFileSystem>(nameof(FspFileSystem.MountPoint)));
        Assert.Equal((nint)784, Marshal.OffsetOf<FspFileSystem>(nameof(FspFileSystem.UmFileContextIsUserContext2)));

        // DUPLICATE_EXTENTS_DATA = 32 bytes
        Assert.Equal(32, sizeof(DuplicateExtentsData));
        Assert.Equal(32, Marshal.SizeOf<DuplicateExtentsData>());
        Assert.Equal((nint)0, Marshal.OffsetOf<DuplicateExtentsData>(nameof(DuplicateExtentsData.FileHandle)));
        Assert.Equal((nint)8, Marshal.OffsetOf<DuplicateExtentsData>(nameof(DuplicateExtentsData.SourceFileOffset)));
        Assert.Equal((nint)16, Marshal.OffsetOf<DuplicateExtentsData>(nameof(DuplicateExtentsData.TargetFileOffset)));
        Assert.Equal((nint)24, Marshal.OffsetOf<DuplicateExtentsData>(nameof(DuplicateExtentsData.ByteCount)));

        // WinBtrfs v1.10 (maharmstone/btrfs src/btrfsioctl.h) & FILE_LEVEL_TRIM x64 ABI assertions
        Assert.Equal(WinBtrfsIoctl.SizeofBtrfsBalanceOpts, sizeof(WinBtrfsBalanceOpts));
        Assert.Equal((nint)76, Marshal.OffsetOf<WinBtrfsBalanceOpts>(nameof(WinBtrfsBalanceOpts.UsageStart)));
        Assert.Equal((nint)80, Marshal.OffsetOf<WinBtrfsBalanceOpts>(nameof(WinBtrfsBalanceOpts.Convert)));
        Assert.Equal(WinBtrfsIoctl.SizeofBtrfsStartBalance, sizeof(WinBtrfsStartBalance));
        Assert.Equal(WinBtrfsIoctl.SizeofBtrfsQueryBalance, sizeof(WinBtrfsQueryBalance));
        Assert.Equal((nint)32, Marshal.OffsetOf<WinBtrfsQueryBalance>(nameof(WinBtrfsQueryBalance.DataOpts)));
        Assert.Equal((nint)120, Marshal.OffsetOf<WinBtrfsQueryBalance>(nameof(WinBtrfsQueryBalance.MetadataOpts)));
        Assert.Equal((nint)208, Marshal.OffsetOf<WinBtrfsQueryBalance>(nameof(WinBtrfsQueryBalance.SystemOpts)));
        Assert.Equal(WinBtrfsIoctl.OffsetofBtrfsQueryScrubErrors, sizeof(WinBtrfsQueryScrubHeader));
        Assert.Equal(WinBtrfsIoctl.SizeofBtrfsScrubError, sizeof(WinBtrfsScrubError));
        Assert.Equal(WinBtrfsIoctl.SizeofBtrfsQueryScrub, sizeof(WinBtrfsQueryScrub));
        Assert.Equal((nint)WinBtrfsIoctl.OffsetofBtrfsQueryScrubErrors, Marshal.OffsetOf<WinBtrfsQueryScrub>(nameof(WinBtrfsQueryScrub.Errors)));
        Assert.Equal(WinBtrfsIoctl.SizeofFileLevelTrimHeader, sizeof(FileLevelTrimHeader));
        Assert.Equal(WinBtrfsIoctl.SizeofFileLevelTrimRange, sizeof(FileLevelTrimRange));
        Assert.Equal(WinBtrfsIoctl.SizeofFileLevelTrimOutput, sizeof(FileLevelTrimOutput));

        // FILE_FULL_EA_INFORMATION fixed header = 8 bytes
        Assert.Equal(8, sizeof(FspFullEaInfoHeader));
        Assert.Equal(8, Marshal.SizeOf<FspFullEaInfoHeader>());
        Assert.Equal((nint)0, Marshal.OffsetOf<FspFullEaInfoHeader>(nameof(FspFullEaInfoHeader.NextEntryOffset)));
        Assert.Equal((nint)4, Marshal.OffsetOf<FspFullEaInfoHeader>(nameof(FspFullEaInfoHeader.Flags)));
        Assert.Equal((nint)5, Marshal.OffsetOf<FspFullEaInfoHeader>(nameof(FspFullEaInfoHeader.EaNameLength)));
        Assert.Equal((nint)6, Marshal.OffsetOf<FspFullEaInfoHeader>(nameof(FspFullEaInfoHeader.EaValueLength)));

        // FSP_FILE_SYSTEM_INTERFACE = 512 bytes (64 pointers)
        Assert.Equal(512, sizeof(FspFileSystemInterface));
        Assert.Equal(512, Marshal.SizeOf<FspFileSystemInterface>());
        Assert.Equal((nint)(1 * 8), Marshal.OffsetOf<FspFileSystemInterface>(nameof(FspFileSystemInterface.SetVolumeLabel)));
        Assert.Equal((nint)(18 * 8), Marshal.OffsetOf<FspFileSystemInterface>(nameof(FspFileSystemInterface.ReadDirectory)));
        Assert.Equal((nint)(19 * 8), Marshal.OffsetOf<FspFileSystemInterface>(nameof(FspFileSystemInterface.ResolveReparsePoints)));
        Assert.Equal((nint)(20 * 8), Marshal.OffsetOf<FspFileSystemInterface>(nameof(FspFileSystemInterface.GetReparsePoint)));
        Assert.Equal((nint)(21 * 8), Marshal.OffsetOf<FspFileSystemInterface>(nameof(FspFileSystemInterface.SetReparsePoint)));
        Assert.Equal((nint)(22 * 8), Marshal.OffsetOf<FspFileSystemInterface>(nameof(FspFileSystemInterface.DeleteReparsePoint)));
        Assert.Equal((nint)(23 * 8), Marshal.OffsetOf<FspFileSystemInterface>(nameof(FspFileSystemInterface.GetStreamInfo)));
        Assert.Equal((nint)(24 * 8), Marshal.OffsetOf<FspFileSystemInterface>(nameof(FspFileSystemInterface.GetDirInfoByName)));
        Assert.Equal((nint)(25 * 8), Marshal.OffsetOf<FspFileSystemInterface>(nameof(FspFileSystemInterface.Control)));
        Assert.Equal((nint)(26 * 8), Marshal.OffsetOf<FspFileSystemInterface>(nameof(FspFileSystemInterface.SetDelete)));
        Assert.Equal((nint)(27 * 8), Marshal.OffsetOf<FspFileSystemInterface>(nameof(FspFileSystemInterface.CreateEx)));
        Assert.Equal((nint)(28 * 8), Marshal.OffsetOf<FspFileSystemInterface>(nameof(FspFileSystemInterface.OverwriteEx)));
        Assert.Equal((nint)(29 * 8), Marshal.OffsetOf<FspFileSystemInterface>(nameof(FspFileSystemInterface.GetEa)));
        Assert.Equal((nint)(30 * 8), Marshal.OffsetOf<FspFileSystemInterface>(nameof(FspFileSystemInterface.SetEa)));
        Assert.Equal((nint)(32 * 8), Marshal.OffsetOf<FspFileSystemInterface>(nameof(FspFileSystemInterface.DispatcherStopped)));

        // Large-sector WinFsp VolumeParams geometry mapping (prevents uint16 overflow at 65536!)
        WinFspAbi.MapVolumeSectorGeometry(4096, out ushort ss4, out ushort spau4);
        Assert.Equal((ushort)4096, ss4);
        Assert.Equal((ushort)1, spau4);
        WinFspAbi.MapVolumeSectorGeometry(16384, out ushort ss16, out ushort spau16);
        Assert.Equal((ushort)4096, ss16);
        Assert.Equal((ushort)4, spau16);
        WinFspAbi.MapVolumeSectorGeometry(65536, out ushort ss64, out ushort spau64);
        Assert.Equal((ushort)4096, ss64);
        Assert.Equal((ushort)16, spau64);
    }

    [Fact]
    public void WinFspHelpers_FileTimePathsErrorsAndDefaultSD()
    {
        var dt = new DateTime(2026, 12, 4, 10, 20, 30, DateTimeKind.Utc).AddTicks(1234567);
        ulong ft = WinFspAbi.DateTimeToFileTime(dt);
        var rt = WinFspAbi.FileTimeToDateTime(ft);
        Assert.Equal(dt, rt);

        Assert.Null(WinFspAbi.FileTimeToDateTime(0));
        Assert.Null(WinFspAbi.FileTimeToDateTime(ulong.MaxValue));
        Assert.Null(WinFspAbi.FileTimeToDateTime(ulong.MaxValue - 1));

        Assert.Equal("/", WinFspAbi.WinPathToBtrfs(@"\"));
        Assert.Equal("/a/b/c.txt", WinFspAbi.WinPathToBtrfs(@"\a\b\c.txt"));
        Assert.Equal("/dir", WinFspAbi.WinPathToBtrfs(@"\dir\"));
        Assert.Equal("/relative/file", WinFspAbi.WinPathToBtrfs(@"relative\file"));
        Assert.Equal(@"\a\b", WinFspAbi.BtrfsPathToWin("/a/b"));
        Assert.Equal(@"\", WinFspAbi.BtrfsPathToWin("/"));

        Assert.Equal(WinFspAbi.StatusObjectNameNotFound, WinFspAbi.MapErrorToNtStatus(new BtrfsException(BtrfsErrorKind.NotFound, "x")));
        Assert.Equal(WinFspAbi.StatusDirectoryNotEmpty, WinFspAbi.MapErrorToNtStatus(new BtrfsException(BtrfsErrorKind.NotEmpty, "x")));
        Assert.Equal(WinFspAbi.StatusMediaWriteProtected, WinFspAbi.MapErrorToNtStatus(new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "x")));

        byte[] sd = WinFspApi.BuildDefaultSecurityDescriptor();
        Assert.True(sd.Length >= 20, $"Security descriptor unexpectedly short: {sd.Length}");

        string expectedDll = RuntimeInformation.ProcessArchitecture switch
        {
            Architecture.Arm64 => "winfsp-a64.dll",
            Architecture.X86 => "winfsp-x86.dll",
            _ => "winfsp-x64.dll",
        };
        Assert.Equal(expectedDll, WinFspApi.GetDllFileName());

        FspFileSystemInterface* tbl = WinFspHost.GetOrCreateInterface();
        Assert.NotEqual(0, tbl->GetVolumeInfo);
        Assert.NotEqual(0, tbl->GetSecurityByName);
        Assert.NotEqual(0, tbl->Create);
        Assert.NotEqual(0, tbl->Open);
        Assert.NotEqual(0, tbl->Read);
        Assert.NotEqual(0, tbl->Write);
        Assert.NotEqual(0, tbl->ReadDirectory);
        Assert.NotEqual(0, tbl->Rename);
        Assert.NotEqual(0, tbl->CanDelete);
        Assert.NotEqual(0, tbl->Cleanup);
        Assert.NotEqual(0, tbl->SetVolumeLabel);
        Assert.NotEqual(0, tbl->ResolveReparsePoints);
        Assert.NotEqual(0, tbl->GetReparsePoint);
        Assert.NotEqual(0, tbl->SetReparsePoint);
        Assert.NotEqual(0, tbl->DeleteReparsePoint);
        Assert.NotEqual(0, tbl->GetStreamInfo);
        Assert.NotEqual(0, tbl->GetDirInfoByName);
        Assert.NotEqual(0, tbl->Control);
        Assert.NotEqual(0, tbl->SetDelete);
        Assert.NotEqual(0, tbl->CreateEx);
        Assert.NotEqual(0, tbl->OverwriteEx);
        Assert.NotEqual(0, tbl->GetEa);
        Assert.NotEqual(0, tbl->SetEa);
        Assert.NotEqual(0, tbl->DispatcherStopped);
    }

    [Fact]
    public void WinFspHost_CaseInsensitiveLookupAndPathStatuses()
    {
        var mem = new byte[16 * 1024 * 1024];
        using var dev = new MemoryBlockDevice(mem, 512, readOnly: false);
        BtrfsMkfs.Format([dev], MkfsOptions.Default());
        using (var fsRw = BtrfsFileSystem.Open(dev, new BtrfsOptions { SyncMode = true }))
        {
            fsRw.Mkdir("/dir1", 0x1ED);
            fsRw.Mkdir("/dir1/dir2", 0x1ED);
            fsRw.Mkdir("/dir1/dir2/dir3", 0x1ED);
            fsRw.WriteFile("/dir1/dir2/dir3/deep.txt", "deep-file"u8, 0x1A4);
        }

        using var fs = BtrfsFileSystem.Open(dev);
        using var host = new WinFspHost(fs, dev, 4096);

        var (resolved, fi, status) = host.ResolveCaseInsensitive(@"\DIR1\DIR2\DIR3\DEEP.TXT");
        Assert.Equal(WinFspAbi.StatusSuccess, status);
        Assert.Equal("/dir1/dir2/dir3/deep.txt", resolved);
        Assert.True(fi.IsRegular);

        // Missing leaf inside existing parent -> STATUS_OBJECT_NAME_NOT_FOUND
        var (_, _, leafStatus) = host.ResolveCaseInsensitive(@"\dir1\no_such_file.txt");
        Assert.Equal(WinFspAbi.StatusObjectNameNotFound, leafStatus);

        // Missing intermediate parent -> STATUS_OBJECT_PATH_NOT_FOUND
        var (_, _, parentStatus) = host.ResolveCaseInsensitive(@"\no_such_dir\file.txt");
        Assert.Equal(WinFspAbi.StatusObjectPathNotFound, parentStatus);
    }
}
