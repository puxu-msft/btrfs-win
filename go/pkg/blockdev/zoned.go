package blockdev

import (
	"errors"
	"fmt"
	"strings"
)

// ZonedModel identifies the zoned block device model (T10 ZBC / Linux blk-zoned).
type ZonedModel uint8

const (
	ZonedModelNone        ZonedModel = 0
	ZonedModelHostAware   ZonedModel = 1
	ZonedModelHostManaged ZonedModel = 2
)

func (m ZonedModel) String() string {
	switch m {
	case ZonedModelHostManaged:
		return "host-managed"
	case ZonedModelHostAware:
		return "host-aware"
	default:
		return "none"
	}
}

func ParseZonedModel(s string) (ZonedModel, error) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "", "none":
		return ZonedModelNone, nil
	case "host-aware", "ha":
		return ZonedModelHostAware, nil
	case "host-managed", "hm", "hm-smr":
		return ZonedModelHostManaged, nil
	default:
		return ZonedModelNone, fmt.Errorf("blockdev: unknown zoned model %q", s)
	}
}

// ZoneType matches SCSI ZBC / Linux BLK_ZONE_TYPE_* numeric values.
type ZoneType uint8

const (
	ZoneTypeConventional      ZoneType = 0x01
	ZoneTypeSeqWriteRequired  ZoneType = 0x02
	ZoneTypeSeqWritePreferred ZoneType = 0x03
)

func (t ZoneType) String() string {
	switch t {
	case ZoneTypeConventional:
		return "conventional"
	case ZoneTypeSeqWriteRequired:
		return "swr"
	case ZoneTypeSeqWritePreferred:
		return "swp"
	default:
		return fmt.Sprintf("unknown(0x%02x)", uint8(t))
	}
}

func (t ZoneType) IsSequential() bool {
	return t == ZoneTypeSeqWriteRequired
}

func ParseZoneType(s string) (ZoneType, error) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "conventional", "conv":
		return ZoneTypeConventional, nil
	case "swr", "seq-write-required", "sequential_write_required":
		return ZoneTypeSeqWriteRequired, nil
	case "swp", "seq-write-preferred", "sequential_write_preferred":
		return ZoneTypeSeqWritePreferred, nil
	default:
		return 0, fmt.Errorf("blockdev: unknown zone type %q", s)
	}
}

// ZoneCondition matches SCSI ZBC / Linux BLK_ZONE_COND_* numeric values.
type ZoneCondition uint8

const (
	ZoneCondNotWritePointer ZoneCondition = 0x00
	ZoneCondEmpty           ZoneCondition = 0x01
	ZoneCondImplicitOpen    ZoneCondition = 0x02
	ZoneCondExplicitOpen    ZoneCondition = 0x03
	ZoneCondClosed          ZoneCondition = 0x04
	ZoneCondReadOnly        ZoneCondition = 0x0D
	ZoneCondFull            ZoneCondition = 0x0E
	ZoneCondOffline         ZoneCondition = 0x0F
)

func (c ZoneCondition) String() string {
	switch c {
	case ZoneCondNotWritePointer:
		return "not-wp"
	case ZoneCondEmpty:
		return "empty"
	case ZoneCondImplicitOpen:
		return "imp-open"
	case ZoneCondExplicitOpen:
		return "exp-open"
	case ZoneCondClosed:
		return "closed"
	case ZoneCondReadOnly:
		return "read-only"
	case ZoneCondFull:
		return "full"
	case ZoneCondOffline:
		return "offline"
	default:
		return fmt.Sprintf("unknown(0x%02x)", uint8(c))
	}
}

func (c ZoneCondition) IsOpen() bool {
	return c == ZoneCondImplicitOpen || c == ZoneCondExplicitOpen
}

func (c ZoneCondition) IsActive() bool {
	return c == ZoneCondImplicitOpen || c == ZoneCondExplicitOpen || c == ZoneCondClosed
}

func ParseZoneCondition(s string) (ZoneCondition, error) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "not-wp", "not_wp":
		return ZoneCondNotWritePointer, nil
	case "empty":
		return ZoneCondEmpty, nil
	case "imp-open", "implicit-open", "imp_open":
		return ZoneCondImplicitOpen, nil
	case "exp-open", "explicit-open", "exp_open":
		return ZoneCondExplicitOpen, nil
	case "closed":
		return ZoneCondClosed, nil
	case "read-only", "readonly", "ro":
		return ZoneCondReadOnly, nil
	case "full":
		return ZoneCondFull, nil
	case "offline":
		return ZoneCondOffline, nil
	default:
		return 0, fmt.Errorf("blockdev: unknown zone condition %q", s)
	}
}

// ZoneInfo describes a single zone in byte units.
type ZoneInfo struct {
	Start        uint64
	Length       uint64
	Capacity     uint64
	WritePointer uint64
	Type         ZoneType
	Condition    ZoneCondition
}

// UsedBytes returns the written bytes within this zone (or Length for Conventional zones).
func (z ZoneInfo) UsedBytes() uint64 {
	if z.Type == ZoneTypeConventional {
		return z.Capacity
	}
	if z.Condition == ZoneCondFull {
		return z.Capacity
	}
	if z.WritePointer <= z.Start {
		return 0
	}
	used := z.WritePointer - z.Start
	if used > z.Capacity {
		return z.Capacity
	}
	return used
}

// ZonedInfo summarizes device-level zoned geometry and hardware resource quotas.
type ZonedInfo struct {
	Model          ZonedModel
	ZoneSize       uint64
	NumZones       uint32
	MaxOpenZones   uint32 // 0 means unlimited
	MaxActiveZones uint32 // 0 means unlimited
	Emulated       bool
}

// ZonedDevice extends Device with SCSI ZBC / Linux blk-zoned management primitives.
// Non-zoned devices do not implement this interface, incurring zero hot-path overhead.
type ZonedDevice interface {
	Device
	ZonedInfo() ZonedInfo
	ReportZones(startByte uint64, maxZones uint32) ([]ZoneInfo, error)
	ResetZone(zoneStart uint64) error
	OpenZone(zoneStart uint64) error
	CloseZone(zoneStart uint64) error
	FinishZone(zoneStart uint64) error
	ZoneAppend(zoneStart uint64, data []byte) (uint64, error)
}

var (
	// ErrZoneUnalignedWrite mirrors SCSI ILLEGAL REQUEST / UNALIGNED WRITE COMMAND (05/21/04).
	ErrZoneUnalignedWrite = errors.New("blockdev zoned: unaligned write command (offset != write pointer or unaligned length)")
	// ErrZoneBoundaryViolation mirrors SCSI ILLEGAL REQUEST / WRITE BOUNDARY VIOLATION (05/21/05).
	ErrZoneBoundaryViolation = errors.New("blockdev zoned: write crosses zone boundary or exceeds zone capacity")
	// ErrZoneReadOnlyOrOffline is returned when accessing a Full/ReadOnly/Offline zone improperly.
	ErrZoneReadOnlyOrOffline = errors.New("blockdev zoned: zone is full, read-only, or offline")
	// ErrZoneResourceLimit mirrors SCSI ILLEGAL REQUEST / INSUFFICIENT ZONE RESOURCES (05/55/0E).
	ErrZoneResourceLimit = errors.New("blockdev zoned: max open or active zone resource limit reached")
	// ErrNotZoned is returned when a zoned operation is requested on a non-zoned device.
	ErrNotZoned = errors.New("blockdev zoned: device is not a zoned block device")
)

// AsZoned returns dev as a ZonedDevice if it implements zoned semantics.
func AsZoned(dev Device) (ZonedDevice, bool) {
	if dev == nil {
		return nil, false
	}
	zd, ok := dev.(ZonedDevice)
	if !ok || zd.ZonedInfo().Model == ZonedModelNone {
		return nil, false
	}
	return zd, true
}
