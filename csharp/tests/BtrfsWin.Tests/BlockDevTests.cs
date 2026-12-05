using BtrfsWin.Core.BlockDev;
using Xunit;

namespace BtrfsWin.Tests;

public sealed class BlockDevTests
{
    [Fact]
    public void MemoryBlockDevice_ReadWriteBoundsAndReadOnly()
    {
        var data = new byte[4096];
        using var rw = new MemoryBlockDevice(data, 512, readOnly: false);
        Assert.Equal(4096, rw.Size);
        Assert.Equal(512, rw.SectorSize);
        Assert.False(rw.ReadOnly);

        byte[] pattern = [1, 2, 3, 4, 5, 6, 7, 8];
        Assert.Equal(8, rw.WriteAt(pattern, 100));
        var readBuf = new byte[8];
        Assert.Equal(8, rw.ReadAt(readBuf, 100));
        Assert.Equal(pattern, readBuf);

        Assert.Throws<ArgumentOutOfRangeException>(() => rw.ReadAt(readBuf, 4092));
        Assert.Throws<ArgumentOutOfRangeException>(() => rw.WriteAt(pattern, -1));

        using var ro = new MemoryBlockDevice(data, 512, readOnly: true);
        Assert.Throws<InvalidOperationException>(() => ro.WriteAt(pattern, 0));
    }

    [Fact]
    public void FileBlockDevice_ReadWriteSyncAndBounds()
    {
        string tmpDir = TestPaths.TempTestDir("blockdev");
        string imgPath = Path.Combine(tmpDir, "filedev.bin");
        File.WriteAllBytes(imgPath, new byte[8192]);

        using (var dev = FileBlockDevice.Open(imgPath, readOnly: false))
        {
            Assert.Equal(8192, dev.Size);
            Assert.Equal(512, dev.SectorSize);
            byte[] payload = "btrfs-win-csharp-blockdev"u8.ToArray();
            dev.WriteAt(payload, 517);
            dev.Sync();

            var readBuf = new byte[payload.Length];
            dev.ReadAt(readBuf, 517);
            Assert.Equal(payload, readBuf);
        }

        using (var ro = FileBlockDevice.Open(imgPath, readOnly: true))
        {
            Assert.True(ro.ReadOnly);
            Assert.Throws<InvalidOperationException>(() => ro.WriteAt(new byte[4], 0));
        }
    }

    [Theory]
    [InlineData(@"\\.\PhysicalDrive0", true)]
    [InlineData(@"\\.\D:", true)]
    [InlineData(@"\\?\Volume{12345678-1234-1234-1234-1234567890ab}", true)]
    [InlineData(@"\\?\F:\src\btrfs-win\image.img", false)]
    [InlineData(@"F:\src\btrfs-win\image.img", false)]
    public void RawDevicePathDetection_DistinguishesRawDevicesFromLongFilePaths(string path, bool expectedRaw)
    {
        Assert.Equal(expectedRaw, BlockDeviceFactory.IsRawDevicePath(path));
    }
}
