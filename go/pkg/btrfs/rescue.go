package btrfs

import (
	"errors"
	"fmt"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

// ErrConfirmationRequired is returned by ZeroLogDevices when a non-zero log_root is detected
// and the caller did not pass both Confirm and UnderstandDataLoss (and DryRun is false).
var ErrConfirmationRequired = errors.New("btrfs: explicit double confirmation (-confirm and -i-understand-data-loss) required to zero log_root")

// ZeroLogOptions controls offline superblock log_root zeroing (high-risk emergency rescue).
type ZeroLogOptions struct {
	DryRun             bool
	Confirm            bool
	UnderstandDataLoss bool
}

// ZeroLogReport summarizes inspection or offline clearing of superblock log_root.
type ZeroLogReport struct {
	FSID                   [16]byte
	Label                  string
	Generation             uint64
	CsumType               uint16
	NumDevices             uint64
	PreviousLogRoot        uint64
	PreviousLogRootTransID uint64
	PreviousLogRootLevel   uint8
	AlreadyClean           bool
	DryRun                 bool
	TargetDevices          int
	TargetSuperblocks      int
	DevicesUpdated         int
	SuperblocksUpdated     int
}

// ZeroLogDevices inspects all member devices of a Btrfs volume and (only when both Confirm and
// UnderstandDataLoss are true and DryRun is false) clears superblock log_root/log_root_transid/
// log_root_level across every valid superblock mirror on every member device, recomputing each
// superblock's csum_type checksum and syncing to disk.
//
// Safety boundaries (fail-closed):
//   - Refuses incomplete multi-device sets, mismatched FSIDs, or unreadable superblocks.
//   - Refuses volumes with unknown incompat_flags or unsupported compat_ro_flags.
//   - Works even when log_root points to a corrupt/unmapped tree block (power-loss rescue).
//   - Writes zero bytes when log_root is already 0, when DryRun is true, or when either
//     confirmation flag is absent.
func ZeroLogDevices(devs []blockdev.Device, opts ZeroLogOptions) (ZeroLogReport, error) {
	ds, sb, err := NewDeviceSet(devs)
	if err != nil {
		return ZeroLogReport{}, err
	}
	return ZeroLogDeviceSet(ds, sb, opts)
}

// ZeroLogDeviceSet operates on an already-assembled DeviceSet and authoritative Superblock.
func ZeroLogDeviceSet(ds *DeviceSet, sb *Superblock, opts ZeroLogOptions) (ZeroLogReport, error) {
	if ds == nil || sb == nil {
		return ZeroLogReport{}, fmt.Errorf("btrfs: nil DeviceSet or Superblock")
	}
	if uint64(ds.Count()) != sb.NumDevices {
		return ZeroLogReport{}, fmt.Errorf("btrfs: incomplete multi-device volume (provided %d of %d devices)", ds.Count(), sb.NumDevices)
	}
	if unknownIncompat := sb.IncompatFlags &^ IncompatSupportedMask; unknownIncompat != 0 {
		return ZeroLogReport{}, fmt.Errorf("%w: unsupported incompat_flags 0x%x; refusing offline zero-log", ErrUnsupported, unknownIncompat)
	}
	if unknownCompatRO := sb.CompatROFlags &^ CompatROSupportedMask; unknownCompatRO != 0 {
		return ZeroLogReport{}, fmt.Errorf("%w: unsupported compat_ro_flags 0x%x; refusing offline zero-log", ErrUnsupported, unknownCompatRO)
	}
	if _, err := CsumSize(sb.CsumType); err != nil {
		return ZeroLogReport{}, fmt.Errorf("%w: unsupported csum_type %d; refusing offline zero-log", ErrUnsupported, sb.CsumType)
	}

	members := ds.Members()
	rep := ZeroLogReport{
		FSID:                   sb.FSID,
		Label:                  sb.LabelString(),
		Generation:             sb.Generation,
		CsumType:               sb.CsumType,
		NumDevices:             sb.NumDevices,
		PreviousLogRoot:        sb.LogRoot,
		PreviousLogRootTransID: sb.LogRootTransID,
		PreviousLogRootLevel:   sb.LogRootLevel,
		DryRun:                 opts.DryRun,
		TargetDevices:          len(members),
	}

	// Scan all superblock mirrors on all members to count mirror slots and catch any mirror
	// with non-zero log_root even if primary had a torn update.
	hasNonZeroLog := sb.LogRoot != 0 || sb.LogRootTransID != 0 || sb.LogRootLevel != 0
	buf := make([]byte, SuperblockSize)
	for _, m := range members {
		devSize := m.Dev.Size()
		for _, sbOff := range SuperblockOffsets {
			if sbOff+SuperblockSize > devSize {
				continue
			}
			rep.TargetSuperblocks++
			if _, rerr := m.Dev.ReadAt(buf, sbOff); rerr != nil {
				continue
			}
			if mirrorSB, perr := ParseSuperblock(buf, uint64(sbOff)); perr == nil {
				if mirrorSB.LogRoot != 0 || mirrorSB.LogRootTransID != 0 || mirrorSB.LogRootLevel != 0 {
					hasNonZeroLog = true
					if rep.PreviousLogRoot == 0 && mirrorSB.LogRoot != 0 {
						rep.PreviousLogRoot = mirrorSB.LogRoot
						rep.PreviousLogRootTransID = mirrorSB.LogRootTransID
						rep.PreviousLogRootLevel = mirrorSB.LogRootLevel
					}
				}
			}
		}
	}

	if !hasNonZeroLog {
		rep.AlreadyClean = true
		return rep, nil
	}
	if opts.DryRun {
		return rep, nil
	}
	if !opts.Confirm || !opts.UnderstandDataLoss {
		return rep, ErrConfirmationRequired
	}
	if ds.AnyReadOnly() {
		return rep, ErrReadOnlyFS
	}

	// Barrier 1: flush all member devices before rewriting superblocks.
	if err := ds.SyncAll(); err != nil {
		return rep, fmt.Errorf("btrfs: pre-zero-log sync failed: %w", err)
	}

	cleanSB := *sb
	cleanSB.LogRoot = 0
	cleanSB.LogRootTransID = 0
	cleanSB.LogRootLevel = 0

	// Write backup mirrors first, then primary (0x10000) last, across every member device,
	// preserving each member's DevItem and recomputing each superblock's csum_type checksum.
	for _, m := range members {
		devSB := cleanSB
		devSB.DevItem = m.DevItem
		devSize := m.Dev.Size()
		wroteMember := false

		for i := len(SuperblockOffsets) - 1; i >= 0; i-- {
			sbOff := SuperblockOffsets[i]
			if sbOff+SuperblockSize > devSize {
				continue
			}
			raw, err := devSB.Marshal(uint64(sbOff))
			if err != nil {
				return rep, fmt.Errorf("btrfs: marshal superblock devid=%d at 0x%x: %w", m.DevItem.DevID, sbOff, err)
			}
			if _, err := m.Dev.WriteAt(raw, sbOff); err != nil {
				return rep, fmt.Errorf("btrfs: write superblock devid=%d at 0x%x: %w", m.DevItem.DevID, sbOff, err)
			}
			rep.SuperblocksUpdated++
			wroteMember = true
		}
		if wroteMember {
			rep.DevicesUpdated++
			cp := devSB
			cp.Bytenr = SuperblockOffset0
			m.Superblock = &cp
		}
	}

	// Barrier 2: flush updated superblocks to stable storage.
	if err := ds.SyncAll(); err != nil {
		return rep, fmt.Errorf("btrfs: post-zero-log sync failed: %w", err)
	}
	sb.LogRoot = 0
	sb.LogRootTransID = 0
	sb.LogRootLevel = 0
	return rep, nil
}
