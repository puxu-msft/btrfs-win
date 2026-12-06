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
    /// <summary>
    /// Best-effort discard/TRIM/hole-punch of a free physical range. Returns true if the backend performed a discard.
    /// </summary>
    bool Discard(long offset, long length);
}

public static class BlockDeviceFactory
{
    public const int DefaultSectorSize = 512;

    public static IBlockDevice Open(string path, bool readOnly, VhdxOpenOptions? vhdxOptions = null, int part = 0)
    {
        IBlockDevice raw;
        if (IsRawDevicePath(path))
        {
            if (!RuntimeInformation.IsOSPlatform(OSPlatform.Windows))
                throw new PlatformNotSupportedException("Raw device paths are only supported on Windows.");
            raw = WindowsRawBlockDevice.Open(path, readOnly);
        }
        else if (VhdxBlockDevice.IsVhdxPath(path) || VhdxBlockDevice.HasVhdxSignature(path))
        {
            raw = VhdxBlockDevice.Open(path, readOnly, vhdxOptions);
        }
        else
        {
            raw = FileBlockDevice.Open(path, readOnly);
        }

        try
        {
            return PartitionTable.OpenSlice(raw, part);
        }
        catch
        {
            raw.Dispose();
            throw;
        }
    }

    /// <summary>
    /// Opens the raw underlying disk/image/VHDX without automatic partition slicing (used for partition table probing).
    /// </summary>
    public static IBlockDevice OpenRawUnpartitioned(string path, bool readOnly, VhdxOpenOptions? vhdxOptions = null)
    {
        if (IsRawDevicePath(path))
        {
            if (!RuntimeInformation.IsOSPlatform(OSPlatform.Windows))
                throw new PlatformNotSupportedException("Raw device paths are only supported on Windows.");
            return WindowsRawBlockDevice.Open(path, readOnly);
        }
        if (VhdxBlockDevice.IsVhdxPath(path) || VhdxBlockDevice.HasVhdxSignature(path))
            return VhdxBlockDevice.Open(path, readOnly, vhdxOptions);
        return FileBlockDevice.Open(path, readOnly);
    }

    /// <summary>
    /// Parses a comma-separated device specification (e.g. "d1.img,d2.img") into individual paths.
    /// </summary>
    public static string[] SplitDeviceSpec(string spec)
    {
        if (string.IsNullOrWhiteSpace(spec))
            throw new ArgumentException("blockdev: empty device path specification", nameof(spec));
        var parts = spec.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        if (parts.Length == 0)
            throw new ArgumentException("blockdev: empty device path specification", nameof(spec));
        return parts;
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
