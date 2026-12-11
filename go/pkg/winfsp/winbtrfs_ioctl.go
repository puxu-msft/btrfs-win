package winfsp

import (
	"encoding/binary"
	"fmt"
	"strings"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

// WinBtrfs v1.10 (maharmstone/btrfs src/btrfsioctl.h) and standard Windows maintenance FSCTL/IOCTL codes.
//
// WinFsp 2.2 kernel forwarding note:
// winfsp-x64.sys FspFsvolDeviceControl only forwards IRP_MJ_DEVICE_CONTROL codes where
// (DEVICE_TYPE & 0x8000) != 0 and (Code & 0x3) == METHOD_BUFFERED (0). Native WinBtrfs
// FSCTL_BTRFS_* codes use FILE_DEVICE_UNKNOWN (0x22) with METHOD_IN_DIRECT / METHOD_OUT_DIRECT,
// and standard FSCTL_FILE_LEVEL_TRIM uses FILE_DEVICE_FILE_SYSTEM (0x09).
// cbControl therefore handles BOTH the exact WinBtrfs v1.10 / Windows SDK codes AND their
// WinFsp-forwardable METHOD_BUFFERED custom-device (0x8022 / 0x8009) equivalents using the exact
// same binary struct layouts.
const (
	// WinBtrfs v1.10 native FSCTL_BTRFS_* codes (CTL_CODE(FILE_DEVICE_UNKNOWN=0x22, fn, method, FILE_ANY_ACCESS)).
	FsctlBtrfsStartBalance  uint32 = 0x002220C1 // fn 0x830, METHOD_IN_DIRECT
	FsctlBtrfsQueryBalance  uint32 = 0x002220C6 // fn 0x831, METHOD_OUT_DIRECT
	FsctlBtrfsPauseBalance  uint32 = 0x002220C9 // fn 0x832, METHOD_IN_DIRECT
	FsctlBtrfsResumeBalance uint32 = 0x002220CD // fn 0x833, METHOD_IN_DIRECT
	FsctlBtrfsStopBalance   uint32 = 0x002220D1 // fn 0x834, METHOD_IN_DIRECT
	FsctlBtrfsStartScrub    uint32 = 0x002220E6 // fn 0x839, METHOD_OUT_DIRECT
	FsctlBtrfsQueryScrub    uint32 = 0x002220EA // fn 0x83a, METHOD_OUT_DIRECT
	FsctlBtrfsPauseScrub    uint32 = 0x002220EE // fn 0x83b, METHOD_OUT_DIRECT
	FsctlBtrfsResumeScrub   uint32 = 0x002220F2 // fn 0x83c, METHOD_OUT_DIRECT
	FsctlBtrfsStopScrub     uint32 = 0x002220F6 // fn 0x83d, METHOD_OUT_DIRECT

	// Standard Windows SDK FSCTL_FILE_LEVEL_TRIM (CTL_CODE(FILE_DEVICE_FILE_SYSTEM=0x09, 130, METHOD_BUFFERED, FILE_WRITE_DATA)).
	FsctlFileLevelTrim uint32 = 0x00098208

	// WinFsp-forwardable METHOD_BUFFERED equivalents (custom device bit 0x8000 set).
	IoctlBtrfsStartBalance  uint32 = 0x802220C0 // CTL_CODE(0x8022, 0x830, METHOD_BUFFERED, FILE_ANY_ACCESS)
	IoctlBtrfsQueryBalance  uint32 = 0x802220C4 // CTL_CODE(0x8022, 0x831, METHOD_BUFFERED, FILE_ANY_ACCESS)
	IoctlBtrfsPauseBalance  uint32 = 0x802220C8 // CTL_CODE(0x8022, 0x832, METHOD_BUFFERED, FILE_ANY_ACCESS)
	IoctlBtrfsResumeBalance uint32 = 0x802220CC // CTL_CODE(0x8022, 0x833, METHOD_BUFFERED, FILE_ANY_ACCESS)
	IoctlBtrfsStopBalance   uint32 = 0x802220D0 // CTL_CODE(0x8022, 0x834, METHOD_BUFFERED, FILE_ANY_ACCESS)
	IoctlBtrfsStartScrub    uint32 = 0x802220E4 // CTL_CODE(0x8022, 0x839, METHOD_BUFFERED, FILE_ANY_ACCESS)
	IoctlBtrfsQueryScrub    uint32 = 0x802220E8 // CTL_CODE(0x8022, 0x83a, METHOD_BUFFERED, FILE_ANY_ACCESS)
	IoctlBtrfsPauseScrub    uint32 = 0x802220EC // CTL_CODE(0x8022, 0x83b, METHOD_BUFFERED, FILE_ANY_ACCESS)
	IoctlBtrfsResumeScrub   uint32 = 0x802220F0 // CTL_CODE(0x8022, 0x83c, METHOD_BUFFERED, FILE_ANY_ACCESS)
	IoctlBtrfsStopScrub     uint32 = 0x802220F4 // CTL_CODE(0x8022, 0x83d, METHOD_BUFFERED, FILE_ANY_ACCESS)
	IoctlBtrfsDiscard       uint32 = 0x80098208 // CTL_CODE(0x8009, 130, METHOD_BUFFERED, FILE_WRITE_DATA)
)

// WinBtrfs v1.10 btrfs_balance_opts.flags bits.
const (
	BtrfsBalanceOptsEnabled  uint64 = 0x001
	BtrfsBalanceOptsProfiles uint64 = 0x002
	BtrfsBalanceOptsDevID    uint64 = 0x004
	BtrfsBalanceOptsDRange   uint64 = 0x008
	BtrfsBalanceOptsVRange   uint64 = 0x010
	BtrfsBalanceOptsLimit    uint64 = 0x020
	BtrfsBalanceOptsStripes  uint64 = 0x040
	BtrfsBalanceOptsUsage    uint64 = 0x080
	BtrfsBalanceOptsConvert  uint64 = 0x100
	BtrfsBalanceOptsSoft     uint64 = 0x200

	BtrfsAvailAllocBitSingle uint64 = 0x1000000000000
)

// WinBtrfs v1.10 btrfs_query_balance.status bits.
const (
	BtrfsBalanceStopped   uint32 = 0
	BtrfsBalanceRunning   uint32 = 1
	BtrfsBalancePaused    uint32 = 2
	BtrfsBalanceRemoval   uint32 = 4
	BtrfsBalanceError     uint32 = 8
	BtrfsBalanceShrinking uint32 = 16
)

// WinBtrfs v1.10 btrfs_query_scrub.status values.
const (
	BtrfsScrubStopped uint32 = 0
	BtrfsScrubRunning uint32 = 1
	BtrfsScrubPaused  uint32 = 2

	// Optional 4-byte flags input for START_SCRUB (empty input defaults to repair=true matching WinBtrfs).
	BtrfsScrubFlagReadOnly uint32 = 0x00000001
)

// Exact x64 C ABI sizes verified against maharmstone/btrfs@v1.10 src/btrfsioctl.h.
const (
	SizeofBtrfsBalanceOpts      = 88
	SizeofBtrfsStartBalance     = 264
	SizeofBtrfsQueryBalance     = 296
	OffsetofBtrfsQueryScrubErrs = 64
	SizeofBtrfsScrubError       = 72
	SizeofBtrfsQueryScrub       = 136
	SizeofFileLevelTrimHeader   = 8
	SizeofFileLevelTrimRange    = 16
	SizeofFileLevelTrimOutput   = 4
)

// BtrfsBalanceOpts matches WinBtrfs v1.10 btrfs_balance_opts (88 bytes on x64).
type BtrfsBalanceOpts struct {
	Flags        uint64
	Profiles     uint64
	DevID        uint64
	DRangeStart  uint64
	DRangeEnd    uint64
	VRangeStart  uint64
	VRangeEnd    uint64
	LimitStart   uint64
	LimitEnd     uint64
	StripesStart uint16
	StripesEnd   uint16
	UsageStart   uint8
	UsageEnd     uint8
	_            [2]byte
	Convert      uint64
}

// BtrfsStartBalance matches WinBtrfs v1.10 btrfs_start_balance (264 bytes on x64: [0]=data, [1]=metadata, [2]=system).
type BtrfsStartBalance struct {
	Opts [3]BtrfsBalanceOpts
}

// BtrfsQueryBalance matches WinBtrfs v1.10 btrfs_query_balance (296 bytes on x64).
type BtrfsQueryBalance struct {
	Status       uint32
	_            uint32
	ChunksLeft   uint64
	TotalChunks  uint64
	Error        uint32
	_            uint32
	DataOpts     BtrfsBalanceOpts
	MetadataOpts BtrfsBalanceOpts
	SystemOpts   BtrfsBalanceOpts
}

// BtrfsQueryScrubHeader matches the fixed 64-byte prefix of WinBtrfs v1.10 btrfs_query_scrub
// (offsetof(btrfs_query_scrub, errors) == 64 on x64).
type BtrfsQueryScrubHeader struct {
	Status       uint32
	_            uint32
	StartTime    int64
	FinishTime   int64
	ChunksLeft   uint64
	TotalChunks  uint64
	DataScrubbed uint64
	Duration     uint64
	Error        uint32
	NumErrors    uint32
}

// BtrfsScrubError matches WinBtrfs v1.10 btrfs_scrub_error (72 bytes on x64).
type BtrfsScrubError struct {
	NextEntry  uint32
	_          uint32
	Address    uint64
	Device     uint64
	Recovered  int32
	IsMetadata int32
	Parity     int32
	_          uint32
	Payload    [32]byte // union { data (24B aligned); metadata (32B aligned) }
}

// BtrfsQueryScrub matches WinBtrfs v1.10 btrfs_query_scrub (136 bytes on x64).
type BtrfsQueryScrub struct {
	BtrfsQueryScrubHeader
	Errors BtrfsScrubError
}

// FileLevelTrimRange matches Win32 FILE_LEVEL_TRIM_RANGE (16 bytes).
type FileLevelTrimRange struct {
	Offset uint64
	Length uint64
}

// FileLevelTrimHeader matches the 8-byte header of Win32 FILE_LEVEL_TRIM.
type FileLevelTrimHeader struct {
	Key       uint32
	NumRanges uint32
}

// FileLevelTrimOutput matches Win32 FILE_LEVEL_TRIM_OUTPUT (4 bytes).
type FileLevelTrimOutput struct {
	NumRangesProcessed uint32
}

func decodeBtrfsBalanceOpts(b []byte) btrfs.WinBtrfsBalanceOptsRecord {
	return btrfs.WinBtrfsBalanceOptsRecord{
		Flags:        binary.LittleEndian.Uint64(b[0:8]),
		Profiles:     binary.LittleEndian.Uint64(b[8:16]),
		DevID:        binary.LittleEndian.Uint64(b[16:24]),
		DRangeStart:  binary.LittleEndian.Uint64(b[24:32]),
		DRangeEnd:    binary.LittleEndian.Uint64(b[32:40]),
		VRangeStart:  binary.LittleEndian.Uint64(b[40:48]),
		VRangeEnd:    binary.LittleEndian.Uint64(b[48:56]),
		LimitStart:   binary.LittleEndian.Uint64(b[56:64]),
		LimitEnd:     binary.LittleEndian.Uint64(b[64:72]),
		StripesStart: binary.LittleEndian.Uint16(b[72:74]),
		StripesEnd:   binary.LittleEndian.Uint16(b[74:76]),
		UsageStart:   b[76],
		UsageEnd:     b[77],
		Convert:      binary.LittleEndian.Uint64(b[80:88]),
	}
}

func encodeBtrfsBalanceOpts(dst []byte, o btrfs.WinBtrfsBalanceOptsRecord) {
	binary.LittleEndian.PutUint64(dst[0:8], o.Flags)
	binary.LittleEndian.PutUint64(dst[8:16], o.Profiles)
	binary.LittleEndian.PutUint64(dst[16:24], o.DevID)
	binary.LittleEndian.PutUint64(dst[24:32], o.DRangeStart)
	binary.LittleEndian.PutUint64(dst[32:40], o.DRangeEnd)
	binary.LittleEndian.PutUint64(dst[40:48], o.VRangeStart)
	binary.LittleEndian.PutUint64(dst[48:56], o.VRangeEnd)
	binary.LittleEndian.PutUint64(dst[56:64], o.LimitStart)
	binary.LittleEndian.PutUint64(dst[64:72], o.LimitEnd)
	binary.LittleEndian.PutUint16(dst[72:74], o.StripesStart)
	binary.LittleEndian.PutUint16(dst[74:76], o.StripesEnd)
	dst[76] = o.UsageStart
	dst[77] = o.UsageEnd
	dst[78] = 0
	dst[79] = 0
	binary.LittleEndian.PutUint64(dst[80:88], o.Convert)
}

func decodeWinBtrfsConvertProfileName(convert uint64) (string, bool) {
	if convert == BtrfsAvailAllocBitSingle {
		return "single", true
	}
	switch convert {
	case btrfs.BlockGroupDUP:
		return "dup", true
	case btrfs.BlockGroupRAID0:
		return "raid0", true
	case btrfs.BlockGroupRAID1:
		return "raid1", true
	case btrfs.BlockGroupRAID10:
		return "raid10", true
	case btrfs.BlockGroupRAID1C3:
		return "raid1c3", true
	case btrfs.BlockGroupRAID1C4:
		return "raid1c4", true
	case btrfs.BlockGroupRAID5:
		return "raid5", true
	case btrfs.BlockGroupRAID6:
		return "raid6", true
	default:
		return "", false
	}
}

// ParseWinBtrfsStartBalance validates and decodes a 264-byte WinBtrfs btrfs_start_balance payload.
// Returns (req, noop, ntstatus). Matching WinBtrfs balance.c, noop=true with StatusSuccess means
// no opts[0..2] had BTRFS_BALANCE_OPTS_ENABLED set. Unsupported WinBtrfs filter flags fail closed
// with StatusNotSupported rather than silently running an unbounded balance.
func ParseWinBtrfsStartBalance(in []byte) (btrfs.MaintenanceStartRequest, bool, uint32) {
	if len(in) < SizeofBtrfsStartBalance {
		return btrfs.MaintenanceStartRequest{}, false, StatusInvalidParameter
	}
	var opts [3]btrfs.WinBtrfsBalanceOptsRecord
	for i := 0; i < 3; i++ {
		opts[i] = decodeBtrfsBalanceOpts(in[i*SizeofBtrfsBalanceOpts : (i+1)*SizeofBtrfsBalanceOpts])
	}
	dataEnabled := (opts[0].Flags & BtrfsBalanceOptsEnabled) != 0
	metaEnabled := (opts[1].Flags & BtrfsBalanceOptsEnabled) != 0
	sysEnabled := (opts[2].Flags & BtrfsBalanceOptsEnabled) != 0
	if !dataEnabled && !metaEnabled && !sysEnabled {
		return btrfs.MaintenanceStartRequest{}, true, StatusSuccess
	}

	const unsupportedFlags = BtrfsBalanceOptsProfiles | BtrfsBalanceOptsDevID | BtrfsBalanceOptsDRange |
		BtrfsBalanceOptsVRange | BtrfsBalanceOptsLimit | BtrfsBalanceOptsStripes | BtrfsBalanceOptsSoft
	const knownFlags = BtrfsBalanceOptsEnabled | unsupportedFlags | BtrfsBalanceOptsUsage | BtrfsBalanceOptsConvert

	for i := 0; i < 3; i++ {
		o := opts[i]
		if (o.Flags & BtrfsBalanceOptsEnabled) == 0 {
			continue
		}
		if (o.Flags &^ knownFlags) != 0 {
			return btrfs.MaintenanceStartRequest{}, false, StatusInvalidParameter
		}
		if (o.Flags & BtrfsBalanceOptsUsage) != 0 {
			if o.UsageStart > o.UsageEnd || o.UsageEnd > 100 {
				return btrfs.MaintenanceStartRequest{}, false, StatusInvalidParameter
			}
			if o.UsageStart != 0 || i != 0 {
				return btrfs.MaintenanceStartRequest{}, false, StatusNotSupported
			}
		}
		if (o.Flags & unsupportedFlags) != 0 {
			return btrfs.MaintenanceStartRequest{}, false, StatusNotSupported
		}
	}

	// Standalone SYSTEM chunk balance is not supported without matching metadata conversion.
	if sysEnabled {
		if !metaEnabled || (opts[2].Flags&BtrfsBalanceOptsConvert) == 0 || (opts[1].Flags&BtrfsBalanceOptsConvert) == 0 || opts[2].Convert != opts[1].Convert {
			return btrfs.MaintenanceStartRequest{}, false, StatusNotSupported
		}
	}

	req := btrfs.MaintenanceStartRequest{
		Type:            btrfs.MaintTypeBalance,
		BalanceData:     &dataEnabled,
		BalanceMeta:     &metaEnabled,
		RawWinBtrfsOpts: &opts,
	}

	if dataEnabled {
		if (opts[0].Flags & BtrfsBalanceOptsConvert) != 0 {
			name, ok := decodeWinBtrfsConvertProfileName(opts[0].Convert)
			if !ok {
				return btrfs.MaintenanceStartRequest{}, false, StatusInvalidParameter
			}
			req.DConvert = name
		}
		if (opts[0].Flags & BtrfsBalanceOptsUsage) != 0 {
			du := int(opts[0].UsageEnd)
			req.DUsage = &du
		}
	}

	if metaEnabled {
		if (opts[1].Flags & BtrfsBalanceOptsConvert) != 0 {
			name, ok := decodeWinBtrfsConvertProfileName(opts[1].Convert)
			if !ok {
				return btrfs.MaintenanceStartRequest{}, false, StatusInvalidParameter
			}
			req.MConvert = name
		}
	}

	return req, false, StatusSuccess
}

// MarshalWinBtrfsQueryBalance serializes a WinBtrfsBalanceQuerySnapshot into a 296-byte btrfs_query_balance buffer.
func MarshalWinBtrfsQueryBalance(dst []byte, snap btrfs.WinBtrfsBalanceQuerySnapshot) (uint32, uint32) {
	if len(dst) < SizeofBtrfsQueryBalance {
		return 0, StatusInvalidParameter
	}
	clear(dst[:SizeofBtrfsQueryBalance])
	var status uint32 = BtrfsBalanceStopped
	if snap.Running {
		status = BtrfsBalanceRunning
	}
	errCode := uint32(StatusSuccess)
	if snap.HasError && snap.Err != nil {
		status |= BtrfsBalanceError
		errCode = MapErrorToNTSTATUS(snap.Err)
	}
	binary.LittleEndian.PutUint32(dst[0:4], status)
	binary.LittleEndian.PutUint64(dst[8:16], snap.ChunksLeft)
	binary.LittleEndian.PutUint64(dst[16:24], snap.TotalChunks)
	binary.LittleEndian.PutUint32(dst[24:28], errCode)
	encodeBtrfsBalanceOpts(dst[32:120], snap.Opts[0])
	encodeBtrfsBalanceOpts(dst[120:208], snap.Opts[1])
	encodeBtrfsBalanceOpts(dst[208:296], snap.Opts[2])
	return SizeofBtrfsQueryBalance, StatusSuccess
}

// MarshalWinBtrfsQueryScrub serializes a WinBtrfsScrubQuerySnapshot into a btrfs_query_scrub buffer (>= 64 bytes).
func MarshalWinBtrfsQueryScrub(dst []byte, snap btrfs.WinBtrfsScrubQuerySnapshot) (uint32, uint32) {
	if len(dst) < OffsetofBtrfsQueryScrubErrs {
		return 0, StatusBufferTooSmall
	}
	written := OffsetofBtrfsQueryScrubErrs
	if len(dst) >= SizeofBtrfsQueryScrub {
		written = SizeofBtrfsQueryScrub
	}
	clear(dst[:written])

	var status uint32 = BtrfsScrubStopped
	if snap.Running {
		status = BtrfsScrubRunning
	}
	var startFT, finishFT uint64
	if !snap.StartTime.IsZero() {
		startFT = TimeToFileTime(snap.StartTime)
	}
	if !snap.FinishTime.IsZero() {
		finishFT = TimeToFileTime(snap.FinishTime)
	}
	dur100ns := uint64(0)
	if snap.Duration > 0 {
		dur100ns = uint64(snap.Duration.Nanoseconds() / 100)
	}
	errCode := uint32(StatusSuccess)
	if snap.Err != nil {
		errCode = MapErrorToNTSTATUS(snap.Err)
	}

	binary.LittleEndian.PutUint32(dst[0:4], status)
	binary.LittleEndian.PutUint64(dst[8:16], startFT)
	binary.LittleEndian.PutUint64(dst[16:24], finishFT)
	binary.LittleEndian.PutUint64(dst[24:32], snap.ChunksLeft)
	binary.LittleEndian.PutUint64(dst[32:40], snap.TotalChunks)
	binary.LittleEndian.PutUint64(dst[40:48], snap.DataScrubbed)
	binary.LittleEndian.PutUint64(dst[48:56], dur100ns)
	binary.LittleEndian.PutUint32(dst[56:60], errCode)
	binary.LittleEndian.PutUint32(dst[60:64], snap.NumErrors)
	return uint32(written), StatusSuccess
}

// ParseFileLevelTrim validates an optional FILE_LEVEL_TRIM input buffer.
// An empty buffer is accepted as a full-volume online discard request (numRanges=0, fullVolume=true).
func ParseFileLevelTrim(in []byte) (numRanges uint32, fullVolume bool, ntstatus uint32) {
	if len(in) == 0 {
		return 0, true, StatusSuccess
	}
	if len(in) < SizeofFileLevelTrimHeader {
		return 0, false, StatusInvalidParameter
	}
	n := binary.LittleEndian.Uint32(in[4:8])
	needed := uint64(SizeofFileLevelTrimHeader) + uint64(n)*uint64(SizeofFileLevelTrimRange)
	if needed > uint64(len(in)) {
		return 0, false, StatusInvalidParameter
	}
	return n, false, StatusSuccess
}

// IsMaintenanceIoctl reports whether code is one of the supported WinBtrfs/Windows maintenance IOCTLs.
func IsMaintenanceIoctl(code uint32) bool {
	switch code {
	case FsctlBtrfsStartBalance, IoctlBtrfsStartBalance,
		FsctlBtrfsQueryBalance, IoctlBtrfsQueryBalance,
		FsctlBtrfsPauseBalance, IoctlBtrfsPauseBalance,
		FsctlBtrfsResumeBalance, IoctlBtrfsResumeBalance,
		FsctlBtrfsStopBalance, IoctlBtrfsStopBalance,
		FsctlBtrfsStartScrub, IoctlBtrfsStartScrub,
		FsctlBtrfsQueryScrub, IoctlBtrfsQueryScrub,
		FsctlBtrfsPauseScrub, IoctlBtrfsPauseScrub,
		FsctlBtrfsResumeScrub, IoctlBtrfsResumeScrub,
		FsctlBtrfsStopScrub, IoctlBtrfsStopScrub,
		FsctlFileLevelTrim, IoctlBtrfsDiscard:
		return true
	default:
		return false
	}
}

// FormatMaintenanceStatusLine formats a compact CLI summary line for a MaintenanceStatus snapshot.
func FormatMaintenanceStatusLine(st btrfs.MaintenanceStatus) string {
	var b strings.Builder
	fmt.Fprintf(&b, "maintenance: id=%s type=%s state=%s progress=%d%% chunks_left=%d/%d duration_ms=%d",
		st.TaskID, st.Type, st.State, st.ProgressPct, st.ChunksLeft, st.TotalChunks, st.DurationMs)
	if st.CancelRequested {
		b.WriteString(" cancel_requested=true")
	}
	if st.Summary != "" {
		fmt.Fprintf(&b, " | %s", st.Summary)
	}
	if st.Error != "" {
		fmt.Fprintf(&b, " | error=%s", st.Error)
	}
	return b.String()
}
