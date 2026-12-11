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
        if (EmulatedZonedBlockDevice.TryStripPrefix(path, out string cleanZonedPath))
        {
            raw = EmulatedZonedBlockDevice.Open(cleanZonedPath, readOnly);
        }
        else if (ScsiZbcCodec.IsScsiAddressPath(path))
        {
            if (!OperatingSystem.IsWindows())
                throw new PlatformNotSupportedException("Windows SCSI ZBC passthrough is only supported on Windows.");
            raw = WindowsZbcBlockDevice.Open(path, readOnly);
        }
        else if (IsRawDevicePath(path))
        {
            if (!OperatingSystem.IsWindows())
                throw new PlatformNotSupportedException("Raw device paths are only supported on Windows.");
            raw = WindowsRawBlockDevice.Open(path, readOnly);
        }
        else if (VhdxBlockDevice.IsVhdxPath(path) || VhdxBlockDevice.HasVhdxSignature(path))
        {
            raw = VhdxBlockDevice.Open(path, readOnly, vhdxOptions);
        }
        else if (EmulatedZonedBlockDevice.HasSidecar(path))
        {
            raw = EmulatedZonedBlockDevice.Open(path, readOnly);
        }
        else
        {
            raw = FileBlockDevice.Open(path, readOnly);
        }

        if (part == 0 && raw is IZonedBlockDevice)
            return raw;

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
    /// Opens a virtual HM-SMR image or probes a Windows SCSI ZBC / raw device as an <see cref="IZonedBlockDevice"/>.
    /// </summary>
    public static IZonedBlockDevice OpenZoned(string path, bool readOnly)
    {
        if (EmulatedZonedBlockDevice.TryStripPrefix(path, out string cleanPath))
            return EmulatedZonedBlockDevice.Open(cleanPath, readOnly);
        if (ScsiZbcCodec.IsScsiAddressPath(path) || IsRawDevicePath(path))
        {
            if (!OperatingSystem.IsWindows())
                throw new PlatformNotSupportedException("Windows SCSI ZBC passthrough is only supported on Windows.");
            return WindowsZbcBlockDevice.Open(path, readOnly);
        }
        if (EmulatedZonedBlockDevice.HasSidecar(path))
            return EmulatedZonedBlockDevice.Open(path, readOnly);
        throw new ZonedDeviceException(ZonedErrorKind.NotZoned,
            $"blockdev zoned: '{path}' has no {EmulatedZonedBlockDevice.SidecarSuffix} sidecar and is not a Windows SCSI/raw device");
    }

    /// <summary>
    /// Opens the raw underlying disk/image/VHDX without automatic partition slicing (used for partition table probing).
    /// </summary>
    public static IBlockDevice OpenRawUnpartitioned(string path, bool readOnly, VhdxOpenOptions? vhdxOptions = null)
    {
        if (EmulatedZonedBlockDevice.TryStripPrefix(path, out string cleanZonedPath))
            return EmulatedZonedBlockDevice.Open(cleanZonedPath, readOnly);
        if (ScsiZbcCodec.IsScsiAddressPath(path))
        {
            if (!OperatingSystem.IsWindows())
                throw new PlatformNotSupportedException("Windows SCSI ZBC passthrough is only supported on Windows.");
            return WindowsZbcBlockDevice.Open(path, readOnly);
        }
        if (IsRawDevicePath(path))
        {
            if (!OperatingSystem.IsWindows())
                throw new PlatformNotSupportedException("Raw device paths are only supported on Windows.");
            return WindowsRawBlockDevice.Open(path, readOnly);
        }
        if (VhdxBlockDevice.IsVhdxPath(path) || VhdxBlockDevice.HasVhdxSignature(path))
            return VhdxBlockDevice.Open(path, readOnly, vhdxOptions);
        if (EmulatedZonedBlockDevice.HasSidecar(path))
            return EmulatedZonedBlockDevice.Open(path, readOnly);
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
