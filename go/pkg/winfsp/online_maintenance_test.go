//go:build windows

package winfsp

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
	"unsafe"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

func openMaintTestFS(t *testing.T, readOnly bool, evLog *btrfs.EventLog) (*btrfs.FS, blockdev.Device, string) {
	t.Helper()
	p := filepath.Join(t.TempDir(), "online_maint.img")
	opts := btrfs.DefaultMkfsOptions()
	opts.DataProfile = btrfs.BlockGroupDUP
	opts.HasDataProfile = true
	opts.MetadataProfile = btrfs.BlockGroupDUP
	opts.HasMetadataProfile = true
	if _, err := btrfs.PrepareAndFormatPaths([]string{p}, 96<<20, false, false, true, opts); err != nil {
		t.Fatal(err)
	}
	dev, err := blockdev.Open(p, false)
	if err != nil {
		t.Fatal(err)
	}
	fsInit, err := btrfs.Open(dev)
	if err != nil {
		dev.Close()
		t.Fatal(err)
	}
	payload := bytes.Repeat([]byte("ONLINE-MAINT-TEST-PAYLOAD-012345"), 2048) // 64 KiB
	for i := 0; i < 6; i++ {
		if err := fsInit.WriteFile(fmt.Sprintf("/seed_%d.bin", i), payload, 0o644); err != nil {
			fsInit.Close()
			dev.Close()
			t.Fatal(err)
		}
	}
	if err := fsInit.Sync(); err != nil {
		fsInit.Close()
		dev.Close()
		t.Fatal(err)
	}
	_ = fsInit.Close()
	_ = dev.Close()

	dev2, err := blockdev.Open(p, readOnly)
	if err != nil {
		t.Fatal(err)
	}
	fsOpts := btrfs.DefaultFSOptions()
	fsOpts.EventLog = evLog
	fs, err := btrfs.OpenMultiWithFSOptions([]blockdev.Device{dev2}, fsOpts)
	if err != nil {
		dev2.Close()
		t.Fatal(err)
	}
	return fs, dev2, p
}

func makeTestHost(t *testing.T, fs *btrfs.FS, dev blockdev.Device, readOnly bool, fakePtr uintptr) (*Host, uintptr, uintptr) {
	t.Helper()
	sdBytes, err := buildDefaultSD()
	if err != nil {
		t.Fatal(err)
	}
	h := &Host{
		fs:         fs,
		dev:        dev,
		opts:       MountOptions{ReadOnly: readOnly},
		sectorSize: 4096,
		defaultSD:  sdBytes,
		handles:    make(map[uintptr]*openHandle),
		nodesByIno: make(map[nodeKey]*openHandle),
	}
	activeHosts.Store(fakePtr, h)
	t.Cleanup(func() { activeHosts.Delete(fakePtr) })

	rootFI, err := fs.Stat("/")
	if err != nil {
		t.Fatal(err)
	}
	roH := h.allocHandle("/", rootFI, "", winFileReadData|winGenericRead)
	// Use a distinct file for RW handle because allocHandle merges grantedAccess per FileNode.
	fileFI, err := fs.Stat("/seed_0.bin")
	if err != nil {
		t.Fatal(err)
	}
	rwH := h.allocHandle("/seed_0.bin", fileFI, "", winFileReadData|winFileWriteData|winGenericWrite)
	return h, roH, rwH
}

func waitMaintIdle(t *testing.T, fs *btrfs.FS, filterType string) btrfs.MaintenanceStatus {
	t.Helper()
	deadline := time.Now().Add(30 * time.Second)
	for time.Now().Before(deadline) {
		st := fs.Maintenance().Status(filterType)
		if st.State != btrfs.MaintStateRunning {
			return st
		}
		time.Sleep(15 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for maintenance %q to finish", filterType)
	return btrfs.MaintenanceStatus{}
}

func TestWinBtrfsIoctl_ReadOnlyFailClosedAndLiveTrigger(t *testing.T) {
	evPath := filepath.Join(t.TempDir(), "events.jsonl")
	evLog := btrfs.NewEventLog(evPath)

	// 1. Read-only mount MUST fail closed (STATUS_MEDIA_WRITE_PROTECTED) on all write/repair maintenance IOCTLs.
	roFS, roDev, _ := openMaintTestFS(t, true, evLog)
	defer roDev.Close()
	defer roFS.Close()
	const fakeRO uintptr = 0x77110001
	_, _, roMountRwHandle := makeTestHost(t, roFS, roDev, true, fakeRO)

	var balIn [SizeofBtrfsStartBalance]byte
	binary.LittleEndian.PutUint64(balIn[0:8], BtrfsBalanceOptsEnabled|BtrfsBalanceOptsUsage)
	balIn[77] = 100
	var transferred uint32

	for _, code := range []uint32{FsctlBtrfsStartBalance, IoctlBtrfsStartBalance} {
		st := uint32(cbControl(fakeRO, roMountRwHandle, uintptr(code), uintptr(unsafe.Pointer(&balIn[0])), uintptr(len(balIn)), 0, 0, uintptr(unsafe.Pointer(&transferred))))
		if st != StatusMediaWriteProtected {
			t.Fatalf("RO mount code 0x%08x: expected StatusMediaWriteProtected, got 0x%08x", code, st)
		}
	}
	for _, code := range []uint32{FsctlBtrfsStartScrub, IoctlBtrfsStartScrub} {
		// Empty input defaults to WinBtrfs repair scrub -> must reject on RO mount!
		st := uint32(cbControl(fakeRO, roMountRwHandle, uintptr(code), 0, 0, 0, 0, uintptr(unsafe.Pointer(&transferred))))
		if st != StatusMediaWriteProtected {
			t.Fatalf("RO mount repair scrub 0x%08x: expected StatusMediaWriteProtected, got 0x%08x", code, st)
		}
	}
	for _, code := range []uint32{FsctlFileLevelTrim, IoctlBtrfsDiscard} {
		st := uint32(cbControl(fakeRO, roMountRwHandle, uintptr(code), 0, 0, 0, 0, uintptr(unsafe.Pointer(&transferred))))
		if st != StatusMediaWriteProtected {
			t.Fatalf("RO mount discard 0x%08x: expected StatusMediaWriteProtected, got 0x%08x", code, st)
		}
	}
	// Read-only scrub (flags = BtrfsScrubFlagReadOnly) IS allowed on RO mount!
	var roScrubFlag [4]byte
	binary.LittleEndian.PutUint32(roScrubFlag[:], BtrfsScrubFlagReadOnly)
	if st := uint32(cbControl(fakeRO, roMountRwHandle, uintptr(IoctlBtrfsStartScrub), uintptr(unsafe.Pointer(&roScrubFlag[0])), 4, 0, 0, uintptr(unsafe.Pointer(&transferred)))); st != StatusSuccess {
		t.Fatalf("RO mount read-only scrub failed: 0x%08x", st)
	}
	if s := waitMaintIdle(t, roFS, btrfs.MaintTypeScrub); s.State != btrfs.MaintStateCompleted {
		t.Fatalf("RO read-only scrub unexpected state: %+v", s)
	}

	// 2. RW mount with read-only file handle MUST fail closed (STATUS_ACCESS_DENIED) on write/repair IOCTLs (WFS-06).
	rwFS, rwDev, _ := openMaintTestFS(t, false, evLog)
	defer rwDev.Close()
	defer rwFS.Close()
	const fakeRW uintptr = 0x77110002
	_, roHandle, rwHandle := makeTestHost(t, rwFS, rwDev, false, fakeRW)

	for _, code := range []uint32{FsctlBtrfsStartBalance, IoctlBtrfsStartBalance} {
		st := uint32(cbControl(fakeRW, roHandle, uintptr(code), uintptr(unsafe.Pointer(&balIn[0])), uintptr(len(balIn)), 0, 0, uintptr(unsafe.Pointer(&transferred))))
		if st != StatusAccessDenied {
			t.Fatalf("RO handle balance 0x%08x: expected StatusAccessDenied, got 0x%08x", code, st)
		}
	}
	for _, code := range []uint32{FsctlBtrfsStartScrub, IoctlBtrfsStartScrub} {
		st := uint32(cbControl(fakeRW, roHandle, uintptr(code), 0, 0, 0, 0, uintptr(unsafe.Pointer(&transferred))))
		if st != StatusAccessDenied {
			t.Fatalf("RO handle repair scrub 0x%08x: expected StatusAccessDenied, got 0x%08x", code, st)
		}
	}
	for _, code := range []uint32{FsctlFileLevelTrim, IoctlBtrfsDiscard} {
		st := uint32(cbControl(fakeRW, roHandle, uintptr(code), 0, 0, 0, 0, uintptr(unsafe.Pointer(&transferred))))
		if st != StatusAccessDenied {
			t.Fatalf("RO handle discard 0x%08x: expected StatusAccessDenied, got 0x%08x", code, st)
		}
	}

	// 3. RW handle triggers real WinBtrfs scrub -> QUERY_SCRUB, balance (-dconvert single) -> QUERY_BALANCE, and FILE_LEVEL_TRIM!
	if st := uint32(cbControl(fakeRW, rwHandle, uintptr(FsctlBtrfsStartScrub), 0, 0, 0, 0, uintptr(unsafe.Pointer(&transferred)))); st != StatusSuccess {
		t.Fatalf("FsctlBtrfsStartScrub failed: 0x%08x", st)
	}
	scSt := waitMaintIdle(t, rwFS, btrfs.MaintTypeScrub)
	if scSt.State != btrfs.MaintStateCompleted || scSt.Scrub == nil || scSt.Scrub.TreeBlocksChecked == 0 {
		t.Fatalf("unexpected scrub result: %+v", scSt)
	}
	var qScrub [SizeofBtrfsQueryScrub]byte
	transferred = 0
	if st := uint32(cbControl(fakeRW, roHandle, uintptr(FsctlBtrfsQueryScrub), 0, 0, uintptr(unsafe.Pointer(&qScrub[0])), uintptr(len(qScrub)), uintptr(unsafe.Pointer(&transferred)))); st != StatusSuccess {
		t.Fatalf("FsctlBtrfsQueryScrub failed: 0x%08x", st)
	}
	if transferred != SizeofBtrfsQueryScrub {
		t.Fatalf("FsctlBtrfsQueryScrub transferred=%d want %d", transferred, SizeofBtrfsQueryScrub)
	}
	if binary.LittleEndian.Uint32(qScrub[0:4]) != BtrfsScrubStopped {
		t.Fatalf("expected BtrfsScrubStopped, got %d", binary.LittleEndian.Uint32(qScrub[0:4]))
	}
	if binary.LittleEndian.Uint64(qScrub[40:48]) == 0 {
		t.Fatalf("expected non-zero data_scrubbed in btrfs_query_scrub")
	}

	// Balance DATA DUP -> SINGLE using BTRFS_AVAIL_ALLOC_BIT_SINGLE!
	var balConv [SizeofBtrfsStartBalance]byte
	binary.LittleEndian.PutUint64(balConv[0:8], BtrfsBalanceOptsEnabled|BtrfsBalanceOptsConvert)
	binary.LittleEndian.PutUint64(balConv[80:88], BtrfsAvailAllocBitSingle)
	if st := uint32(cbControl(fakeRW, rwHandle, uintptr(IoctlBtrfsStartBalance), uintptr(unsafe.Pointer(&balConv[0])), uintptr(len(balConv)), 0, 0, uintptr(unsafe.Pointer(&transferred)))); st != StatusSuccess {
		t.Fatalf("IoctlBtrfsStartBalance failed: 0x%08x", st)
	}
	balSt := waitMaintIdle(t, rwFS, btrfs.MaintTypeBalance)
	if balSt.State != btrfs.MaintStateCompleted || balSt.Balance == nil || balSt.Balance.DataChunksRelocated == 0 {
		t.Fatalf("unexpected balance result: %+v", balSt)
	}
	var qBal [SizeofBtrfsQueryBalance]byte
	transferred = 0
	if st := uint32(cbControl(fakeRW, roHandle, uintptr(FsctlBtrfsQueryBalance), 0, 0, uintptr(unsafe.Pointer(&qBal[0])), uintptr(len(qBal)), uintptr(unsafe.Pointer(&transferred)))); st != StatusSuccess {
		t.Fatalf("FsctlBtrfsQueryBalance failed: 0x%08x", st)
	}
	if transferred != SizeofBtrfsQueryBalance {
		t.Fatalf("FsctlBtrfsQueryBalance transferred=%d want %d", transferred, SizeofBtrfsQueryBalance)
	}
	if binary.LittleEndian.Uint64(qBal[32+80:32+88]) != BtrfsAvailAllocBitSingle {
		t.Fatalf("expected preserved data_opts.convert=BtrfsAvailAllocBitSingle, got 0x%x", binary.LittleEndian.Uint64(qBal[32+80:32+88]))
	}

	// FILE_LEVEL_TRIM / IOCTL_BTRFS_DISCARD
	var trimIn [SizeofFileLevelTrimHeader + SizeofFileLevelTrimRange]byte
	binary.LittleEndian.PutUint32(trimIn[4:8], 1)
	binary.LittleEndian.PutUint64(trimIn[8:16], 0)
	binary.LittleEndian.PutUint64(trimIn[16:24], 65536)
	var trimOut [SizeofFileLevelTrimOutput]byte
	transferred = 0
	if st := uint32(cbControl(fakeRW, rwHandle, uintptr(IoctlBtrfsDiscard), uintptr(unsafe.Pointer(&trimIn[0])), uintptr(len(trimIn)), uintptr(unsafe.Pointer(&trimOut[0])), uintptr(len(trimOut)), uintptr(unsafe.Pointer(&transferred)))); st != StatusSuccess {
		t.Fatalf("IoctlBtrfsDiscard failed: 0x%08x", st)
	}
	if transferred != SizeofFileLevelTrimOutput || binary.LittleEndian.Uint32(trimOut[:]) != 1 {
		t.Fatalf("unexpected FILE_LEVEL_TRIM_OUTPUT: transferred=%d numRanges=%d", transferred, binary.LittleEndian.Uint32(trimOut[:]))
	}

	// Verify metrics.json maintenance section & events.jsonl entries.
	mj, err := btrfs.SerializeMetricsSnapshotJSON(rwFS, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	var parsed map[string]any
	if err := json.Unmarshal(mj, &parsed); err != nil {
		t.Fatal(err)
	}
	maintObj, ok := parsed["maintenance"].(map[string]any)
	if !ok {
		t.Fatalf("metrics.json missing maintenance section")
	}
	if maintObj["scrub_runs"].(float64) < 1 || maintObj["balance_runs"].(float64) < 1 || maintObj["discard_runs"].(float64) < 1 {
		t.Fatalf("unexpected maintenance metrics: %+v", maintObj)
	}
	if maintObj["ioctl_denied"].(float64) < 6 {
		t.Fatalf("expected >=6 denied IOCTLs recorded, got %v", maintObj["ioctl_denied"])
	}
	evRaw, err := os.ReadFile(evPath)
	if err != nil || !strings.Contains(string(evRaw), `"maintenance_started"`) || !strings.Contains(string(evRaw), `"maintenance_completed"`) || !strings.Contains(string(evRaw), `"maintenance_rejected"`) {
		t.Fatalf("events.jsonl missing expected maintenance events: err=%v content=%s", err, string(evRaw))
	}

	// Check filesystem integrity after online scrub + balance + discard!
	if rep, err := rwFS.Check(btrfs.CheckOptions{CheckData: true}); err != nil || rep.Remaining != 0 {
		t.Fatalf("Check(-data) failed after online IOCTL maintenance: err=%v rep=%+v", err, rep)
	}
}

func TestControlPipeOnlineMaintenance_ConcurrentWritesAndCancel(t *testing.T) {
	rwFS, rwDev, _ := openMaintTestFS(t, false, nil)
	defer rwDev.Close()
	defer rwFS.Close()

	pipeName := fmt.Sprintf("btrfs-win-maint-test-%d", time.Now().UnixNano())
	ctx, cancel := context.WithCancel(context.Background())
	var srvWG sync.WaitGroup
	srvWG.Add(1)
	go func() {
		defer srvWG.Done()
		for ctx.Err() == nil {
			srv, err := CreateControlPipeServer(pipeName)
			if err != nil {
				time.Sleep(10 * time.Millisecond)
				continue
			}
			if err := srv.WaitForConnection(ctx); err != nil {
				_ = srv.Close()
				return
			}
			srv.SetContext(ctx)
			srv.SetDeadline(time.Now().Add(5 * time.Second))
			msg, ok, err := ReadControlFrame(srv)
			if err == nil && ok {
				tab := strings.IndexByte(msg, '\t')
				cmd := msg
				arg := ""
				if tab >= 0 {
					cmd = msg[:tab]
					arg = msg[tab+1:]
				}
				if reply, handled := HandleMaintenanceControlCommand(rwFS, cmd, arg); handled {
					_ = WriteControlFrame(srv, reply)
				} else {
					_ = WriteControlFrame(srv, "ERR\tUNKNOWN\tunknown")
				}
			}
			_ = srv.Close()
		}
	}()
	defer func() {
		cancel()
		srvWG.Wait()
	}()

	// Launch concurrent background writers while online scrub, balance, and discard execute over the control pipe!
	var writeErrMu sync.Mutex
	var writeErr error
	writerStop := make(chan struct{})
	var writerWG sync.WaitGroup
	writerWG.Add(1)
	go func() {
		defer writerWG.Done()
		buf := bytes.Repeat([]byte("LIVE-CONCURRENT-WRITE-"), 512)
		for i := 0; ; i++ {
			select {
			case <-writerStop:
				return
			default:
			}
			if err := rwFS.WriteFile(fmt.Sprintf("/live_%d.bin", i%12), buf, 0o644); err != nil {
				writeErrMu.Lock()
				if writeErr == nil {
					writeErr = err
				}
				writeErrMu.Unlock()
				return
			}
			time.Sleep(5 * time.Millisecond)
		}
	}()

	// 1. Online scrub -repair via control pipe
	stScrub, err := RunMaintenanceViaPipe(pipeName, btrfs.MaintenanceStartRequest{
		Type:   btrfs.MaintTypeScrub,
		Repair: true,
	}, 30*time.Second)
	if err != nil || stScrub.State != btrfs.MaintStateCompleted {
		t.Fatalf("online scrub via pipe failed: err=%v st=%+v", err, stScrub)
	}

	// 2. Online balance (DUP -> single) via control pipe while writers are active
	stBal, err := RunMaintenanceViaPipe(pipeName, btrfs.MaintenanceStartRequest{
		Type:     btrfs.MaintTypeBalance,
		DConvert: "single",
	}, 30*time.Second)
	if err != nil || stBal.State != btrfs.MaintStateCompleted {
		t.Fatalf("online balance via pipe failed: err=%v st=%+v", err, stBal)
	}

	// 3. Online discard via control pipe
	stDisc, err := RunMaintenanceViaPipe(pipeName, btrfs.MaintenanceStartRequest{
		Type: btrfs.MaintTypeDiscard,
	}, 30*time.Second)
	if err != nil || stDisc.State != btrfs.MaintStateCompleted {
		t.Fatalf("online discard via pipe failed: err=%v st=%+v", err, stDisc)
	}

	close(writerStop)
	writerWG.Wait()
	if writeErr != nil {
		t.Fatalf("concurrent live writer failed during online maintenance: %v", writeErr)
	}

	// 4. Verify MAINT_STATUS returns last completed state and MAINT_CANCEL when idle returns NOT_RUNNING.
	stQ, err := SendMaintenanceStatus(pipeName, btrfs.MaintTypeBalance, 5*time.Second)
	if err != nil || stQ.Type != btrfs.MaintTypeBalance || stQ.State != btrfs.MaintStateCompleted {
		t.Fatalf("SendMaintenanceStatus unexpected: err=%v st=%+v", err, stQ)
	}
	if _, err := SendMaintenanceCancel(pipeName, btrfs.MaintTypeBalance, 5*time.Second); err == nil {
		t.Fatalf("expected NOT_RUNNING error when cancelling idle maintenance")
	}

	// 5. Final full check -data verification!
	if err := rwFS.Sync(); err != nil {
		t.Fatal(err)
	}
	if rep, err := rwFS.Check(btrfs.CheckOptions{CheckData: true}); err != nil || rep.Remaining != 0 {
		t.Fatalf("Check(-data) failed after concurrent online maintenance: err=%v rep=%+v", err, rep)
	}
}
