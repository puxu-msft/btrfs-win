namespace BtrfsWin.Core.Btrfs;

public enum BtrfsErrorKind
{
    Internal,
    NotFound,
    NotDir,
    IsDir,
    AlreadyExists,
    NotEmpty,
    ReadOnlyFs,
    InvalidPath,
    NoSpace,
    Unsupported,
    NotSymlink,
    UnsupportedProfile,
    UnmappedLogical,
    CorruptData,
    Busy,
    Cancelled,
    NotRunning,
    AccessDenied,
    ConfirmationRequired,
}

public sealed class BtrfsException : Exception
{
    public BtrfsErrorKind Kind { get; }

    public BtrfsException(BtrfsErrorKind kind, string message, Exception? inner = null)
        : base(message, inner)
    {
        Kind = kind;
    }
}
