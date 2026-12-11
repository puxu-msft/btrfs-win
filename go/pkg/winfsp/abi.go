package winfsp

import (
	"errors"
	"strings"
	"time"
	"unicode/utf16"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

// NTSTATUS constants used by WinFsp callbacks.
const (
	StatusSuccess              uint32 = 0x00000000
	StatusReparse              uint32 = 0x00000104
	StatusBufferOverflow       uint32 = 0x80000005
	StatusInvalidParameter     uint32 = 0xC000000D
	StatusInvalidDeviceRequest uint32 = 0xC0000010
	StatusEndOfFile            uint32 = 0xC0000011
	StatusAccessDenied         uint32 = 0xC0000022
	StatusBufferTooSmall       uint32 = 0xC0000023
	StatusObjectNameInvalid    uint32 = 0xC0000033
	StatusObjectNameNotFound   uint32 = 0xC0000034
	StatusObjectNameCollision  uint32 = 0xC0000035
	StatusObjectPathNotFound   uint32 = 0xC000003A
	StatusDiskFull             uint32 = 0xC000007F
	StatusMediaWriteProtected  uint32 = 0xC00000A2
	StatusDeviceNotReady       uint32 = 0xC00000A3
	StatusFileIsADirectory     uint32 = 0xC00000BA
	StatusNotSupported         uint32 = 0xC00000BB
	StatusDirectoryNotEmpty    uint32 = 0xC0000101
	StatusNotADirectory        uint32 = 0xC0000103
	StatusCancelled            uint32 = 0xC0000120
	StatusInternalError        uint32 = 0xC00000E5
	StatusNotAReparsePoint     uint32 = 0xC0000275
	StatusIoReparseTagMismatch uint32 = 0xC0000277
	StatusIoReparseDataInvalid uint32 = 0xC0000278
)

// Reparse point constants (NT symbolic link reparse point).
const (
	FileAttributeReparsePoint uint32 = 0x00000400
	IoReparseTagSymlink       uint32 = 0xA000000C
	SymlinkFlagRelative       uint32 = 0x00000001
)

// Reflink / DeviceControl IOCTL codes.
const (
	// Standard Windows FSCTL_DUPLICATE_EXTENTS_TO_FILE (CTL_CODE(FILE_DEVICE_FILE_SYSTEM, 209, METHOD_BUFFERED, FILE_WRITE_DATA)).
	FsctlDuplicateExtentsToFile uint32 = 0x00098344
	// WinFsp-forwardable variant with custom device bit 0x8000 set (winfsp-x64.sys requires DEVICE_TYPE & 0x8000 and METHOD_BUFFERED).
	IoctlBtrfsDuplicateExtents uint32 = 0x80098344
	// WinFsp-forwardable path-based Btrfs reflink IOCTL: CTL_CODE(0x8000|'B', 0x801, METHOD_BUFFERED, FILE_ANY_ACCESS).
	IoctlBtrfsCloneRange uint32 = 0x80422004
	// WinFsp-forwardable per-directory case sensitivity IOCTLs:
	// CTL_CODE(0x8000|'B', 0x802, METHOD_BUFFERED, FILE_ANY_ACCESS) and 0x803.
	IoctlBtrfsGetCaseSensitive uint32 = 0x80422008
	IoctlBtrfsSetCaseSensitive uint32 = 0x8042200C
)

// Windows FileCaseSensitiveInformation / SECURITY_INFORMATION constants.
const (
	FileCsFlagCaseSensitiveDir uint32 = 0x00000001

	OwnerSecurityInformation uint32 = 0x00000001
	GroupSecurityInformation uint32 = 0x00000002

	WinFileWriteAttributes uint32 = 0x00000100
)

// DuplicateExtentsData matches Win32 DUPLICATE_EXTENTS_DATA (32 bytes on x64).
type DuplicateExtentsData struct {
	FileHandle       uint64
	SourceFileOffset int64
	TargetFileOffset int64
	ByteCount        int64
}

// BtrfsCloneRangeHeader is the fixed 28-byte header for IoctlBtrfsCloneRange, followed by UTF-16LE source path.
type BtrfsCloneRangeHeader struct {
	SourceFileOffset  uint64
	TargetFileOffset  uint64
	ByteCount         uint64
	SourcePathByteLen uint32
}

// Win32 file attributes.
const (
	FileAttributeReadOnly  uint32 = 0x00000001
	FileAttributeHidden    uint32 = 0x00000002
	FileAttributeSystem    uint32 = 0x00000004
	FileAttributeDirectory uint32 = 0x00000010
	FileAttributeArchive   uint32 = 0x00000020
	FileAttributeNormal    uint32 = 0x00000080
	InvalidFileAttributes  uint32 = 0xFFFFFFFF
)

// NtCreateFile CreateOptions flags.
const (
	FileDirectoryFile    uint32 = 0x00000001
	FileNonDirectoryFile uint32 = 0x00000040
	FileDeleteOnClose    uint32 = 0x00001000
)

// WinFsp Cleanup flags.
const (
	FspCleanupDelete            uint32 = 0x01
	FspCleanupSetAllocationSize uint32 = 0x02
	FspCleanupSetArchiveBit     uint32 = 0x10
	FspCleanupSetLastAccessTime uint32 = 0x20
	FspCleanupSetLastWriteTime  uint32 = 0x40
	FspCleanupSetChangeTime     uint32 = 0x80
)

// WinFsp operation guard strategies.
const (
	OpGuardStrategyFine   uint32 = 0
	OpGuardStrategyCoarse uint32 = 1
)

// VolumeParams bitfield flags (FSP_FSCTL_VOLUME_PARAMS V0 Flags at offset 0x24).
const (
	VolFlagCaseSensitiveSearch         uint32 = 1 << 0
	VolFlagCasePreservedNames          uint32 = 1 << 1
	VolFlagUnicodeOnDisk               uint32 = 1 << 2
	VolFlagPersistentAcls              uint32 = 1 << 3
	VolFlagReparsePoints               uint32 = 1 << 4
	VolFlagReparsePointsAccessCheck    uint32 = 1 << 5
	VolFlagNamedStreams                uint32 = 1 << 6
	VolFlagHardLinks                   uint32 = 1 << 7
	VolFlagExtendedAttributes          uint32 = 1 << 8
	VolFlagReadOnlyVolume              uint32 = 1 << 9
	VolFlagPostCleanupWhenModifiedOnly uint32 = 1 << 10
	VolFlagPassQueryDirectoryPattern   uint32 = 1 << 11
	VolFlagAlwaysUseDoubleBuffering    uint32 = 1 << 12
	VolFlagPassQueryDirectoryFileName  uint32 = 1 << 13
	VolFlagFlushAndPurgeOnCleanup      uint32 = 1 << 14
	VolFlagDeviceControl               uint32 = 1 << 15
	VolFlagUmFileContextIsUserContext2 uint32 = 1 << 16
	VolFlagUmFileContextIsFullContext  uint32 = 1 << 17
	VolFlagUmNoReparsePointsDirCheck   uint32 = 1 << 18
	VolFlagAllowOpenInKernelMode             uint32 = 1 << 24
	VolFlagSupportsPosixUnlinkRename         uint32 = 1 << 29
	VolFlagPostDispositionWhenNecessaryOnly  uint32 = 1 << 30
)

// VolumeParams V1 bitfield flags (FSP_FSCTL_VOLUME_PARAMS V1 Flags at offset 456).
const (
	VolV1VolumeInfoTimeoutValid uint32 = 1 << 0
	VolV1DirInfoTimeoutValid    uint32 = 1 << 1
	VolV1SecurityTimeoutValid   uint32 = 1 << 2
	VolV1StreamInfoTimeoutValid uint32 = 1 << 3
	VolV1EaTimeoutValid         uint32 = 1 << 4
)

// WinFsp control device names for local disk and network UNC filesystems.
const (
	DiskDeviceName = "WinFsp.Disk"
	NetDeviceName  = "WinFsp.Net"
)

// VolumeParams matches FSP_FSCTL_VOLUME_PARAMS (504 bytes on x64).
type VolumeParams struct {
	Version                  uint16
	SectorSize               uint16
	SectorsPerAllocationUnit uint16
	MaxComponentLength       uint16
	VolumeCreationTime       uint64
	VolumeSerialNumber       uint32
	TransactTimeout          uint32
	IrpTimeout               uint32
	IrpCapacity              uint32
	FileInfoTimeout          uint32
	Flags                    uint32
	Prefix                   [192]uint16
	FileSystemName           [16]uint16
	// V1 extension fields (48 bytes)
	FlagsV1           uint32
	VolumeInfoTimeout uint32
	DirInfoTimeout    uint32
	SecurityTimeout   uint32
	StreamInfoTimeout uint32
	EaTimeout         uint32
	FsextControlCode  uint32
	Reserved32        [1]uint32
	Reserved64        [2]uint64
}

// VolumeInfo matches FSP_FSCTL_VOLUME_INFO (88 bytes on x64).
type VolumeInfo struct {
	TotalSize         uint64
	FreeSize          uint64
	VolumeLabelLength uint16
	VolumeLabel       [32]uint16
	_                 [3]uint16 // explicit tail padding to match C sizeof == 88
}

// FileInfo matches FSP_FSCTL_FILE_INFO (72 bytes on x64).
type FileInfo struct {
	FileAttributes uint32
	ReparseTag     uint32
	AllocationSize uint64
	FileSize       uint64
	CreationTime   uint64
	LastAccessTime uint64
	LastWriteTime  uint64
	ChangeTime     uint64
	IndexNumber    uint64
	HardLinks      uint32
	EaSize         uint32
}

// OpenFileInfo matches FSP_FSCTL_OPEN_FILE_INFO (88 bytes on x64).
type OpenFileInfo struct {
	FileInfo           FileInfo
	NormalizedName     uintptr
	NormalizedNameSize uint16
	_                  [3]uint16 // tail padding to 88 bytes
}

// DirInfoHeader matches the 104-byte fixed prefix of FSP_FSCTL_DIR_INFO on x64.
// Variable-length UTF-16LE FileNameBuf immediately follows at offset 104.
type DirInfoHeader struct {
	Size     uint16
	_        [3]uint16 // align FileInfo to offset 8
	FileInfo FileInfo
	Padding  [24]byte // union { UINT64 NextOffset; UINT8 Padding[24]; }
}

// StreamInfoHeader matches the 24-byte fixed prefix of FSP_FSCTL_STREAM_INFO on x64.
// Variable-length UTF-16LE StreamNameBuf immediately follows at offset 24.
type StreamInfoHeader struct {
	Size                 uint16
	_                    [3]uint16 // align StreamSize to offset 8
	StreamSize           uint64
	StreamAllocationSize uint64
}

// FileSystemInterface matches FSP_FILE_SYSTEM_INTERFACE (64 function pointers = 512 bytes on x64).
type FileSystemInterface struct {
	GetVolumeInfo        uintptr // 0
	SetVolumeLabel       uintptr // 1
	GetSecurityByName    uintptr // 2
	Create               uintptr // 3
	Open                 uintptr // 4
	Overwrite            uintptr // 5
	Cleanup              uintptr // 6
	Close                uintptr // 7
	Read                 uintptr // 8
	Write                uintptr // 9
	Flush                uintptr // 10
	GetFileInfo          uintptr // 11
	SetBasicInfo         uintptr // 12
	SetFileSize          uintptr // 13
	CanDelete            uintptr // 14
	Rename               uintptr // 15
	GetSecurity          uintptr // 16
	SetSecurity          uintptr // 17
	ReadDirectory        uintptr // 18
	ResolveReparsePoints uintptr // 19
	GetReparsePoint      uintptr // 20
	SetReparsePoint      uintptr // 21
	DeleteReparsePoint   uintptr // 22
	GetStreamInfo        uintptr // 23
	GetDirInfoByName     uintptr // 24
	Control              uintptr // 25
	SetDelete            uintptr // 26
	CreateEx             uintptr // 27
	OverwriteEx          uintptr // 28
	GetEa                uintptr // 29
	SetEa                uintptr // 30
	Obsolete0            uintptr // 31
	DispatcherStopped    uintptr // 32
	Reserved             [31]uintptr
}

const (
	// Windows FILETIME epoch is 1601-01-01 00:00:00 UTC; Unix epoch offset in 100ns ticks.
	fileTimeUnixEpochDiff uint64 = 116444736000000000
)

// TimeToFileTime converts a Go time.Time to Windows FILETIME (100-nanosecond intervals since 1601-01-01).
func TimeToFileTime(t time.Time) uint64 {
	if t.IsZero() {
		return fileTimeUnixEpochDiff
	}
	nsec := t.UnixNano()
	if nsec < 0 {
		return fileTimeUnixEpochDiff
	}
	return uint64(nsec/100) + fileTimeUnixEpochDiff
}

// FileTimeToTime converts a Windows FILETIME to UTC time.Time.
// Returns zero time for WinFsp "do not change" sentinel values (0, ^0, ^1).
func FileTimeToTime(ft uint64) time.Time {
	if ft == 0 || ft == ^uint64(0) || ft == ^uint64(1) {
		return time.Time{}
	}
	if ft <= fileTimeUnixEpochDiff {
		return time.Unix(0, 0).UTC()
	}
	ticks := ft - fileTimeUnixEpochDiff
	sec := int64(ticks / 10000000)
	nsec := int64((ticks % 10000000) * 100)
	return time.Unix(sec, nsec).UTC()
}

// CopyUTF16Fixed copies s into dst UTF-16LE buffer (NUL-terminated if space permits) and returns byte length written (excluding NUL).
func CopyUTF16Fixed(dst []uint16, s string) uint16 {
	u := utf16.Encode([]rune(s))
	if len(u) > len(dst) {
		u = u[:len(dst)]
	}
	copy(dst, u)
	if len(u) < len(dst) {
		dst[len(u)] = 0
	}
	return uint16(len(u) * 2)
}

// WinPathToBtrfs converts a WinFsp Windows path (e.g. `\dir\file.txt`) to a Btrfs POSIX path (`/dir/file.txt`).
func WinPathToBtrfs(winPath string) string {
	p := strings.ReplaceAll(winPath, "\\", "/")
	if p == "" || p[0] != '/' {
		p = "/" + p
	}
	if len(p) > 1 {
		p = strings.TrimRight(p, "/")
	}
	return p
}

// BtrfsPathToWin converts a Btrfs POSIX path (`/dir/file.txt`) to a WinFsp normalized Windows path (`\dir\file.txt`).
func BtrfsPathToWin(btrfsPath string) string {
	if btrfsPath == "" || btrfsPath == "/" {
		return `\`
	}
	p := strings.ReplaceAll(btrfsPath, "/", `\`)
	if p[0] != '\\' {
		p = `\` + p
	}
	return p
}

// FillFileInfo populates a WinFsp FileInfo struct from btrfs.FileInfo.
func FillFileInfo(dst *FileInfo, src btrfs.FileInfo, sectorSize uint64) {
	if dst == nil {
		return
	}
	var attrs uint32
	if src.IsDir() {
		attrs |= FileAttributeDirectory
	} else {
		attrs |= FileAttributeArchive
	}
	var reparseTag uint32
	if src.IsSymlink() {
		attrs |= FileAttributeReparsePoint
		reparseTag = IoReparseTagSymlink
	}
	// If no write bits are set on a regular file, reflect READONLY.
	if !src.IsDir() && !src.IsSymlink() && (src.Mode&0o222) == 0 {
		attrs |= FileAttributeReadOnly
	}
	if attrs == 0 {
		attrs = FileAttributeNormal
	}

	var allocSize uint64
	if !src.IsDir() && src.Size > 0 {
		if sectorSize == 0 {
			sectorSize = 4096
		}
		allocSize = ((src.Size + sectorSize - 1) / sectorSize) * sectorSize
	}

	ctime := src.OTime
	if ctime.IsZero() {
		ctime = src.CTime
	}

	*dst = FileInfo{
		FileAttributes: attrs,
		ReparseTag:     reparseTag,
		AllocationSize: allocSize,
		FileSize:       src.Size,
		CreationTime:   TimeToFileTime(ctime),
		LastAccessTime: TimeToFileTime(src.ATime),
		LastWriteTime:  TimeToFileTime(src.MTime),
		ChangeTime:     TimeToFileTime(src.CTime),
		IndexNumber:    (src.SubvolID << 48) | (src.Ino & 0x0000FFFFFFFFFFFF),
		HardLinks:      0,
		EaSize:         0,
	}
	if src.IsDir() {
		dst.FileSize = 0
		dst.AllocationSize = 0
	}
}

// MapErrorToNTSTATUS maps btrfs package errors to Windows NTSTATUS codes.
func MapErrorToNTSTATUS(err error) uint32 {
	if err == nil {
		return StatusSuccess
	}
	switch {
	case errors.Is(err, btrfs.ErrNotFound):
		return StatusObjectNameNotFound
	case errors.Is(err, btrfs.ErrNotDir):
		return StatusNotADirectory
	case errors.Is(err, btrfs.ErrIsDir):
		return StatusFileIsADirectory
	case errors.Is(err, btrfs.ErrExist):
		return StatusObjectNameCollision
	case errors.Is(err, btrfs.ErrNotEmpty):
		return StatusDirectoryNotEmpty
	case errors.Is(err, btrfs.ErrReadOnlyFS):
		return StatusMediaWriteProtected
	case errors.Is(err, btrfs.ErrNoSpace):
		return StatusDiskFull
	case errors.Is(err, btrfs.ErrInvalidPath):
		return StatusObjectNameInvalid
	case errors.Is(err, btrfs.ErrUnsupported):
		return StatusNotSupported
	case errors.Is(err, btrfs.ErrMaintenanceBusy), errors.Is(err, btrfs.ErrMaintenanceNotRunning):
		return StatusDeviceNotReady
	case errors.Is(err, btrfs.ErrMaintenanceAccessDenied):
		return StatusAccessDenied
	case errors.Is(err, btrfs.ErrMaintenanceCancelled):
		return StatusCancelled
	default:
		return StatusInternalError
	}
}
