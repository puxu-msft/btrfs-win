using System.Runtime.InteropServices;

namespace BtrfsWin.Core.BlockDev;

public interface IBlockDevice : IDisposable
{
    long Size { get; }
    int SectorSize { get; }
    bool ReadOnly { get; }
    int ReadAt(Span<byte> buffer, long offset);
    int WriteAt(ReadOnlySpan<byte> buffer, long offset);
    void Sync();
}

public static class BlockDeviceFactory
{
    public const int DefaultSectorSize = 512;

    public static IBlockDevice Open(string path, bool readOnly)
    {
        if (IsRawDevicePath(path))
        {
            if (!RuntimeInformation.IsOSPlatform(OSPlatform.Windows))
                throw new PlatformNotSupportedException("Raw device paths are only supported on Windows.");
            return WindowsRawBlockDevice.Open(path, readOnly);
        }
        return FileBlockDevice.Open(path, readOnly);
    }

    public static bool IsRawDevicePath(string path)
    {
        if (string.IsNullOrEmpty(path))
            return false;
        if (path.StartsWith(@"\\.\", StringComparison.Ordinal))
            return true;
        if (path.StartsWith(@"\\?\", StringComparison.Ordinal))
        {
            // Distinguish raw volume/device paths (\\?\Volume{...}, \\?\PhysicalDriveN, \\?\X:)
            // from Win32 extended-length file paths (\\?\C:\dir\file.img).
            var rest = path.AsSpan(4);
            if (rest.Length >= 3 && char.IsAsciiLetter(rest[0]) && rest[1] == ':' && rest[2] == '\\')
                return false;
            return true;
        }
        return false;
    }
}
