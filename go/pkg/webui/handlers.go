package webui

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
	"github.com/puxu/btrfs-win/go/pkg/vhdx"
	"github.com/puxu/btrfs-win/go/pkg/winfsp"
)

func (s *Server) handleGetSystem(w http.ResponseWriter, r *http.Request) {
	winfspOK, winfspVer := detectWinFsp()
	freeLetters := enumerateFreeDriveLetters()
	if freeLetters == nil {
		freeLetters = []string{}
	}
	writeJSON(w, http.StatusOK, SystemInfo{
		ControlPlane:     "go",
		Version:          ControlPlaneVersion,
		ListenAddr:       s.cfg.ListenAddr,
		WinFspInstalled:  winfspOK,
		WinFspVersion:    winfspVer,
		FreeDriveLetters: freeLetters,
		Engines:          s.discoverEngines(false),
	})
}

func (s *Server) handleGetDisks(w http.ResponseWriter, r *http.Request) {
	disks, err := queryPhysicalDisks()
	if err != nil {
		writeAPIError(w, http.StatusInternalServerError, "DISKS_QUERY_FAILED", err.Error())
		return
	}
	if disks == nil {
		disks = []PhysicalDisk{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"disks": disks})
}

// --- Volumes ---

func classifyVolumeKind(devices []string) string {
	if len(devices) > 1 {
		return "raid"
	}
	if len(devices) == 1 {
		p := devices[0]
		if strings.HasPrefix(p, `\\.\`) || strings.HasPrefix(p, `\\?\`) {
			return "physical"
		}
		if vhdx.IsVHDXPath(p) || vhdx.HasVHDXSignature(p) {
			return "vhdx"
		}
	}
	return "image"
}

func openFSForDevices(devices []string, readOnly bool) (*btrfs.FS, []blockdev.Device, error) {
	devs, err := btrfs.OpenDevices(strings.Join(devices, ","), "", readOnly)
	if err != nil {
		return nil, nil, err
	}
	fs, err := btrfs.OpenMulti(devs)
	if err != nil {
		for _, d := range devs {
			_ = d.Close()
		}
		return nil, nil, err
	}
	return fs, devs, nil
}

func closeFSAndDevs(fs *btrfs.FS, devs []blockdev.Device) error {
	var firstErr error
	if fs != nil {
		if err := fs.Close(); err != nil {
			firstErr = err
		}
	}
	for _, d := range devs {
		if d != nil {
			if err := d.Close(); err != nil && firstErr == nil {
				firstErr = err
			}
		}
	}
	return firstErr
}

func splitChunkTypeAndProfile(flags uint64) (string, string) {
	var kinds []string
	if flags&btrfs.BlockGroupData != 0 {
		kinds = append(kinds, "DATA")
	}
	if flags&btrfs.BlockGroupMetadata != 0 {
		kinds = append(kinds, "METADATA")
	}
	if flags&btrfs.BlockGroupSystem != 0 {
		kinds = append(kinds, "SYSTEM")
	}
	kindStr := strings.Join(kinds, "|")
	if kindStr == "" {
		kindStr = "UNKNOWN"
	}
	prof := flags & btrfs.BlockGroupProfileMask
	profStr := "single"
	switch prof {
	case btrfs.BlockGroupDUP:
		profStr = "dup"
	case btrfs.BlockGroupRAID0:
		profStr = "raid0"
	case btrfs.BlockGroupRAID1:
		profStr = "raid1"
	case btrfs.BlockGroupRAID10:
		profStr = "raid10"
	case btrfs.BlockGroupRAID1C3:
		profStr = "raid1c3"
	case btrfs.BlockGroupRAID1C4:
		profStr = "raid1c4"
	case btrfs.BlockGroupRAID5:
		profStr = "raid5"
	case btrfs.BlockGroupRAID6:
		profStr = "raid6"
	}
	return kindStr, profStr
}

func featureNamesFromSB(sb btrfs.Superblock) []string {
	var out []string
	if sb.CompatROFlags&btrfs.CompatROFreeSpaceTree != 0 {
		out = append(out, "free-space-tree")
	}
	if sb.CompatROFlags&btrfs.CompatROBlockGroupTree != 0 {
		out = append(out, "block-group-tree")
	}
	if sb.CompatROFlags&btrfs.CompatROVerity != 0 {
		out = append(out, "verity")
	}
	if sb.IncompatFlags&btrfs.IncompatMixedGroups != 0 {
		out = append(out, "mixed-bg")
	}
	if sb.IncompatFlags&btrfs.IncompatNoHoles != 0 {
		out = append(out, "no-holes")
	}
	if sb.IncompatFlags&btrfs.IncompatSkinnyMetadata != 0 {
		out = append(out, "skinny-metadata")
	}
	if sb.IncompatFlags&btrfs.IncompatExtendedIref != 0 {
		out = append(out, "extended-iref")
	}
	if sb.IncompatFlags&btrfs.IncompatCompressLZO != 0 {
		out = append(out, "compress-lzo")
	}
	if sb.IncompatFlags&btrfs.IncompatCompressZstd != 0 {
		out = append(out, "compress-zstd")
	}
	if sb.IncompatFlags&btrfs.IncompatRAID1C34 != 0 {
		out = append(out, "raid1c34")
	}
	if sb.IncompatFlags&btrfs.IncompatRAIDStripeTree != 0 {
		out = append(out, "raid-stripe-tree")
	}
	if sb.IncompatFlags&btrfs.IncompatSimpleQuota != 0 {
		out = append(out, "squota")
	}
	if out == nil {
		out = []string{}
	}
	return out
}

func (s *Server) buildVolumeSummary(rec VolumeRecord) VolumeSummary {
	sum := VolumeSummary{
		ID:           rec.ID,
		Name:         rec.Name,
		Kind:         rec.Kind,
		Devices:      append([]string(nil), rec.Devices...),
		FSID:         rec.FSID,
		DataProfiles: []string{},
		MetaProfiles: []string{},
	}
	if m, active := s.mounts.ActiveForVolume(rec.ID, rec.Devices); active {
		sum.Mounted = true
		sum.MountID = m.ID
		sum.MountPoint = m.MountPoint
		sum.MountEngine = m.Engine
	}

	fs, devs, err := openFSForDevices(rec.Devices, true)
	if err != nil {
		return sum
	}
	defer closeFSAndDevs(fs, devs)

	sb := fs.Superblock()
	sum.Label = sb.LabelString()
	sum.FSID = btrfs.FormatUUID(sb.FSID)
	sum.TotalBytes = sb.TotalBytes
	sum.BytesUsed = sb.BytesUsed
	sum.CsumType = btrfs.CsumTypeName(sb.CsumType)

	dataProfSet := map[string]struct{}{}
	metaProfSet := map[string]struct{}{}
	for _, c := range fs.Chunks() {
		_, prof := splitChunkTypeAndProfile(c.Type)
		if c.Type&btrfs.BlockGroupData != 0 {
			dataProfSet[prof] = struct{}{}
		}
		if c.Type&btrfs.BlockGroupMetadata != 0 {
			metaProfSet[prof] = struct{}{}
		}
	}
	for p := range dataProfSet {
		sum.DataProfiles = append(sum.DataProfiles, p)
	}
	for p := range metaProfSet {
		sum.MetaProfiles = append(sum.MetaProfiles, p)
	}
	sort.Strings(sum.DataProfiles)
	sort.Strings(sum.MetaProfiles)

	if svs, err := fs.ListSubvolumes(); err == nil {
		sum.SubvolCount = len(svs)
	}
	return sum
}

func (s *Server) handleListVolumes(w http.ResponseWriter, r *http.Request) {
	recs := s.store.ListVolumes()
	out := make([]VolumeSummary, 0, len(recs))
	for _, rec := range recs {
		out = append(out, s.buildVolumeSummary(rec))
	}
	writeJSON(w, http.StatusOK, map[string]any{"volumes": out})
}

func probeBtrfsFSID(filePath string) (string, uint64, bool) {
	var sbBuf [btrfs.SuperblockSize]byte
	if vhdx.IsVHDXPath(filePath) || vhdx.HasVHDXSignature(filePath) {
		d, err := vhdx.OpenDevice(filePath, true)
		if err != nil {
			return "", 0, false
		}
		_, rerr := d.ReadAt(sbBuf[:], btrfs.SuperblockOffset0)
		_ = d.Close()
		if rerr != nil {
			return "", 0, false
		}
	} else {
		f, err := os.Open(filePath)
		if err != nil {
			return "", 0, false
		}
		_, rerr := f.ReadAt(sbBuf[:], btrfs.SuperblockOffset0)
		_ = f.Close()
		if rerr != nil {
			return "", 0, false
		}
	}
	if !bytes.Equal(sbBuf[0x40:0x48], btrfs.SuperblockMagic[:]) {
		return "", 0, false
	}
	var fsid [16]byte
	copy(fsid[:], sbBuf[0x20:0x30])
	devID := binary.LittleEndian.Uint64(sbBuf[0xc9:0xd1])
	return btrfs.FormatUUID(fsid), devID, true
}

func (s *Server) handleRegisterVolumes(w http.ResponseWriter, r *http.Request) {
	var req RegisterVolumeRequest
	if err := decodeJSON(r, &req); err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_JSON", err.Error())
		return
	}

	var registered []VolumeSummary

	if req.ScanDir != "" {
		entries, err := os.ReadDir(req.ScanDir)
		if err != nil {
			writeAPIError(w, http.StatusBadRequest, "SCAN_DIR_FAILED", err.Error())
			return
		}
		type devHit struct {
			devID uint64
			path  string
		}
		byFSID := map[string][]devHit{}
		for _, e := range entries {
			if e.IsDir() {
				continue
			}
			full := filepath.Join(req.ScanDir, e.Name())
			fsid, devID, ok := probeBtrfsFSID(full)
			if !ok {
				continue
			}
			byFSID[fsid] = append(byFSID[fsid], devHit{devID: devID, path: full})
		}
		var fsids []string
		for id := range byFSID {
			fsids = append(fsids, id)
		}
		sort.Strings(fsids)
		for _, fsid := range fsids {
			hits := byFSID[fsid]
			sort.Slice(hits, func(i, j int) bool { return hits[i].devID < hits[j].devID })
			paths := make([]string, len(hits))
			for i, h := range hits {
				paths[i] = h.path
			}
			name := filepath.Base(paths[0])
			rec, err := s.store.UpsertVolume(VolumeRecord{
				Name:    name,
				Kind:    classifyVolumeKind(paths),
				Devices: paths,
				FSID:    fsid,
			})
			if err != nil {
				writeAPIError(w, http.StatusInternalServerError, "STATE_SAVE_FAILED", err.Error())
				return
			}
			registered = append(registered, s.buildVolumeSummary(rec))
		}
	}

	if len(req.Devices) > 0 {
		var cleanPaths []string
		for _, p := range req.Devices {
			for _, part := range strings.Split(p, ",") {
				part = strings.TrimSpace(part)
				if part != "" {
					cleanPaths = append(cleanPaths, part)
				}
			}
		}
		if len(cleanPaths) == 0 {
			writeAPIError(w, http.StatusBadRequest, "INVALID_DEVICES", "devices list is empty")
			return
		}
		fs, devs, err := openFSForDevices(cleanPaths, true)
		if err != nil {
			writeAPIError(w, http.StatusBadRequest, "INVALID_BTRFS_VOLUME", err.Error())
			return
		}
		sb := fs.Superblock()
		fsid := btrfs.FormatUUID(sb.FSID)
		label := sb.LabelString()
		_ = closeFSAndDevs(fs, devs)

		name := strings.TrimSpace(req.Name)
		if name == "" {
			if label != "" {
				name = label
			} else {
				name = filepath.Base(cleanPaths[0])
			}
		}
		rec, err := s.store.UpsertVolume(VolumeRecord{
			Name:    name,
			Kind:    classifyVolumeKind(cleanPaths),
			Devices: cleanPaths,
			FSID:    fsid,
		})
		if err != nil {
			writeAPIError(w, http.StatusInternalServerError, "STATE_SAVE_FAILED", err.Error())
			return
		}
		registered = append(registered, s.buildVolumeSummary(rec))
	}

	if registered == nil {
		registered = []VolumeSummary{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"volumes": registered})
}

func isRawDevicePath(p string) bool {
	s := strings.ToLower(strings.TrimSpace(p))
	return strings.HasPrefix(s, `\\.\`) ||
		strings.HasPrefix(s, `\\?\`) ||
		strings.HasPrefix(s, `\device\`) ||
		strings.HasPrefix(s, `/dev/`)
}

// validatePathsNotSystemDisk enforces WEB-SYSTEM-DISK-FAIL-OPEN: classifies EVERY target path
// authoritatively (independent of req.Kind!) and FAILS CLOSED if disk enumeration fails or
// if any target matches a Windows system/boot disk, partition, or volume.
func validatePathsNotSystemDisk(kind string, paths []string) (int, string, string) {
	needsCheck := strings.EqualFold(strings.TrimSpace(kind), "physical")
	for _, p := range paths {
		if isRawDevicePath(p) {
			needsCheck = true
			break
		}
	}
	if !needsCheck {
		return 0, "", ""
	}
	sysDrive := strings.ToUpper(strings.TrimSpace(os.Getenv("SystemDrive")))
	if sysDrive == "" {
		sysDrive = "C:"
	}
	for _, rawP := range paths {
		lp := strings.ToLower(strings.TrimSpace(rawP))
		// Always block direct raw system drive letter access (e.g. \\.\C:, \\?\C:) and unverified device namespaces immediately.
		if lp == strings.ToLower(`\\.\`+sysDrive) || lp == strings.ToLower(`\\?\`+sysDrive) ||
			lp == strings.ToLower(`\\.\`+sysDrive+`\`) || lp == strings.ToLower(`\\?\`+sysDrive+`\`) {
			return http.StatusForbidden, "SYSTEM_DISK_PROTECTED",
				fmt.Sprintf("refusing to format Windows system drive %s", rawP)
		}
		if strings.HasPrefix(lp, `\\?\volume{`) || strings.HasPrefix(lp, `\\.\volume{`) || strings.HasPrefix(lp, `\device\`) {
			return http.StatusForbidden, "SYSTEM_DISK_PROTECTED",
				fmt.Sprintf("refusing to format unverified raw volume/device namespace path %s", rawP)
		}
	}
	disks, err := queryPhysicalDisksAuthoritative()
	if err != nil {
		return http.StatusForbidden, "SYSTEM_DISK_CHECK_FAILED",
			fmt.Sprintf("refusing raw/physical format because Windows system/boot disk classification failed (fail-closed): %v", err)
	}
	if len(disks) == 0 {
		return http.StatusForbidden, "SYSTEM_DISK_CHECK_FAILED",
			"refusing raw/physical format because no physical disks could be verified (fail-closed)"
	}

	for _, rawP := range paths {
		lp := strings.ToLower(strings.TrimSpace(rawP))
		matchedKnownNonSystem := false
		for _, d := range disks {
			if strings.EqualFold(d.DevicePath, lp) {
				if d.IsSystem || d.IsBoot {
					return http.StatusForbidden, "SYSTEM_DISK_PROTECTED",
						fmt.Sprintf("refusing to format system/boot disk %s (%s)", d.DevicePath, d.FriendlyName)
				}
				matchedKnownNonSystem = true
			}
			for _, pt := range d.Partitions {
				matchPart := strings.EqualFold(pt.DevicePath, lp) ||
					(pt.DriveLetter != "" && (strings.EqualFold(`\\.\`+pt.DriveLetter, lp) || strings.EqualFold(`\\?\`+pt.DriveLetter, lp)))
				if matchPart {
					if d.IsSystem || d.IsBoot || strings.EqualFold(pt.DriveLetter, sysDrive) {
						return http.StatusForbidden, "SYSTEM_DISK_PROTECTED",
							fmt.Sprintf("refusing to format partition on system/boot disk %s", d.DevicePath)
					}
					matchedKnownNonSystem = true
				}
			}
		}
		if isRawDevicePath(rawP) && !matchedKnownNonSystem {
			return http.StatusForbidden, "SYSTEM_DISK_PROTECTED",
				fmt.Sprintf("refusing to format raw device %q: could not verify it is a non-system/non-boot disk (fail-closed)", rawP)
		}
	}
	return 0, "", ""
}

func (s *Server) handleDeleteVolume(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	release, ok := s.acquireVolumeWriteLease(w, vol, "volume.delete")
	if !ok {
		return
	}
	defer release()

	deleteFiles := strings.EqualFold(r.URL.Query().Get("deleteFiles"), "true")
	deletedFiles := []string{}
	failedFiles := []DeleteVolumeFileFailure{}

	// delete-false-success: remove files FIRST and verify every deletion succeeded BEFORE
	// dropping the volume from the registry or reporting ok:true!
	if deleteFiles {
		for _, p := range vol.Devices {
			if isRawDevicePath(p) {
				continue
			}
			if err := os.Remove(p); err != nil && !errors.Is(err, os.ErrNotExist) {
				failedFiles = append(failedFiles, DeleteVolumeFileFailure{Path: p, Error: err.Error()})
			} else {
				deletedFiles = append(deletedFiles, p)
			}
		}
		if len(failedFiles) > 0 {
			msgs := make([]string, 0, len(failedFiles))
			for _, f := range failedFiles {
				msgs = append(msgs, fmt.Sprintf("%s: %s", f.Path, f.Error))
			}
			writeJSON(w, http.StatusInternalServerError, DeleteVolumeResponse{
				OK:           false,
				Deleted:      false,
				ID:           vol.ID,
				FilesDeleted: false,
				DeletedFiles: deletedFiles,
				FailedFiles:  failedFiles,
				Error:        fmt.Sprintf("failed to delete %d volume file(s): %s", len(failedFiles), strings.Join(msgs, "; ")),
				Code:         "DELETE_FILES_FAILED",
			})
			return
		}
	}

	_, found, err := s.store.DeleteVolume(vol.ID)
	if err != nil {
		writeAPIError(w, http.StatusInternalServerError, "STATE_SAVE_FAILED", err.Error())
		return
	}
	if !found {
		writeAPIError(w, http.StatusNotFound, "VOLUME_NOT_FOUND", "volume not found")
		return
	}
	writeJSON(w, http.StatusOK, DeleteVolumeResponse{
		OK:           true,
		Deleted:      true,
		ID:           vol.ID,
		FilesDeleted: deleteFiles,
		DeletedFiles: deletedFiles,
		FailedFiles:  failedFiles,
	})
}

func (s *Server) handleCreateVolume(w http.ResponseWriter, r *http.Request) {
	var req CreateVolumeRequest
	if err := decodeJSON(r, &req); err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_JSON", err.Error())
		return
	}
	if len(req.Paths) == 0 {
		writeAPIError(w, http.StatusBadRequest, "INVALID_PATHS", "at least one path is required")
		return
	}

	// WEB-SYSTEM-DISK-FAIL-OPEN: authoritatively guard ALL raw/physical target paths and fail closed!
	if status, code, msg := validatePathsNotSystemDisk(req.Kind, req.Paths); status != 0 {
		writeAPIError(w, status, code, msg)
		return
	}

	// Acquire exclusive write lease on target paths BEFORE formatting!
	release, conflict, ok := s.leases.AcquireOp("mkfs", req.Paths, 0)
	if !ok {
		if conflict != nil && conflict.IsMount {
			writeMountConflict(w, req.Name, conflict.MountID, "", "", conflict.CanUnmount)
		} else {
			writeAPIError(w, http.StatusConflict, "VOLUME_BUSY", "target paths are currently busy with another operation")
		}
		return
	}
	defer release()

	opts := btrfs.DefaultMkfsOptions()
	opts.Label = req.Label
	if req.Csum != "" {
		ct, err := btrfs.ParseCsumType(req.Csum)
		if err != nil {
			writeAPIError(w, http.StatusBadRequest, "INVALID_CSUM", err.Error())
			return
		}
		opts.CsumType = ct
	}
	if req.DataProfile != "" {
		dp, err := btrfs.ParseBlockGroupProfile(req.DataProfile)
		if err != nil {
			writeAPIError(w, http.StatusBadRequest, "INVALID_DATA_PROFILE", err.Error())
			return
		}
		opts.DataProfile = dp
		opts.HasDataProfile = true
	}
	if req.MetaProfile != "" {
		mp, err := btrfs.ParseBlockGroupProfile(req.MetaProfile)
		if err != nil {
			writeAPIError(w, http.StatusBadRequest, "INVALID_META_PROFILE", err.Error())
			return
		}
		opts.MetadataProfile = mp
		opts.HasMetadataProfile = true
	}
	if req.SectorSize > 0 {
		opts.SectorSize = req.SectorSize
	}
	if req.NodeSize > 0 {
		opts.NodeSize = req.NodeSize
	}
	if len(req.Features) > 0 {
		if err := btrfs.ParseMkfsFeatures(strings.Join(req.Features, ","), &opts); err != nil {
			writeAPIError(w, http.StatusBadRequest, "INVALID_FEATURES", err.Error())
			return
		}
	}

	// WEB-MKFS-ENGINE-CONTRACT: validate requested engine BEFORE writing anything to disk!
	engine := normEngine(req.Engine)
	var engInfo EngineInfo
	if engine != "go" || req.AutoMount {
		var avail bool
		engInfo, avail = s.findEngineBinary(engine)
		if !avail || engInfo.Path == "" {
			writeAPIError(w, http.StatusBadRequest, "ENGINE_NOT_AVAILABLE", fmt.Sprintf("requested engine %q is not available", engine))
			return
		}
	}

	start := time.Now()
	jobID := s.store.StartJob("mkfs", "", engine, fmt.Sprintf("Create %s volume %q (%d dev)", req.Kind, req.Name, len(req.Paths)))

	useVHDX := strings.EqualFold(req.Kind, "vhdx") || req.VHDXFixed
	var fsidStr, summaryOut, detailOut string

	if engine != "go" {
		// Genuinely dispatch mkfs to the selected engine binary (csharp / zig)!
		mkArgs := []string{"mkfs", "-force"}
		if req.Label != "" {
			mkArgs = append(mkArgs, "-label", req.Label)
		}
		if req.Csum != "" {
			mkArgs = append(mkArgs, "-csum", req.Csum)
		}
		if req.DataProfile != "" {
			mkArgs = append(mkArgs, "-data", req.DataProfile)
		}
		if req.MetaProfile != "" {
			mkArgs = append(mkArgs, "-metadata", req.MetaProfile)
		}
		if len(req.Features) > 0 {
			mkArgs = append(mkArgs, "-features", strings.Join(req.Features, ","))
		}
		if req.SectorSize > 0 {
			mkArgs = append(mkArgs, "-sectorsize", strconv.FormatUint(uint64(req.SectorSize), 10))
		}
		if req.NodeSize > 0 {
			mkArgs = append(mkArgs, "-nodesize", strconv.FormatUint(uint64(req.NodeSize), 10))
		}
		if req.SizeBytes > 0 {
			mkArgs = append(mkArgs, "-size", strconv.FormatUint(req.SizeBytes, 10))
		}
		if req.VHDXFixed {
			mkArgs = append(mkArgs, "-vhdx-fixed")
		} else if useVHDX {
			mkArgs = append(mkArgs, "-vhdx")
		}
		mkArgs = append(mkArgs, strings.Join(req.Paths, ","))
		out, err := runExternalCLI(engInfo.Path, mkArgs...)
		if err != nil {
			s.store.FinishJob(jobID, false, time.Since(start), "mkfs failed", err.Error())
			writeAPIError(w, http.StatusBadRequest, "MKFS_FAILED", err.Error())
			return
		}
		// Inspect formatted superblock to record authoritative FSID.
		if fs, devs, oerr := openFSForDevices(req.Paths, true); oerr == nil {
			sb := fs.Superblock()
			fsidStr = btrfs.FormatUUID(sb.FSID)
			_ = closeFSAndDevs(fs, devs)
		}
		summaryOut = fmt.Sprintf("Formatted %s via %s (FSID=%s)", req.Name, engine, fsidStr)
		detailOut = out
	} else {
		rep, err := btrfs.PrepareAndFormatPaths(req.Paths, req.SizeBytes, useVHDX, req.VHDXFixed, true, opts)
		if err != nil {
			s.store.FinishJob(jobID, false, time.Since(start), "mkfs failed", err.Error())
			writeAPIError(w, http.StatusBadRequest, "MKFS_FAILED", err.Error())
			return
		}
		fsidStr = btrfs.FormatUUID(rep.FSID)
		summaryOut = fmt.Sprintf("Formatted %s (FSID=%s, %s/%s)", req.Name, fsidStr, rep.DataProfile, rep.MetaProfile)
		detailOut = fmt.Sprintf("fsid=%s total=%d data=%s meta=%s", fsidStr, rep.TotalBytes, rep.DataProfile, rep.MetaProfile)
	}

	name := strings.TrimSpace(req.Name)
	if name == "" {
		if req.Label != "" {
			name = req.Label
		} else {
			name = filepath.Base(req.Paths[0])
		}
	}
	kind := classifyVolumeKind(req.Paths)
	rec, err := s.store.UpsertVolume(VolumeRecord{
		Name:    name,
		Kind:    kind,
		Devices: req.Paths,
		FSID:    fsidStr,
	})
	if err != nil {
		s.store.FinishJob(jobID, false, time.Since(start), "save volume failed", err.Error())
		writeAPIError(w, http.StatusInternalServerError, "STATE_SAVE_FAILED", err.Error())
		return
	}

	s.store.FinishJob(jobID, true, time.Since(start), summaryOut, detailOut)

	resp := CreateVolumeResponse{
		Volume: s.buildVolumeSummary(rec),
	}

	if req.AutoMount {
		// Release mkfs write lease before acquiring the mount lease!
		release()
		mInfo, merr := s.mounts.Start(engInfo.Path, MountRequest{
			VolumeID:   rec.ID,
			Devices:    rec.Devices,
			MountPoint: req.MountPoint,
			Engine:     engInfo.Name,
			Compress:   req.Compress,
			Discard:    req.Discard,
			VolName:    req.Label,
		})
		if merr != nil {
			// WEB-MKFS-ENGINE-CONTRACT: format succeeded and volume is persisted; report BOTH
			// the created volume and the separate auto-mount failure cleanly instead of hiding the volume!
			resp.MountError = merr.Error()
			writeJSON(w, http.StatusCreated, resp)
			return
		}
		resp.Mount = &mInfo
		resp.Volume = s.buildVolumeSummary(rec)
	}

	writeJSON(w, http.StatusCreated, resp)
}

func (s *Server) handleInspectVolume(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	fs, devs, err := openFSForDevices(vol.Devices, true)
	if err != nil {
		writeAPIError(w, http.StatusInternalServerError, "OPEN_VOLUME_FAILED", err.Error())
		return
	}
	defer closeFSAndDevs(fs, devs)

	sb := fs.Superblock()
	defID := fs.DefaultSubvolID()

	// Build devices slice mapping DevID -> configured path where order matches.
	devItems := fs.Devices()
	devInfos := make([]VolumeDeviceInfo, len(devItems))
	for i, di := range devItems {
		p := ""
		if int(di.DevID-1) >= 0 && int(di.DevID-1) < len(vol.Devices) {
			p = vol.Devices[di.DevID-1]
		} else if i < len(vol.Devices) {
			p = vol.Devices[i]
		}
		devInfos[i] = VolumeDeviceInfo{
			DevID:      di.DevID,
			UUID:       btrfs.FormatUUID(di.UUID),
			TotalBytes: di.TotalBytes,
			BytesUsed:  di.BytesUsed,
			Path:       p,
		}
	}

	chunks := fs.Chunks()
	chunkInfos := make([]ChunkInfo, len(chunks))
	for i, c := range chunks {
		kt, pf := splitChunkTypeAndProfile(c.Type)
		stripes := make([]ChunkStripe, len(c.Stripes))
		for j, st := range c.Stripes {
			stripes[j] = ChunkStripe{DevID: st.DevID, Offset: st.Offset}
		}
		chunkInfos[i] = ChunkInfo{
			Logical: c.Logical,
			Length:  c.Length,
			Type:    kt,
			Profile: pf,
			Stripes: stripes,
		}
	}

	bgs, _ := fs.BlockGroups()
	bgInfos := make([]BlockGroupInfo, len(bgs))
	for i, bg := range bgs {
		kt, pf := splitChunkTypeAndProfile(bg.Flags)
		bgInfos[i] = BlockGroupInfo{
			Start:   bg.Start,
			Length:  bg.Length,
			Used:    bg.Used,
			Kind:    kt,
			Profile: pf,
		}
	}

	subvolInfos := buildSubvolInfoList(fs, defID)
	quotaInfo := buildQuotaInfo(fs, subvolInfos)

	writeJSON(w, http.StatusOK, VolumeInspect{
		Superblock: SuperblockInfo{
			Label:         sb.LabelString(),
			FSID:          btrfs.FormatUUID(sb.FSID),
			Generation:    sb.Generation,
			CsumType:      btrfs.CsumTypeName(sb.CsumType),
			SectorSize:    sb.SectorSize,
			NodeSize:      sb.NodeSize,
			TotalBytes:    sb.TotalBytes,
			BytesUsed:     sb.BytesUsed,
			NumDevices:    sb.NumDevices,
			IncompatFlags: fmt.Sprintf("0x%x", sb.IncompatFlags),
			CompatROFlags: fmt.Sprintf("0x%x", sb.CompatROFlags),
			Features:      featureNamesFromSB(sb),
		},
		Devices:         devInfos,
		Chunks:          chunkInfos,
		BlockGroups:     bgInfos,
		Subvols:         subvolInfos,
		DefaultSubvolID: defID,
		Quota:           &quotaInfo,
	})
}

func buildSubvolInfoList(fs *btrfs.FS, defID uint64) []SubvolumeInfo {
	svs, _ := fs.ListSubvolumes()
	out := make([]SubvolumeInfo, 0, len(svs)+1)
	out = append(out, SubvolumeInfo{
		ID:         btrfs.FSTreeObjectID,
		ParentID:   0,
		Path:       "/",
		Generation: fs.Superblock().Generation,
		ReadOnly:   false,
		UUID:       btrfs.FormatUUID(fs.Superblock().FSID),
		IsDefault:  defID == btrfs.FSTreeObjectID,
	})
	for _, sv := range svs {
		p := "/" + strings.TrimPrefix(sv.Path, "/")
		out = append(out, SubvolumeInfo{
			ID:         sv.ID,
			ParentID:   sv.ParentID,
			Path:       p,
			Generation: sv.Generation,
			ReadOnly:   sv.ReadOnly,
			UUID:       btrfs.FormatUUID(sv.UUID),
			IsDefault:  sv.ID == defID,
		})
	}
	return out
}

func buildQuotaInfo(fs *btrfs.FS, subvols []SubvolumeInfo) QuotaInfo {
	rep, err := fs.QuotaShow()
	if err != nil {
		return QuotaInfo{Enabled: false, Mode: "disabled", Groups: []QuotaGroup{}}
	}
	mode := "disabled"
	if rep.Enabled {
		if rep.SimpleMode {
			mode = "simple"
		} else {
			mode = "full"
		}
	}
	pathByID := map[uint64]string{btrfs.FSTreeObjectID: "<toplevel>"}
	for _, sv := range subvols {
		if sv.ID != btrfs.FSTreeObjectID {
			pathByID[sv.ID] = strings.TrimPrefix(sv.Path, "/")
		}
	}
	groups := make([]QuotaGroup, 0, len(rep.Groups))
	for _, g := range rep.Groups {
		subID := g.QgroupID & ((1 << 48) - 1)
		groups = append(groups, QuotaGroup{
			QgroupID:      btrfs.FormatQgroupID(g.QgroupID),
			Referenced:    g.Info.Referenced,
			Exclusive:     g.Info.Exclusive,
			MaxReferenced: g.Limit.MaxReferenced,
			MaxExclusive:  g.Limit.MaxExclusive,
			Path:          pathByID[subID],
		})
	}
	return QuotaInfo{
		Enabled: rep.Enabled,
		Mode:    mode,
		Groups:  groups,
	}
}

// --- Mounts ---

func (s *Server) handleListMounts(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{"mounts": s.mounts.List()})
}

func (s *Server) handleCreateMount(w http.ResponseWriter, r *http.Request) {
	var req MountRequest
	if err := decodeJSON(r, &req); err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_JSON", err.Error())
		return
	}
	if req.VolumeID != "" && len(req.Devices) == 0 {
		rec, ok := s.store.GetVolume(req.VolumeID)
		if !ok {
			writeAPIError(w, http.StatusNotFound, "VOLUME_NOT_FOUND", fmt.Sprintf("volume %q not found", req.VolumeID))
			return
		}
		req.Devices = rec.Devices
	}
	if len(req.Devices) == 0 {
		writeAPIError(w, http.StatusBadRequest, "INVALID_DEVICES", "volumeId or devices is required")
		return
	}
	if req.Engine == "" {
		req.Engine = "go"
	}
	eng, ok := s.findEngineBinary(req.Engine)
	if !ok || eng.Path == "" {
		writeAPIError(w, http.StatusBadRequest, "ENGINE_NOT_AVAILABLE", fmt.Sprintf("engine %q binary not found", req.Engine))
		return
	}
	req.Engine = eng.Name

	start := time.Now()
	jobID := s.store.StartJob("mount", req.VolumeID, req.Engine, fmt.Sprintf("Mount %s at %s", req.VolumeID, req.MountPoint))
	info, err := s.mounts.Start(eng.Path, req)
	if err != nil {
		s.store.FinishJob(jobID, false, time.Since(start), "mount failed", err.Error())
		var ce *MountConflictError
		if errors.As(err, &ce) && ce.Conflict != nil {
			if ce.Conflict.IsMount {
				writeMountConflict(w, req.VolumeID, ce.Conflict.MountID, "", "", ce.Conflict.CanUnmount)
				return
			}
			writeAPIError(w, http.StatusConflict, "VOLUME_BUSY", ce.Error())
			return
		}
		writeAPIError(w, http.StatusInternalServerError, "MOUNT_FAILED", err.Error())
		return
	}
	s.store.FinishJob(jobID, true, time.Since(start), fmt.Sprintf("Mounted at %s (pid=%d)", info.MountPoint, info.PID), "")
	writeJSON(w, http.StatusCreated, map[string]any{"mount": info})
}

func (s *Server) handleDeleteMount(w http.ResponseWriter, r *http.Request) {
	mountID := r.PathValue("id")
	start := time.Now()
	jobID := s.store.StartJob("unmount", "", "go", fmt.Sprintf("Unmount %s", mountID))
	if err := s.mounts.Stop(mountID); err != nil {
		s.store.FinishJob(jobID, false, time.Since(start), "unmount failed", err.Error())
		var nf *MountNotFoundError
		if errors.As(err, &nf) {
			writeAPIError(w, http.StatusNotFound, "MOUNT_NOT_FOUND", err.Error())
			return
		}
		writeAPIError(w, http.StatusInternalServerError, "UNMOUNT_FAILED", err.Error())
		return
	}
	s.store.FinishJob(jobID, true, time.Since(start), fmt.Sprintf("Unmounted %s", mountID), "")
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

// --- Subvolumes & Snapshots ---

func (s *Server) handleListSubvols(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	fs, devs, err := openFSForDevices(vol.Devices, true)
	if err != nil {
		writeAPIError(w, http.StatusInternalServerError, "OPEN_VOLUME_FAILED", err.Error())
		return
	}
	defer closeFSAndDevs(fs, devs)

	defID := fs.DefaultSubvolID()
	writeJSON(w, http.StatusOK, map[string]any{
		"defaultSubvolId": defID,
		"subvols":         buildSubvolInfoList(fs, defID),
	})
}

func (s *Server) handleCreateSubvol(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	if !s.requireNotMounted(w, vol) {
		return
	}
	var req struct {
		Path   string `json:"path"`
		Engine string `json:"engine"`
	}
	if err := decodeJSON(r, &req); err != nil || strings.TrimSpace(req.Path) == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "path is required")
		return
	}

	s.execVolumeOp(w, vol, req.Engine, "subvol.create", fmt.Sprintf("Create subvolume %s", req.Path),
		func(fs *btrfs.FS) (string, any, error) {
			id, err := fs.SubvolCreate(req.Path)
			if err != nil {
				return "", nil, err
			}
			out := fmt.Sprintf("Created subvolume id=%d path=%s", id, req.Path)
			return out, map[string]any{"ok": true, "id": id, "path": req.Path, "output": out}, nil
		},
		[]string{"subvol", "create", strings.Join(vol.Devices, ","), req.Path},
	)
}

func (s *Server) handleCreateSnapshot(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	if !s.requireNotMounted(w, vol) {
		return
	}
	var req struct {
		SrcPath  string `json:"srcPath"`
		DstPath  string `json:"dstPath"`
		ReadOnly bool   `json:"readOnly"`
		Engine   string `json:"engine"`
	}
	if err := decodeJSON(r, &req); err != nil || req.SrcPath == "" || req.DstPath == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "srcPath and dstPath are required")
		return
	}

	cliArgs := []string{"subvol", "snapshot"}
	if req.ReadOnly {
		cliArgs = append(cliArgs, "-r")
	}
	cliArgs = append(cliArgs, strings.Join(vol.Devices, ","), req.SrcPath, req.DstPath)

	s.execVolumeOp(w, vol, req.Engine, "subvol.snapshot", fmt.Sprintf("Snapshot %s -> %s (ro=%v)", req.SrcPath, req.DstPath, req.ReadOnly),
		func(fs *btrfs.FS) (string, any, error) {
			id, err := fs.SubvolSnapshot(req.SrcPath, req.DstPath, req.ReadOnly)
			if err != nil {
				return "", nil, err
			}
			out := fmt.Sprintf("Created snapshot id=%d path=%s ro=%v", id, req.DstPath, req.ReadOnly)
			return out, map[string]any{"ok": true, "id": id, "dstPath": req.DstPath, "readOnly": req.ReadOnly, "output": out}, nil
		},
		cliArgs,
	)
}

func (s *Server) handleSetSubvolRO(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	if !s.requireNotMounted(w, vol) {
		return
	}
	var req struct {
		Path     string `json:"path"`
		ReadOnly bool   `json:"readOnly"`
		Engine   string `json:"engine"`
	}
	if err := decodeJSON(r, &req); err != nil || req.Path == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "path is required")
		return
	}
	s.execVolumeOp(w, vol, req.Engine, "subvol.set-ro", fmt.Sprintf("Set %s ro=%v", req.Path, req.ReadOnly),
		func(fs *btrfs.FS) (string, any, error) {
			if err := fs.SubvolSetRO(req.Path, req.ReadOnly); err != nil {
				return "", nil, err
			}
			return "OK", map[string]any{"ok": true}, nil
		},
		[]string{"subvol", "set-ro", strings.Join(vol.Devices, ","), req.Path, strconv.FormatBool(req.ReadOnly)},
	)
}

func (s *Server) handleSetDefaultSubvol(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	if !s.requireNotMounted(w, vol) {
		return
	}
	var req struct {
		Target string `json:"target"`
		Engine string `json:"engine"`
	}
	if err := decodeJSON(r, &req); err != nil || strings.TrimSpace(req.Target) == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "target is required")
		return
	}
	s.execVolumeOp(w, vol, req.Engine, "subvol.set-default", fmt.Sprintf("Set default subvol -> %s", req.Target),
		func(fs *btrfs.FS) (string, any, error) {
			id, err := fs.SetDefaultSubvol(req.Target)
			if err != nil {
				return "", nil, err
			}
			out := fmt.Sprintf("Default subvolume set to ID %d", id)
			return out, map[string]any{"ok": true, "defaultSubvolId": id, "output": out}, nil
		},
		[]string{"subvol", "set-default", strings.Join(vol.Devices, ","), req.Target},
	)
}

func (s *Server) handleDeleteSubvol(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	if !s.requireNotMounted(w, vol) {
		return
	}
	var req struct {
		Path   string `json:"path"`
		Engine string `json:"engine"`
	}
	_ = decodeJSON(r, &req)
	if req.Path == "" {
		req.Path = r.URL.Query().Get("path")
	}
	if req.Engine == "" {
		req.Engine = r.URL.Query().Get("engine")
	}
	if req.Path == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "path is required")
		return
	}
	s.execVolumeOp(w, vol, req.Engine, "subvol.delete", fmt.Sprintf("Delete subvolume %s", req.Path),
		func(fs *btrfs.FS) (string, any, error) {
			if err := fs.SubvolDelete(req.Path); err != nil {
				return "", nil, err
			}
			return "OK", map[string]any{"ok": true}, nil
		},
		[]string{"subvol", "delete", strings.Join(vol.Devices, ","), req.Path},
	)
}

// --- Maintenance Ops ---

func effectiveMountControlPipe(m *MountInfo) string {
	if m == nil {
		return ""
	}
	if p := strings.TrimSpace(m.ControlPipe); p != "" {
		return p
	}
	if mp := strings.TrimSpace(m.MountPoint); mp != "" {
		return winfsp.DefaultControlPipeName(mp)
	}
	return ""
}

func writeMaintenancePipeError(w http.ResponseWriter, err error) {
	var pe *winfsp.MaintenancePipeError
	if errors.As(err, &pe) {
		switch pe.Code {
		case "BUSY":
			writeAPIError(w, http.StatusConflict, "MAINTENANCE_BUSY", pe.Message)
		case "READ_ONLY":
			writeAPIError(w, http.StatusConflict, "VOLUME_READ_ONLY", pe.Message)
		case "NOT_RUNNING":
			writeAPIError(w, http.StatusConflict, "MAINTENANCE_NOT_RUNNING", pe.Message)
		case "INVALID":
			writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", pe.Message)
		default:
			writeAPIError(w, http.StatusInternalServerError, "ONLINE_MAINTENANCE_FAILED", pe.Message)
		}
		return
	}
	writeAPIError(w, http.StatusBadGateway, "CONTROL_PIPE_UNAVAILABLE", err.Error())
}

func (s *Server) runOnlineMaintenanceOp(
	w http.ResponseWriter,
	vol VolumeRecord,
	activeMount *MountInfo,
	action string,
	desc string,
	req btrfs.MaintenanceStartRequest,
	asyncMode bool,
) {
	if activeMount.Status == "stopping" {
		writeMountConflict(w, vol.Name, activeMount.ID, activeMount.MountPoint, activeMount.Engine, false)
		return
	}
	isWriteOp := (req.Type == btrfs.MaintTypeScrub && req.Repair) || req.Type == btrfs.MaintTypeBalance || req.Type == btrfs.MaintTypeDiscard
	if isWriteOp && activeMount.ReadOnly {
		writeAPIError(w, http.StatusConflict, "VOLUME_READ_ONLY", fmt.Sprintf("volume %q is mounted read-only at %s; cannot execute online %s", vol.Name, activeMount.MountPoint, action))
		return
	}
	pipeName := effectiveMountControlPipe(activeMount)
	if pipeName == "" {
		writeAPIError(w, http.StatusBadGateway, "CONTROL_PIPE_UNAVAILABLE", fmt.Sprintf("active mount %s has no control pipe configured", activeMount.ID))
		return
	}

	eng := activeMount.Engine
	if eng == "" {
		eng = "go"
	}
	start := time.Now()
	jobID := s.store.StartJob(action, vol.ID, eng, desc+" (online)")

	if asyncMode {
		st, err := winfsp.SendMaintenanceStart(pipeName, req, 10*time.Second)
		dur := time.Since(start)
		if err != nil {
			s.store.FinishJob(jobID, false, dur, action+" failed", err.Error())
			writeMaintenancePipeError(w, err)
			return
		}
		out := winfsp.FormatMaintenanceStatusLine(st)
		s.store.FinishJob(jobID, true, dur, action+" started", out)
		writeJSON(w, http.StatusOK, OpResult{
			OK:          true,
			Output:      out,
			DurationMs:  dur.Milliseconds(),
			Online:      true,
			Maintenance: &st,
		})
		return
	}

	st, err := winfsp.RunMaintenanceViaPipe(pipeName, req, 10*time.Minute)
	dur := time.Since(start)
	if err != nil {
		s.store.FinishJob(jobID, false, dur, action+" failed", err.Error())
		writeMaintenancePipeError(w, err)
		return
	}

	out := st.Summary
	if out == "" {
		out = winfsp.FormatMaintenanceStatusLine(st)
	}
	if st.Error != "" && !strings.Contains(out, st.Error) {
		out = out + "\nerror: " + st.Error
	}
	okRes := st.State == btrfs.MaintStateCompleted
	if okRes && req.Type == btrfs.MaintTypeScrub && st.Scrub != nil {
		if req.Repair {
			okRes = st.Scrub.Unrepairable == 0
		} else {
			okRes = st.Scrub.MetadataErrors+st.Scrub.DataErrors+st.Scrub.Unrepairable == 0
		}
	}
	s.store.FinishJob(jobID, okRes, dur, out, out)
	writeJSON(w, http.StatusOK, OpResult{
		OK:          okRes,
		Output:      out,
		DurationMs:  dur.Milliseconds(),
		Online:      true,
		Maintenance: &st,
	})
}

func (s *Server) handleOpMaintenanceStatus(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	filterType := strings.TrimSpace(r.URL.Query().Get("type"))
	activeMount, mounted := s.mounts.ActiveForVolume(vol.ID, vol.Devices)
	if !mounted {
		writeJSON(w, http.StatusOK, btrfs.MaintenanceStatus{
			Type:   filterType,
			State:  btrfs.MaintStateIdle,
			Online: false,
		})
		return
	}
	pipeName := effectiveMountControlPipe(activeMount)
	if pipeName == "" {
		writeJSON(w, http.StatusOK, btrfs.MaintenanceStatus{
			Type:     filterType,
			State:    btrfs.MaintStateIdle,
			Online:   true,
			ReadOnly: activeMount.ReadOnly,
		})
		return
	}
	st, err := winfsp.SendMaintenanceStatus(pipeName, filterType, 3*time.Second)
	if err != nil {
		// Return idle snapshot rather than failing UI polling when a mount lacks a live pipe.
		writeJSON(w, http.StatusOK, btrfs.MaintenanceStatus{
			Type:     filterType,
			State:    btrfs.MaintStateIdle,
			Online:   true,
			ReadOnly: activeMount.ReadOnly,
			Error:    err.Error(),
		})
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) handleOpMaintenanceCancel(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	var req struct {
		Type string `json:"type"`
	}
	if err := decodeOptionalJSONStrict(r, &req); err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "invalid JSON body: "+err.Error())
		return
	}
	activeMount, mounted := s.mounts.ActiveForVolume(vol.ID, vol.Devices)
	if !mounted {
		writeAPIError(w, http.StatusConflict, "NOT_MOUNTED", "volume is not currently mounted")
		return
	}
	pipeName := effectiveMountControlPipe(activeMount)
	if pipeName == "" {
		writeAPIError(w, http.StatusBadGateway, "CONTROL_PIPE_UNAVAILABLE", "active mount has no control pipe")
		return
	}
	st, err := winfsp.SendMaintenanceCancel(pipeName, req.Type, 5*time.Second)
	if err != nil {
		writeMaintenancePipeError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) handleOpScrub(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	var req struct {
		Repair bool   `json:"repair"`
		Async  bool   `json:"async"`
		Engine string `json:"engine"`
	}
	if err := decodeOptionalJSONStrict(r, &req); err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "invalid JSON body: "+err.Error())
		return
	}

	// Route directly to the active mount's control pipe when mounted (online scrub / scrub -repair).
	if activeMount, mounted := s.mounts.ActiveForVolume(vol.ID, vol.Devices); mounted {
		action := "scrub"
		if req.Repair {
			action = "scrub.repair"
		}
		s.runOnlineMaintenanceOp(w, vol, activeMount, action,
			fmt.Sprintf("Scrub volume %s (repair=%v)", vol.Name, req.Repair),
			btrfs.MaintenanceStartRequest{Type: btrfs.MaintTypeScrub, Repair: req.Repair},
			req.Async,
		)
		return
	}

	if req.Repair {
		release, ok := s.acquireVolumeWriteLease(w, vol, "scrub.repair")
		if !ok {
			return
		}
		defer release()
	}

	engine := normEngine(req.Engine)
	var extBin string
	if engine != "go" {
		eng, avail := s.findEngineBinary(engine)
		if !avail || eng.Path == "" {
			writeAPIError(w, http.StatusBadRequest, "ENGINE_NOT_AVAILABLE", fmt.Sprintf("requested engine %q is not available", engine))
			return
		}
		extBin = eng.Path
	}
	start := time.Now()
	action := "scrub"
	if req.Repair {
		action = "scrub.repair"
	}
	jobID := s.store.StartJob(action, vol.ID, engine, fmt.Sprintf("Scrub volume %s (repair=%v)", vol.Name, req.Repair))

	if extBin != "" {
		args := []string{"scrub"}
		if req.Repair {
			args = append(args, "-repair")
		}
		args = append(args, strings.Join(vol.Devices, ","))
		out, err := runExternalCLI(extBin, args...)
		dur := time.Since(start)
		s.store.FinishJob(jobID, err == nil, dur, action, out)
		writeJSON(w, http.StatusOK, OpResult{OK: err == nil, Output: out, DurationMs: dur.Milliseconds()})
		return
	}

	devs, err := btrfs.OpenDevices(strings.Join(vol.Devices, ","), "", !req.Repair)
	if err != nil {
		s.store.FinishJob(jobID, false, time.Since(start), "open failed", err.Error())
		writeAPIError(w, http.StatusInternalServerError, "OPEN_VOLUME_FAILED", err.Error())
		return
	}
	fs, err := btrfs.OpenMultiWithOptions(devs, btrfs.OpenOptions{SuppressSelfHeal: true})
	if err != nil {
		for _, d := range devs {
			_ = d.Close()
		}
		s.store.FinishJob(jobID, false, time.Since(start), "open failed", err.Error())
		writeAPIError(w, http.StatusInternalServerError, "OPEN_VOLUME_FAILED", err.Error())
		return
	}
	rep, scrubErr := fs.Scrub(req.Repair)
	_ = closeFSAndDevs(fs, devs)
	dur := time.Since(start)
	if scrubErr != nil {
		s.store.FinishJob(jobID, false, dur, "scrub error", scrubErr.Error())
		writeAPIError(w, http.StatusInternalServerError, "SCRUB_FAILED", scrubErr.Error())
		return
	}
	out := fmt.Sprintf("scrub: tree_blocks=%d tree_copies=%d tree_errors=%d tree_repaired=%d data_extents=%d data_sectors=%d data_errors=%d data_repaired=%d unrepairable=%d",
		rep.TreeBlocksScanned, rep.TreeCopiesChecked, rep.TreeErrorsFound, rep.TreeErrorsRepaired,
		rep.DataExtentsScanned, rep.DataSectorsChecked, rep.DataErrorsFound, rep.DataErrorsRepaired,
		rep.TotalUnrepairable())
	okRes := (req.Repair && rep.TotalUnrepairable() == 0) || (!req.Repair && rep.TotalErrors() == 0)
	s.store.FinishJob(jobID, okRes, dur, out, out)
	writeJSON(w, http.StatusOK, OpResult{OK: okRes, Output: out, DurationMs: dur.Milliseconds()})
}

func (s *Server) handleOpBalance(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	var req struct {
		DConvert string `json:"dconvert"`
		MConvert string `json:"mconvert"`
		DUsage   *int   `json:"dusage"`
		Async    bool   `json:"async"`
		Engine   string `json:"engine"`
	}
	if err := decodeOptionalJSONStrict(r, &req); err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "invalid JSON body: "+err.Error())
		return
	}

	var opts btrfs.BalanceOptions
	cliArgs := []string{"balance"}
	if req.DConvert != "" {
		p, err := btrfs.ParseBlockGroupProfile(req.DConvert)
		if err != nil {
			writeAPIError(w, http.StatusBadRequest, "INVALID_PROFILE", err.Error())
			return
		}
		opts.HasDataConvert = true
		opts.DataProfile = p
		cliArgs = append(cliArgs, "-dconvert", req.DConvert)
	}
	if req.MConvert != "" {
		p, err := btrfs.ParseBlockGroupProfile(req.MConvert)
		if err != nil {
			writeAPIError(w, http.StatusBadRequest, "INVALID_PROFILE", err.Error())
			return
		}
		opts.HasMetaConvert = true
		opts.MetaProfile = p
		cliArgs = append(cliArgs, "-mconvert", req.MConvert)
	}
	if req.DUsage != nil {
		if *req.DUsage < 0 || *req.DUsage > 100 {
			writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", fmt.Sprintf("invalid dusage %d (must be 0..100)", *req.DUsage))
			return
		}
		opts.HasDataUsage = true
		opts.DataUsageMax = *req.DUsage
		cliArgs = append(cliArgs, "-dusage", strconv.Itoa(*req.DUsage))
	}

	// Route directly to the active mount's control pipe when mounted (online balance).
	if activeMount, mounted := s.mounts.ActiveForVolume(vol.ID, vol.Devices); mounted {
		s.runOnlineMaintenanceOp(w, vol, activeMount, "balance",
			fmt.Sprintf("Balance %s (d=%s m=%s)", vol.Name, req.DConvert, req.MConvert),
			btrfs.MaintenanceStartRequest{
				Type:     btrfs.MaintTypeBalance,
				DConvert: req.DConvert,
				MConvert: req.MConvert,
				DUsage:   req.DUsage,
			},
			req.Async,
		)
		return
	}

	cliArgs = append(cliArgs, strings.Join(vol.Devices, ","))

	s.execVolumeOpResult(w, vol, req.Engine, "balance",
		fmt.Sprintf("Balance %s (d=%s m=%s)", vol.Name, req.DConvert, req.MConvert),
		func(fs *btrfs.FS) (string, error) {
			rep, err := fs.Balance(opts)
			if err != nil {
				return "", err
			}
			return fmt.Sprintf("balance: data_chunks=%d meta_chunks=%d extents_moved=%d chunks_removed=%d",
				rep.DataChunksRelocated, rep.MetaChunksRelocated, rep.ExtentsMoved, rep.ChunksRemoved), nil
		},
		cliArgs,
	)
}

func (s *Server) handleOpDiscard(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	var req struct {
		Async  bool   `json:"async"`
		Engine string `json:"engine"`
	}
	if err := decodeOptionalJSONStrict(r, &req); err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "invalid JSON body: "+err.Error())
		return
	}

	// Route directly to the active mount's control pipe when mounted (online discard).
	if activeMount, mounted := s.mounts.ActiveForVolume(vol.ID, vol.Devices); mounted {
		s.runOnlineMaintenanceOp(w, vol, activeMount, "discard",
			fmt.Sprintf("Discard free space on %s", vol.Name),
			btrfs.MaintenanceStartRequest{Type: btrfs.MaintTypeDiscard},
			req.Async,
		)
		return
	}

	s.execVolumeOpResult(w, vol, req.Engine, "discard", fmt.Sprintf("Discard free space on %s", vol.Name),
		func(fs *btrfs.FS) (string, error) {
			rep, err := fs.Discard()
			if err != nil {
				return "", err
			}
			return fmt.Sprintf("discard: devices=%d ranges=%d bytes=%d", rep.DevicesProcessed, rep.RangesDiscarded, rep.BytesDiscarded), nil
		},
		[]string{"discard", strings.Join(vol.Devices, ",")},
	)
}

func (s *Server) handleOpVerify(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	var req struct {
		Engine string `json:"engine"`
	}
	if err := decodeOptionalJSONStrict(r, &req); err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "invalid JSON body: "+err.Error())
		return
	}
	engine := normEngine(req.Engine)
	var extBin string
	if engine != "go" {
		eng, avail := s.findEngineBinary(engine)
		if !avail || eng.Path == "" {
			writeAPIError(w, http.StatusBadRequest, "ENGINE_NOT_AVAILABLE", fmt.Sprintf("requested engine %q is not available", engine))
			return
		}
		extBin = eng.Path
	}
	start := time.Now()
	jobID := s.store.StartJob("verify", vol.ID, engine, fmt.Sprintf("Verify %s", vol.Name))

	if extBin != "" {
		out, err := runExternalCLI(extBin, "verify", strings.Join(vol.Devices, ","))
		dur := time.Since(start)
		s.store.FinishJob(jobID, err == nil, dur, "verify", out)
		writeJSON(w, http.StatusOK, OpResult{OK: err == nil, Output: out, DurationMs: dur.Milliseconds()})
		return
	}

	fs, devs, err := openFSForDevices(vol.Devices, true)
	if err != nil {
		s.store.FinishJob(jobID, false, time.Since(start), "open failed", err.Error())
		writeAPIError(w, http.StatusInternalServerError, "OPEN_VOLUME_FAILED", err.Error())
		return
	}
	rep, verr := fs.Verify()
	_ = closeFSAndDevs(fs, devs)
	dur := time.Since(start)
	if verr != nil {
		s.store.FinishJob(jobID, false, dur, "verify failed", verr.Error())
		writeJSON(w, http.StatusOK, OpResult{OK: false, Output: verr.Error(), DurationMs: dur.Milliseconds()})
		return
	}
	out := fmt.Sprintf("OK: roots=%d tree_blocks=%d files=%d data_sectors=%d",
		rep.RootsChecked, rep.TreeBlocksChecked, rep.FilesChecked, rep.DataSectorsChecked)
	s.store.FinishJob(jobID, true, dur, out, out)
	writeJSON(w, http.StatusOK, OpResult{OK: true, Output: out, DurationMs: dur.Milliseconds()})
}

func (s *Server) handleProbeVolume(w http.ResponseWriter, r *http.Request) {
	var req ProbeVolumeRequest
	if err := decodeJSON(r, &req); err != nil || strings.TrimSpace(req.Path) == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "path is required")
		return
	}
	dev, err := btrfs.OpenRawBlockDevice(strings.TrimSpace(req.Path), true)
	if err != nil {
		writeAPIError(w, http.StatusBadRequest, "PROBE_OPEN_FAILED", err.Error())
		return
	}
	defer dev.Close()

	pt, err := blockdev.ScanPartitions(dev)
	if err != nil {
		writeAPIError(w, http.StatusInternalServerError, "PROBE_SCAN_FAILED", err.Error())
		return
	}
	parts := make([]ProbePartitionInfo, 0, len(pt.Partitions))
	for _, p := range pt.Partitions {
		parts = append(parts, ProbePartitionInfo{
			Index:       p.Index,
			StartOffset: p.StartOffset,
			Length:      p.Length,
			IsBtrfs:     p.IsBtrfs,
			Name:        p.Name,
			Label:       p.Label,
			FSID:        p.FSID,
		})
	}
	writeJSON(w, http.StatusOK, ProbeVolumeResponse{
		Scheme:     pt.Scheme,
		Partitions: parts,
	})
}

func (s *Server) handleOpCheck(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	var req struct {
		Repair bool   `json:"repair"`
		Data   bool   `json:"data"`
		Engine string `json:"engine"`
	}
	// WEB-CHECK-BODY: strictly validate JSON before opening disk or starting a job;
	// reject malformed/wrong-type JSON so partial repair flags never touch disk!
	if err := decodeOptionalJSONStrict(r, &req); err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "invalid JSON body: "+err.Error())
		return
	}
	if req.Repair {
		release, ok := s.acquireVolumeWriteLease(w, vol, "check.repair")
		if !ok {
			return
		}
		defer release()
	}

	engine := normEngine(req.Engine)
	var extBin string
	if engine != "go" {
		eng, avail := s.findEngineBinary(engine)
		if !avail || eng.Path == "" {
			writeAPIError(w, http.StatusBadRequest, "ENGINE_NOT_AVAILABLE", fmt.Sprintf("requested engine %q is not available", engine))
			return
		}
		extBin = eng.Path
	}

	start := time.Now()
	jobID := s.store.StartJob("check", vol.ID, engine, fmt.Sprintf("Check %s (repair=%v data=%v)", vol.Name, req.Repair, req.Data))

	if extBin != "" {
		cliArgs := []string{"check"}
		if req.Repair {
			cliArgs = append(cliArgs, "-repair")
		}
		if req.Data {
			cliArgs = append(cliArgs, "-data")
		}
		cliArgs = append(cliArgs, strings.Join(vol.Devices, ","))
		out, err := runExternalCLI(extBin, cliArgs...)
		dur := time.Since(start)
		s.store.FinishJob(jobID, err == nil, dur, "check", out)
		writeJSON(w, http.StatusOK, OpResult{OK: err == nil, Output: out, DurationMs: dur.Milliseconds()})
		return
	}

	devs, err := btrfs.OpenDevicesFull(strings.Join(vol.Devices, ","), "", !req.Repair, vhdx.OpenOptions{}, 0)
	if err != nil {
		s.store.FinishJob(jobID, false, time.Since(start), "open failed", err.Error())
		writeAPIError(w, http.StatusInternalServerError, "OPEN_VOLUME_FAILED", err.Error())
		return
	}
	fs, err := btrfs.OpenMultiWithOptions(devs, btrfs.OpenOptions{SuppressSelfHeal: true})
	if err != nil {
		for _, d := range devs {
			_ = d.Close()
		}
		s.store.FinishJob(jobID, false, time.Since(start), "open failed", err.Error())
		writeAPIError(w, http.StatusInternalServerError, "OPEN_VOLUME_FAILED", err.Error())
		return
	}
	rep, cerr := fs.Check(btrfs.CheckOptions{Repair: req.Repair, CheckData: req.Data})
	_ = closeFSAndDevs(fs, devs)
	dur := time.Since(start)
	if cerr != nil {
		s.store.FinishJob(jobID, false, dur, "check failed", cerr.Error())
		writeJSON(w, http.StatusOK, OpResult{OK: false, Output: cerr.Error(), DurationMs: dur.Milliseconds()})
		return
	}
	var sb strings.Builder
	for _, iss := range rep.Issues {
		st := "UNREPAIRED"
		if iss.Repaired {
			st = "REPAIRED"
		}
		fmt.Fprintf(&sb, "[%s] (%s) %s\n", st, iss.Category, iss.Message)
	}
	fmt.Fprintf(&sb, "check: errors=%d repaired=%d remaining=%d", rep.Errors, rep.Repaired, rep.Remaining)
	out := sb.String()
	okCheck := rep.Remaining == 0
	s.store.FinishJob(jobID, okCheck, dur, out, out)
	writeJSON(w, http.StatusOK, OpResult{OK: okCheck, Output: out, DurationMs: dur.Milliseconds()})
}

// --- Quota ---

func (s *Server) handleGetQuota(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	fs, devs, err := openFSForDevices(vol.Devices, true)
	if err != nil {
		writeAPIError(w, http.StatusInternalServerError, "OPEN_VOLUME_FAILED", err.Error())
		return
	}
	defer closeFSAndDevs(fs, devs)

	subvols := buildSubvolInfoList(fs, fs.DefaultSubvolID())
	writeJSON(w, http.StatusOK, buildQuotaInfo(fs, subvols))
}

func (s *Server) handleEnableQuota(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	if !s.requireNotMounted(w, vol) {
		return
	}
	var req struct {
		Simple bool   `json:"simple"`
		Engine string `json:"engine"`
	}
	req.Simple = true
	_ = decodeJSON(r, &req)
	cliArgs := []string{"quota", "enable"}
	if req.Simple {
		cliArgs = append(cliArgs, "-simple")
	}
	cliArgs = append(cliArgs, strings.Join(vol.Devices, ","))

	s.execVolumeOpResult(w, vol, req.Engine, "quota.enable", fmt.Sprintf("Enable quota (simple=%v)", req.Simple),
		func(fs *btrfs.FS) (string, error) {
			if err := fs.QuotaEnable(req.Simple); err != nil {
				return "", err
			}
			return fmt.Sprintf("Quota enabled (simple=%v)", req.Simple), nil
		},
		cliArgs,
	)
}

func (s *Server) handleSetQuotaLimit(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	if !s.requireNotMounted(w, vol) {
		return
	}
	var req struct {
		SubvolPath    string  `json:"subvolPath"`
		MaxReferenced uint64  `json:"maxReferenced"`
		MaxExclusive  *uint64 `json:"maxExclusive"`
		Engine        string  `json:"engine"`
	}
	if err := decodeJSON(r, &req); err != nil || req.SubvolPath == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "subvolPath is required")
		return
	}
	hasExcl := req.MaxExclusive != nil
	var maxExcl uint64
	if hasExcl {
		maxExcl = *req.MaxExclusive
	}
	cliArgs := []string{"quota", "limit", strings.Join(vol.Devices, ","), req.SubvolPath, strconv.FormatUint(req.MaxReferenced, 10)}
	if hasExcl {
		cliArgs = append(cliArgs, strconv.FormatUint(maxExcl, 10))
	}
	s.execVolumeOpResult(w, vol, req.Engine, "quota.limit", fmt.Sprintf("Set quota limit on %s", req.SubvolPath),
		func(fs *btrfs.FS) (string, error) {
			qid, err := fs.QuotaSetLimit(req.SubvolPath, req.MaxReferenced, hasExcl, maxExcl)
			if err != nil {
				return "", err
			}
			return fmt.Sprintf("Quota limit set on %s max_referenced=%d max_exclusive=%d",
				btrfs.FormatQgroupID(qid), req.MaxReferenced, maxExcl), nil
		},
		cliArgs,
	)
}

// --- Files, Xattrs, Chattr, Reflink, Verity ---

func parseSubvolQuery(fs *btrfs.FS, q string) uint64 {
	q = strings.TrimSpace(q)
	if q == "" {
		return fs.DefaultSubvolID()
	}
	if id, err := strconv.ParseUint(q, 10, 64); err == nil && id != 0 {
		return id
	}
	return fs.DefaultSubvolID()
}

func formatInodeFlags(flags uint64) string {
	var parts []string
	if flags&btrfs.InodeNoDataCow != 0 {
		parts = append(parts, "NOCOW")
	}
	if flags&btrfs.InodeNoDataSum != 0 {
		parts = append(parts, "NODATASUM")
	}
	if flags&btrfs.InodeNoCompress != 0 {
		parts = append(parts, "NOCOMPRESS")
	}
	if flags&btrfs.InodeROVerity != 0 {
		parts = append(parts, "VERITY")
	}
	return strings.Join(parts, ",")
}

// resolveSubvolStrict enforces web-subvol-sink: parses explicit subvol/subvolId (numeric ID or path)
// and returns a 400-mappable error on invalid values instead of silently falling back to defaultSubvol.
func resolveSubvolStrict(fs *btrfs.FS, raw string) (uint64, error) {
	q := strings.TrimSpace(raw)
	if q == "" {
		return fs.DefaultSubvolID(), nil
	}
	return fs.ResolveSubvolSpec(q)
}

func extractQuerySubvol(r *http.Request) (string, error) {
	sv := strings.TrimSpace(r.URL.Query().Get("subvol"))
	svID := strings.TrimSpace(r.URL.Query().Get("subvolId"))
	if sv != "" && svID != "" && sv != svID {
		return "", fmt.Errorf("conflicting subvol (%q) and subvolId (%q) parameters", sv, svID)
	}
	if sv != "" {
		return sv, nil
	}
	return svID, nil
}

func mergeSubvolSpec(r *http.Request, bodySubvol string, bodySubvolID *uint64) (string, error) {
	qSpec, err := extractQuerySubvol(r)
	if err != nil {
		return "", err
	}
	bSpec := strings.TrimSpace(bodySubvol)
	if bodySubvolID != nil {
		idStr := strconv.FormatUint(*bodySubvolID, 10)
		if bSpec != "" && bSpec != idStr {
			return "", fmt.Errorf("conflicting subvol (%q) and subvolId (%q)", bSpec, idStr)
		}
		bSpec = idStr
	}
	if qSpec != "" && bSpec != "" && qSpec != bSpec {
		return "", fmt.Errorf("conflicting query subvol (%q) and body subvol (%q)", qSpec, bSpec)
	}
	if bSpec != "" {
		return bSpec, nil
	}
	return qSpec, nil
}

func applySubvolScope(fs *btrfs.FS, subvolSpec string) error {
	if strings.TrimSpace(subvolSpec) == "" {
		return nil
	}
	svID, err := resolveSubvolStrict(fs, subvolSpec)
	if err != nil {
		return err
	}
	return fs.SetMountRootSubvol(svID)
}

const maxUploadBodyBytes int64 = 128 << 20 // 128 MiB hard cap on file uploads (WEB-UNBOUNDED-BODY)

func (s *Server) handleListFiles(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	dirPath := r.URL.Query().Get("path")
	if dirPath == "" {
		dirPath = "/"
	}
	subvolSpec, svErr := extractQuerySubvol(r)
	if svErr != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_SUBVOL", svErr.Error())
		return
	}
	fs, devs, err := openFSForDevices(vol.Devices, true)
	if err != nil {
		writeAPIError(w, http.StatusInternalServerError, "OPEN_VOLUME_FAILED", err.Error())
		return
	}
	defer closeFSAndDevs(fs, devs)

	sv, err := resolveSubvolStrict(fs, subvolSpec)
	if err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_SUBVOL", err.Error())
		return
	}
	entries, err := fs.ReadDirInSubvol(sv, dirPath)
	if err != nil {
		status := http.StatusInternalServerError
		if errors.Is(err, btrfs.ErrNotFound) {
			status = http.StatusNotFound
		} else if errors.Is(err, btrfs.ErrNotDir) {
			status = http.StatusBadRequest
		}
		writeAPIError(w, status, "LIST_FILES_FAILED", err.Error())
		return
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name < entries[j].Name })

	cleanDir := path.Clean("/" + strings.ReplaceAll(dirPath, "\\", "/"))
	out := make([]FileEntry, 0, len(entries))
	for _, e := range entries {
		childPath := path.Join(cleanDir, e.Name)
		fi, statErr := fs.StatInSubvol(sv, childPath)
		fe := FileEntry{
			Name:     e.Name,
			Path:     childPath,
			Ino:      e.Ino,
			IsSubvol: e.IsSubvol,
		}
		switch {
		case e.IsSubvol:
			fe.Type = "subvol"
		case e.FileType == btrfs.FTDir:
			fe.Type = "dir"
		case e.FileType == btrfs.FTSymlink:
			fe.Type = "symlink"
		default:
			fe.Type = "file"
		}
		if statErr == nil {
			fe.Size = fi.Size
			fe.Mode = fmt.Sprintf("0%03o", fi.Mode&0o7777)
			fe.MTime = fi.MTime.UTC().Format(time.RFC3339)
			fe.NLink = fi.NLink
			fe.Flags = formatInodeFlags(fi.Flags)
			fe.Verity = (fi.Flags & btrfs.InodeROVerity) != 0
		}
		out = append(out, fe)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"path":    cleanDir,
		"entries": out,
	})
}

func (s *Server) handleFileContent(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	filePath := r.URL.Query().Get("path")
	if filePath == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "path query parameter is required")
		return
	}
	subvolSpec, svErr := extractQuerySubvol(r)
	if svErr != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_SUBVOL", svErr.Error())
		return
	}
	fs, devs, err := openFSForDevices(vol.Devices, true)
	if err != nil {
		writeAPIError(w, http.StatusInternalServerError, "OPEN_VOLUME_FAILED", err.Error())
		return
	}
	defer closeFSAndDevs(fs, devs)

	sv, err := resolveSubvolStrict(fs, subvolSpec)
	if err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_SUBVOL", err.Error())
		return
	}
	data, err := fs.ReadFileInSubvol(sv, filePath)
	if err != nil {
		status := http.StatusInternalServerError
		if errors.Is(err, btrfs.ErrNotFound) {
			status = http.StatusNotFound
		} else if errors.Is(err, btrfs.ErrVerityCorrupt) {
			status = http.StatusUnprocessableEntity
		}
		writeAPIError(w, status, "READ_FILE_FAILED", err.Error())
		return
	}
	ct := mime.TypeByExtension(filepath.Ext(filePath))
	if ct == "" {
		ct = http.DetectContentType(data)
	}
	w.Header().Set("Content-Type", ct)
	w.Header().Set("Content-Disposition", fmt.Sprintf("inline; filename=%q", path.Base(filePath)))
	w.Header().Set("Content-Length", strconv.Itoa(len(data)))
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
}

func (s *Server) handleMkdir(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	if !s.requireNotMounted(w, vol) {
		return
	}
	var req struct {
		Path     string  `json:"path"`
		Subvol   string  `json:"subvol"`
		SubvolID *uint64 `json:"subvolId"`
		Engine   string  `json:"engine"`
	}
	if err := decodeJSON(r, &req); err != nil || req.Path == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "path is required")
		return
	}
	subvolSpec, err := mergeSubvolSpec(r, req.Subvol, req.SubvolID)
	if err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_SUBVOL", err.Error())
		return
	}
	cliArgs := []string{"mkdir", strings.Join(vol.Devices, ","), req.Path}
	if subvolSpec != "" {
		// Explicit subvol targeting runs directly in Go engine so it never silently writes default subvol.
		cliArgs = nil
	}
	s.execVolumeOpResult(w, vol, req.Engine, "files.mkdir", fmt.Sprintf("Mkdir %s", req.Path),
		func(fs *btrfs.FS) (string, error) {
			if err := applySubvolScope(fs, subvolSpec); err != nil {
				return "", err
			}
			if err := fs.Mkdir(req.Path, 0o755); err != nil {
				return "", err
			}
			return "OK", nil
		},
		cliArgs,
	)
}

func (s *Server) handleUploadFile(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	if !s.requireNotMounted(w, vol) {
		return
	}
	filePath := r.URL.Query().Get("path")
	compressStr := r.URL.Query().Get("compress")
	nocow := strings.EqualFold(r.URL.Query().Get("nocow"), "true")
	engine := r.URL.Query().Get("engine")
	subvolSpec, svErr := extractQuerySubvol(r)
	if svErr != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_SUBVOL", svErr.Error())
		return
	}

	// WEB-UNBOUNDED-BODY: strictly cap total upload body size at maxUploadBodyBytes!
	r.Body = http.MaxBytesReader(w, r.Body, maxUploadBodyBytes)

	var data []byte
	var err error
	ct := r.Header.Get("Content-Type")
	if strings.HasPrefix(strings.ToLower(ct), "multipart/form-data") {
		if err := r.ParseMultipartForm(16 << 20); err != nil {
			var maxErr *http.MaxBytesError
			if errors.As(err, &maxErr) {
				writeAPIError(w, http.StatusRequestEntityTooLarge, "UPLOAD_TOO_LARGE",
					fmt.Sprintf("upload body exceeds maximum allowed size (%d bytes)", maxUploadBodyBytes))
				return
			}
			writeAPIError(w, http.StatusBadRequest, "MULTIPART_PARSE_FAILED", err.Error())
			return
		}
		if r.MultipartForm != nil {
			defer r.MultipartForm.RemoveAll()
		}
		if filePath == "" {
			filePath = r.FormValue("path")
		}
		if subvolSpec == "" {
			if fsv := strings.TrimSpace(r.FormValue("subvol")); fsv != "" {
				subvolSpec = fsv
			} else if fsvID := strings.TrimSpace(r.FormValue("subvolId")); fsvID != "" {
				subvolSpec = fsvID
			}
		}
		mf, hdr, ferr := r.FormFile("file")
		if ferr != nil {
			writeAPIError(w, http.StatusBadRequest, "MISSING_FILE", ferr.Error())
			return
		}
		data, err = io.ReadAll(io.LimitReader(mf, maxUploadBodyBytes+1))
		_ = mf.Close()
		if err != nil {
			writeAPIError(w, http.StatusBadRequest, "READ_UPLOAD_FAILED", err.Error())
			return
		}
		if int64(len(data)) > maxUploadBodyBytes {
			writeAPIError(w, http.StatusRequestEntityTooLarge, "UPLOAD_TOO_LARGE",
				fmt.Sprintf("uploaded file exceeds maximum allowed size (%d bytes)", maxUploadBodyBytes))
			return
		}
		if filePath == "" && hdr != nil {
			filePath = "/" + hdr.Filename
		}
	} else {
		data, err = io.ReadAll(r.Body)
		if err != nil {
			var maxErr *http.MaxBytesError
			if errors.As(err, &maxErr) {
				writeAPIError(w, http.StatusRequestEntityTooLarge, "UPLOAD_TOO_LARGE",
					fmt.Sprintf("upload body exceeds maximum allowed size (%d bytes)", maxUploadBodyBytes))
				return
			}
			writeAPIError(w, http.StatusBadRequest, "READ_BODY_FAILED", err.Error())
			return
		}
	}
	if filePath == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "path is required")
		return
	}

	var opts btrfs.WriteOptions
	opts.NoCOW = nocow
	if compressStr != "" && compressStr != "none" {
		algo, err := btrfs.ParseCompression(compressStr)
		if err != nil {
			writeAPIError(w, http.StatusBadRequest, "INVALID_COMPRESSION", err.Error())
			return
		}
		opts.HasCompress = true
		opts.Compress = algo
	}

	// Write staging temp file ONLY if delegating to external engine without explicit subvol,
	// propagating every Write/Sync/Close error cleanly (WEB-UNBOUNDED-BODY)!
	var tmpSrc string
	var cliArgs []string
	if normEngine(engine) != "go" && subvolSpec == "" {
		tf, terr := os.CreateTemp("", "btrfs-upload-*")
		if terr != nil {
			writeAPIError(w, http.StatusInternalServerError, "UPLOAD_STAGE_FAILED", terr.Error())
			return
		}
		tmpSrc = tf.Name()
		defer os.Remove(tmpSrc)
		if _, werr := tf.Write(data); werr != nil {
			_ = tf.Close()
			writeAPIError(w, http.StatusInternalServerError, "UPLOAD_STAGE_FAILED", werr.Error())
			return
		}
		if serr := tf.Sync(); serr != nil {
			_ = tf.Close()
			writeAPIError(w, http.StatusInternalServerError, "UPLOAD_STAGE_FAILED", serr.Error())
			return
		}
		if cerr := tf.Close(); cerr != nil {
			writeAPIError(w, http.StatusInternalServerError, "UPLOAD_STAGE_FAILED", cerr.Error())
			return
		}
		cliArgs = []string{"write"}
		if compressStr != "" && compressStr != "none" {
			cliArgs = append(cliArgs, "-compress", compressStr)
		}
		if nocow {
			cliArgs = append(cliArgs, "-nocow")
		}
		cliArgs = append(cliArgs, strings.Join(vol.Devices, ","), filePath, tmpSrc)
	}

	s.execVolumeOpResult(w, vol, engine, "files.upload", fmt.Sprintf("Upload %s (%d B)", filePath, len(data)),
		func(fs *btrfs.FS) (string, error) {
			if err := applySubvolScope(fs, subvolSpec); err != nil {
				return "", err
			}
			if err := fs.WriteFileWithOptions(filePath, data, 0o644, opts); err != nil {
				return "", err
			}
			return fmt.Sprintf("Wrote %d bytes to %s", len(data), filePath), nil
		},
		cliArgs,
	)
}

func (s *Server) handleDeleteFile(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	if !s.requireNotMounted(w, vol) {
		return
	}
	filePath := r.URL.Query().Get("path")
	engine := r.URL.Query().Get("engine")
	if filePath == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "path query parameter is required")
		return
	}
	subvolSpec, svErr := extractQuerySubvol(r)
	if svErr != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_SUBVOL", svErr.Error())
		return
	}
	cliArgs := []string{"rm", strings.Join(vol.Devices, ","), filePath}
	if subvolSpec != "" {
		cliArgs = nil
	}
	s.execVolumeOp(w, vol, engine, "files.delete", fmt.Sprintf("Delete %s", filePath),
		func(fs *btrfs.FS) (string, any, error) {
			if err := applySubvolScope(fs, subvolSpec); err != nil {
				return "", nil, err
			}
			if err := fs.Remove(filePath); err != nil {
				return "", nil, err
			}
			return "OK", map[string]bool{"ok": true}, nil
		},
		cliArgs,
	)
}

func (s *Server) handleReflink(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	if !s.requireNotMounted(w, vol) {
		return
	}
	var req struct {
		SrcPath  string  `json:"srcPath"`
		DstPath  string  `json:"dstPath"`
		SrcOff   *uint64 `json:"srcOff"`
		DstOff   *uint64 `json:"dstOff"`
		Length   *uint64 `json:"length"`
		Subvol   string  `json:"subvol"`
		SubvolID *uint64 `json:"subvolId"`
		Engine   string  `json:"engine"`
	}
	if err := decodeJSON(r, &req); err != nil || req.SrcPath == "" || req.DstPath == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "srcPath and dstPath are required")
		return
	}
	subvolSpec, err := mergeSubvolSpec(r, req.Subvol, req.SubvolID)
	if err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_SUBVOL", err.Error())
		return
	}
	hasRange := req.SrcOff != nil || req.DstOff != nil || (req.Length != nil && *req.Length > 0)
	var srcOff, dstOff, length uint64
	if req.SrcOff != nil {
		srcOff = *req.SrcOff
	}
	if req.DstOff != nil {
		dstOff = *req.DstOff
	}
	if req.Length != nil {
		length = *req.Length
	}
	cliArgs := []string{"reflink", strings.Join(vol.Devices, ","), req.SrcPath, req.DstPath}
	if hasRange {
		cliArgs = append(cliArgs, strconv.FormatUint(srcOff, 10), strconv.FormatUint(dstOff, 10), strconv.FormatUint(length, 10))
	}
	if subvolSpec != "" {
		cliArgs = nil
	}

	s.execVolumeOpResult(w, vol, req.Engine, "files.reflink", fmt.Sprintf("Reflink %s -> %s", req.SrcPath, req.DstPath),
		func(fs *btrfs.FS) (string, error) {
			if err := applySubvolScope(fs, subvolSpec); err != nil {
				return "", err
			}
			if hasRange {
				if err := fs.CloneRange(req.SrcPath, req.DstPath, srcOff, dstOff, length); err != nil {
					return "", err
				}
			} else {
				if err := fs.CloneFile(req.SrcPath, req.DstPath); err != nil {
					return "", err
				}
			}
			return fmt.Sprintf("Cloned %s -> %s", req.SrcPath, req.DstPath), nil
		},
		cliArgs,
	)
}

func (s *Server) handleGetXattrs(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	filePath := r.URL.Query().Get("path")
	if filePath == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "path query parameter is required")
		return
	}
	subvolSpec, svErr := extractQuerySubvol(r)
	if svErr != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_SUBVOL", svErr.Error())
		return
	}
	fs, devs, err := openFSForDevices(vol.Devices, true)
	if err != nil {
		writeAPIError(w, http.StatusInternalServerError, "OPEN_VOLUME_FAILED", err.Error())
		return
	}
	defer closeFSAndDevs(fs, devs)

	if err := applySubvolScope(fs, subvolSpec); err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_SUBVOL", err.Error())
		return
	}
	names, err := fs.ListXattrs(filePath)
	if err != nil {
		status := http.StatusInternalServerError
		if errors.Is(err, btrfs.ErrNotFound) {
			status = http.StatusNotFound
		}
		writeAPIError(w, status, "XATTR_LIST_FAILED", err.Error())
		return
	}
	out := make([]XattrEntry, 0, len(names))
	for _, n := range names {
		val, err := fs.GetXattr(filePath, n)
		if err != nil {
			continue
		}
		out = append(out, XattrEntry{Name: n, Value: string(val)})
	}
	writeJSON(w, http.StatusOK, map[string]any{"xattrs": out})
}

func (s *Server) handleSetXattr(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	if !s.requireNotMounted(w, vol) {
		return
	}
	var req struct {
		Path     string  `json:"path"`
		Name     string  `json:"name"`
		Value    string  `json:"value"`
		Subvol   string  `json:"subvol"`
		SubvolID *uint64 `json:"subvolId"`
		Engine   string  `json:"engine"`
	}
	if err := decodeJSON(r, &req); err != nil || req.Path == "" || req.Name == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "path and name are required")
		return
	}
	subvolSpec, err := mergeSubvolSpec(r, req.Subvol, req.SubvolID)
	if err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_SUBVOL", err.Error())
		return
	}
	cliArgs := []string{"xattr", "set", strings.Join(vol.Devices, ","), req.Path, req.Name, req.Value}
	if subvolSpec != "" {
		cliArgs = nil
	}
	s.execVolumeOpResult(w, vol, req.Engine, "xattr.set", fmt.Sprintf("Set xattr %s on %s", req.Name, req.Path),
		func(fs *btrfs.FS) (string, error) {
			if err := applySubvolScope(fs, subvolSpec); err != nil {
				return "", err
			}
			if err := fs.SetXattr(req.Path, req.Name, []byte(req.Value)); err != nil {
				return "", err
			}
			return "OK", nil
		},
		cliArgs,
	)
}

func (s *Server) handleDeleteXattr(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	if !s.requireNotMounted(w, vol) {
		return
	}
	filePath := r.URL.Query().Get("path")
	name := r.URL.Query().Get("name")
	engine := r.URL.Query().Get("engine")
	if filePath == "" || name == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "path and name query parameters are required")
		return
	}
	subvolSpec, svErr := extractQuerySubvol(r)
	if svErr != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_SUBVOL", svErr.Error())
		return
	}
	cliArgs := []string{"xattr", "rm", strings.Join(vol.Devices, ","), filePath, name}
	if subvolSpec != "" {
		cliArgs = nil
	}
	s.execVolumeOp(w, vol, engine, "xattr.rm", fmt.Sprintf("Remove xattr %s on %s", name, filePath),
		func(fs *btrfs.FS) (string, any, error) {
			if err := applySubvolScope(fs, subvolSpec); err != nil {
				return "", nil, err
			}
			if err := fs.RemoveXattr(filePath, name); err != nil {
				return "", nil, err
			}
			return "OK", map[string]bool{"ok": true}, nil
		},
		cliArgs,
	)
}

func (s *Server) handleChattr(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	if !s.requireNotMounted(w, vol) {
		return
	}
	var req struct {
		Path     string  `json:"path"`
		Flag     string  `json:"flag"`
		Subvol   string  `json:"subvol"`
		SubvolID *uint64 `json:"subvolId"`
		Engine   string  `json:"engine"`
	}
	if err := decodeJSON(r, &req); err != nil || req.Path == "" || req.Flag == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "path and flag are required")
		return
	}
	subvolSpec, err := mergeSubvolSpec(r, req.Subvol, req.SubvolID)
	if err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_SUBVOL", err.Error())
		return
	}
	var addFlags, clearFlags uint64
	switch req.Flag {
	case "+C":
		addFlags = btrfs.InodeNoDataCow | btrfs.InodeNoDataSum
	case "-C":
		clearFlags = btrfs.InodeNoDataCow | btrfs.InodeNoDataSum
	case "+m":
		addFlags = btrfs.InodeNoCompress
	case "-m":
		clearFlags = btrfs.InodeNoCompress
	default:
		writeAPIError(w, http.StatusBadRequest, "INVALID_FLAG", fmt.Sprintf("unsupported flag %q (expected +C|-C|+m|-m)", req.Flag))
		return
	}
	cliArgs := []string{"chattr", strings.Join(vol.Devices, ","), req.Path, req.Flag}
	if subvolSpec != "" {
		cliArgs = nil
	}
	s.execVolumeOpResult(w, vol, req.Engine, "files.chattr", fmt.Sprintf("Chattr %s %s", req.Flag, req.Path),
		func(fs *btrfs.FS) (string, error) {
			if err := applySubvolScope(fs, subvolSpec); err != nil {
				return "", err
			}
			if err := fs.SetInodeFlags(req.Path, addFlags, clearFlags); err != nil {
				return "", err
			}
			return "OK", nil
		},
		cliArgs,
	)
}

func (s *Server) handleEnableVerity(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	if !s.requireNotMounted(w, vol) {
		return
	}
	var req struct {
		Path     string  `json:"path"`
		Subvol   string  `json:"subvol"`
		SubvolID *uint64 `json:"subvolId"`
		Engine   string  `json:"engine"`
	}
	if err := decodeJSON(r, &req); err != nil || req.Path == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "path is required")
		return
	}
	subvolSpec, err := mergeSubvolSpec(r, req.Subvol, req.SubvolID)
	if err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_SUBVOL", err.Error())
		return
	}
	cliArgs := []string{"verity", "enable", strings.Join(vol.Devices, ","), req.Path}
	if subvolSpec != "" {
		cliArgs = nil
	}
	s.execVolumeOp(w, vol, req.Engine, "verity.enable", fmt.Sprintf("Enable fs-verity on %s", req.Path),
		func(fs *btrfs.FS) (string, any, error) {
			if err := applySubvolScope(fs, subvolSpec); err != nil {
				return "", nil, err
			}
			digest, err := fs.EnableVerity(req.Path)
			if err != nil {
				return "", nil, err
			}
			return digest, map[string]string{"digest": digest}, nil
		},
		cliArgs,
	)
}

func (s *Server) handleMeasureVerity(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	filePath := r.URL.Query().Get("path")
	if filePath == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "path query parameter is required")
		return
	}
	subvolSpec, svErr := extractQuerySubvol(r)
	if svErr != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_SUBVOL", svErr.Error())
		return
	}
	fs, devs, err := openFSForDevices(vol.Devices, true)
	if err != nil {
		writeAPIError(w, http.StatusInternalServerError, "OPEN_VOLUME_FAILED", err.Error())
		return
	}
	defer closeFSAndDevs(fs, devs)

	if err := applySubvolScope(fs, subvolSpec); err != nil {
		writeAPIError(w, http.StatusBadRequest, "INVALID_SUBVOL", err.Error())
		return
	}
	digest, err := fs.MeasureVerity(filePath)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, btrfs.ErrVerityCorrupt) {
			status = http.StatusUnprocessableEntity
		} else if errors.Is(err, btrfs.ErrNotFound) {
			status = http.StatusNotFound
		}
		writeAPIError(w, status, "VERITY_MEASURE_FAILED", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"digest": digest})
}

// --- Send & Receive ---

func (s *Server) handleSend(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	var req SendRequest
	if err := decodeJSON(r, &req); err != nil || req.SubvolPath == "" || req.OutFile == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "subvolPath and outFile are required")
		return
	}
	if req.Proto == 0 {
		req.Proto = 1
	}
	engine := normEngine(req.Engine)
	start := time.Now()
	jobID := s.store.StartJob("send", vol.ID, engine, fmt.Sprintf("Send %s -> %s", req.SubvolPath, req.OutFile))

	if dir := filepath.Dir(req.OutFile); dir != "" && dir != "." {
		_ = os.MkdirAll(dir, 0o755)
	}

	if engine != "go" {
		eng, avail := s.findEngineBinary(engine)
		if !avail || eng.Path == "" {
			s.store.FinishJob(jobID, false, time.Since(start), "engine unavailable", engine)
			writeAPIError(w, http.StatusBadRequest, "ENGINE_NOT_AVAILABLE", fmt.Sprintf("requested engine %q is not available", engine))
			return
		}
		if err := btrfs.CheckSendOutputPath(req.OutFile, vol.Devices, nil, false); err != nil {
			s.store.FinishJob(jobID, false, time.Since(start), "invalid output", err.Error())
			writeAPIError(w, http.StatusBadRequest, "SEND_OUTPUT_UNSAFE", err.Error())
			return
		}
		args := []string{"send", "-proto", strconv.FormatUint(uint64(req.Proto), 10)}
		if req.ParentPath != "" {
			args = append(args, "-p", req.ParentPath)
		}
		if req.Compressed {
			args = append(args, "-compressed")
		}
		args = append(args, strings.Join(vol.Devices, ","), req.SubvolPath, req.OutFile)
		out, err := runExternalCLI(eng.Path, args...)
		dur := time.Since(start)
		if err != nil {
			s.store.FinishJob(jobID, false, dur, "send failed", err.Error())
			writeAPIError(w, http.StatusBadRequest, "SEND_FAILED", err.Error())
			return
		}
		var sz int64
		if st, serr := os.Stat(req.OutFile); serr == nil {
			sz = st.Size()
		}
		s.store.FinishJob(jobID, true, dur, fmt.Sprintf("Sent %d bytes", sz), out)
		writeJSON(w, http.StatusOK, SendResponse{OK: true, OutFile: req.OutFile, SizeBytes: sz, Output: out})
		return
	}

	fs, devs, err := openFSForDevices(vol.Devices, true)
	if err != nil {
		s.store.FinishJob(jobID, false, time.Since(start), "open failed", err.Error())
		writeAPIError(w, http.StatusInternalServerError, "OPEN_VOLUME_FAILED", err.Error())
		return
	}
	defer closeFSAndDevs(fs, devs)

	// SEND-OUTPUT-ALIAS: refuse overwriting any source volume/VHDX parent or existing file, and stage atomically!
	err = btrfs.WriteSendToFileAtomically(req.OutFile, vol.Devices, devs, false, func(outW io.Writer) error {
		return fs.Send(req.SubvolPath, outW, btrfs.SendOptions{
			ParentPath: req.ParentPath,
			Proto:      req.Proto,
			Compressed: req.Compressed,
		})
	})
	dur := time.Since(start)
	if err != nil {
		s.store.FinishJob(jobID, false, dur, "send failed", err.Error())
		writeAPIError(w, http.StatusBadRequest, "SEND_FAILED", err.Error())
		return
	}
	var sz int64
	if st, serr := os.Stat(req.OutFile); serr == nil {
		sz = st.Size()
	}
	outMsg := fmt.Sprintf("Sent %s (proto=%d, compressed=%v, %d bytes) -> %s", req.SubvolPath, req.Proto, req.Compressed, sz, req.OutFile)
	s.store.FinishJob(jobID, true, dur, outMsg, outMsg)
	writeJSON(w, http.StatusOK, SendResponse{OK: true, OutFile: req.OutFile, SizeBytes: sz, Output: outMsg})
}

func (s *Server) handleReceive(w http.ResponseWriter, r *http.Request) {
	vol, ok := s.requireVolume(w, r)
	if !ok {
		return
	}
	if !s.requireNotMounted(w, vol) {
		return
	}
	var req ReceiveRequest
	if err := decodeJSON(r, &req); err != nil || req.InFile == "" {
		writeAPIError(w, http.StatusBadRequest, "INVALID_REQUEST", "inFile is required")
		return
	}
	if req.TargetDir == "" {
		req.TargetDir = "/"
	}
	s.execVolumeOp(w, vol, req.Engine, "receive", fmt.Sprintf("Receive %s -> %s", req.InFile, req.TargetDir),
		func(fs *btrfs.FS) (string, any, error) {
			f, err := os.Open(req.InFile)
			if err != nil {
				return "", nil, err
			}
			defer f.Close()
			rep, err := fs.Receive(req.TargetDir, f)
			if err != nil {
				return "", nil, err
			}
			out := fmt.Sprintf("Received subvolume id=%d path=%s proto=%d cmds=%d",
				rep.SubvolID, rep.SubvolPath, rep.Proto, rep.CommandsCount)
			return out, ReceiveResponse{OK: true, Output: out}, nil
		},
		[]string{"receive", strings.Join(vol.Devices, ","), req.TargetDir, req.InFile},
	)
}

// --- Jobs ---

func (s *Server) handleListJobs(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{"jobs": s.store.ListJobs()})
}

// --- Shared RW operation execution helpers ---

func normEngine(e string) string {
	e = strings.ToLower(strings.TrimSpace(e))
	if e == "" {
		return "go"
	}
	return e
}

func (s *Server) execVolumeOpResult(
	w http.ResponseWriter,
	vol VolumeRecord,
	engine string,
	action string,
	summary string,
	goFn func(*btrfs.FS) (string, error),
	cliArgs []string,
) {
	release, ok := s.acquireVolumeWriteLease(w, vol, action)
	if !ok {
		return
	}
	defer release()

	eng := normEngine(engine)
	var extBin string
	if eng != "go" && len(cliArgs) > 0 {
		eInfo, avail := s.findEngineBinary(eng)
		if !avail || eInfo.Path == "" {
			writeAPIError(w, http.StatusBadRequest, "ENGINE_NOT_AVAILABLE", fmt.Sprintf("requested engine %q is not available", eng))
			return
		}
		extBin = eInfo.Path
	}

	start := time.Now()
	jobID := s.store.StartJob(action, vol.ID, eng, summary)

	if extBin != "" {
		out, err := runExternalCLI(extBin, cliArgs...)
		dur := time.Since(start)
		if err != nil {
			s.store.FinishJob(jobID, false, dur, action+" failed", err.Error())
			writeAPIError(w, http.StatusBadRequest, "OP_FAILED", err.Error())
			return
		}
		s.store.FinishJob(jobID, true, dur, summary, out)
		writeJSON(w, http.StatusOK, OpResult{OK: true, Output: out, DurationMs: dur.Milliseconds()})
		return
	}

	fs, devs, err := openFSForDevices(vol.Devices, false)
	if err != nil {
		s.store.FinishJob(jobID, false, time.Since(start), "open failed", err.Error())
		writeAPIError(w, http.StatusInternalServerError, "OPEN_VOLUME_FAILED", err.Error())
		return
	}
	out, opErr := goFn(fs)
	closeErr := closeFSAndDevs(fs, devs)
	if opErr == nil {
		opErr = closeErr
	}
	dur := time.Since(start)
	if opErr != nil {
		s.store.FinishJob(jobID, false, dur, action+" failed", opErr.Error())
		status := http.StatusBadRequest
		code := "OP_FAILED"
		if errors.Is(opErr, btrfs.ErrNotFound) {
			status = http.StatusNotFound
		}
		if strings.Contains(opErr.Error(), "subvolume") {
			status = http.StatusBadRequest
			code = "INVALID_SUBVOL"
		}
		writeAPIError(w, status, code, opErr.Error())
		return
	}
	s.store.FinishJob(jobID, true, dur, summary, out)
	writeJSON(w, http.StatusOK, OpResult{OK: true, Output: out, DurationMs: dur.Milliseconds()})
}

func (s *Server) execVolumeOp(
	w http.ResponseWriter,
	vol VolumeRecord,
	engine string,
	action string,
	summary string,
	goFn func(*btrfs.FS) (string, any, error),
	cliArgs []string,
) {
	release, ok := s.acquireVolumeWriteLease(w, vol, action)
	if !ok {
		return
	}
	defer release()

	eng := normEngine(engine)
	var extBin string
	if eng != "go" && len(cliArgs) > 0 {
		eInfo, avail := s.findEngineBinary(eng)
		if !avail || eInfo.Path == "" {
			writeAPIError(w, http.StatusBadRequest, "ENGINE_NOT_AVAILABLE", fmt.Sprintf("requested engine %q is not available", eng))
			return
		}
		extBin = eInfo.Path
	}

	start := time.Now()
	jobID := s.store.StartJob(action, vol.ID, eng, summary)

	if extBin != "" {
		out, err := runExternalCLI(extBin, cliArgs...)
		dur := time.Since(start)
		if err != nil {
			s.store.FinishJob(jobID, false, dur, action+" failed", err.Error())
			writeAPIError(w, http.StatusBadRequest, "OP_FAILED", err.Error())
			return
		}
		s.store.FinishJob(jobID, true, dur, summary, out)
		if action == "verity.enable" {
			writeJSON(w, http.StatusOK, map[string]string{"digest": strings.TrimSpace(out)})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "output": out})
		return
	}

	fs, devs, err := openFSForDevices(vol.Devices, false)
	if err != nil {
		s.store.FinishJob(jobID, false, time.Since(start), "open failed", err.Error())
		writeAPIError(w, http.StatusInternalServerError, "OPEN_VOLUME_FAILED", err.Error())
		return
	}
	out, payload, opErr := goFn(fs)
	closeErr := closeFSAndDevs(fs, devs)
	if opErr == nil {
		opErr = closeErr
	}
	dur := time.Since(start)
	if opErr != nil {
		s.store.FinishJob(jobID, false, dur, action+" failed", opErr.Error())
		status := http.StatusBadRequest
		code := "OP_FAILED"
		if errors.Is(opErr, btrfs.ErrNotFound) {
			status = http.StatusNotFound
		}
		if strings.Contains(opErr.Error(), "subvolume") {
			status = http.StatusBadRequest
			code = "INVALID_SUBVOL"
		}
		writeAPIError(w, status, code, opErr.Error())
		return
	}
	s.store.FinishJob(jobID, true, dur, summary, out)
	writeJSON(w, http.StatusOK, payload)
}
