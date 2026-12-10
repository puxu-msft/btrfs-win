//go:build windows

package winfsp

import (
	"bytes"
	"encoding/json"
	"sync"
	"testing"
	"unicode/utf16"
	"unsafe"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

func TestOptionDFspFileSystemABISizeAndGate(t *testing.T) {
	if sz := unsafe.Sizeof(FspFileSystem{}); sz != 792 {
		t.Fatalf("sizeof(FspFileSystem) = %d, want 792", sz)
	}
	if api, err := loadWinFsp(); err == nil {
		if api.serviceVersion >= 0x00020000 && api.serviceVersion < 0x00030000 && !api.liveUpgradeSupported {
			t.Fatalf("expected WinFsp 2.x ABI gate to pass, fallback=%q", api.liveUpgradeFallbackReason)
		}
	}
}

func TestExportImportOpenHandlesPreservesGrantedAccess(t *testing.T) {
	h1 := &Host{
		handles:    make(map[uintptr]*openHandle),
		nodesByIno: make(map[nodeKey]*openHandle),
	}
	h1.handles[7] = &openHandle{
		id:            7,
		refCount:      2,
		grantedAccess: winAccessReadMask | winAccessWriteMask,
		path:          "/reflink_src.bin",
		name:          "reflink_src.bin",
		subvolID:      5,
		ino:           300,
	}
	h1.nextHandle = 7

	exported, nextID := h1.ExportOpenHandles()
	if len(exported) != 1 || nextID != 7 || exported[0].GrantedAccess != (winAccessReadMask|winAccessWriteMask) {
		t.Fatalf("unexpected exported handle: %+v nextID=%d", exported, nextID)
	}

	h2 := &Host{
		handles:    make(map[uintptr]*openHandle),
		nodesByIno: make(map[nodeKey]*openHandle),
	}
	h2.ImportOpenHandles(exported, nextID)
	restored, ok := h2.getHandle(7)
	if !ok {
		t.Fatal("restored handle 7 not found")
	}
	if restored.grantedAccess != (winAccessReadMask | winAccessWriteMask) {
		t.Fatalf("grantedAccess lost across Export/Import: got 0x%x want 0x%x",
			restored.grantedAccess, winAccessReadMask|winAccessWriteMask)
	}
}

func TestOpGuardBypassPolicyAndFlushReqABI(t *testing.T) {
	if sz := unsafe.Sizeof(fspTransactFlushReq{}); sz != 32 {
		t.Fatalf("sizeof(fspTransactFlushReq) = %d, want 32", sz)
	}
	if off := unsafe.Offsetof(fspTransactFlushReq{}.UserContext); off != 16 {
		t.Fatalf("offsetof(fspTransactFlushReq.UserContext) = %d, want 16", off)
	}
	if off := unsafe.Offsetof(fspTransactFlushReq{}.UserContext2); off != 24 {
		t.Fatalf("offsetof(fspTransactFlushReq.UserContext2) = %d, want 24", off)
	}

	cases := []struct {
		name     string
		kind     uint32
		reqBytes uint32
		uc1, uc2 uint64
		want     bool
	}{
		{"read", transactKindRead, 64, 1, 0, true},
		{"write", transactKindWrite, 64, 1, 0, true},
		{"flush_user_ctx1", transactKindFlushBuffers, 32, 7, 0, true},
		{"flush_user_ctx2", transactKindFlushBuffers, 32, 0, 9, true},
		{"flush_both_ctx", transactKindFlushBuffers, 64, 7, 9, true},
		{"flush_volume_level_keeps_guard", transactKindFlushBuffers, 32, 0, 0, false},
		{"flush_short_req_keeps_guard", transactKindFlushBuffers, 16, 7, 9, false},
		{"create_keeps_guard", 1, 64, 0, 0, false},
		{"cleanup_keeps_guard", 3, 64, 7, 0, false},
		{"close_keeps_guard", 4, 64, 7, 0, false},
		{"set_info_rename_keeps_guard", 8, 64, 7, 0, false},
		{"query_dir_keeps_guard", 14, 64, 7, 0, false},
	}
	for _, tc := range cases {
		if got := shouldBypassOpGuard(tc.kind, tc.reqBytes, tc.uc1, tc.uc2); got != tc.want {
			t.Fatalf("case %s: shouldBypassOpGuard(%d, %d, %d, %d) = %v, want %v",
				tc.name, tc.kind, tc.reqBytes, tc.uc1, tc.uc2, got, tc.want)
		}
	}
}

// TestConcurrentReadWriteFlushWithRenameCleanupAndMetricsNoRace verifies that cbRead, cbWrite,
// and handle-based cbFlush execute safely WITHOUT WinFsp's OpGuardLock while cbRename, cbCleanup,
// cbGetFileInfo, and cbGetSecurity run concurrently, and that metrics.json includes full
// cb_get_file_info_*, cb_get_security_*, and read.* breakdown fields.
func TestConcurrentReadWriteFlushWithRenameCleanupAndMetricsNoRace(t *testing.T) {
	raw := make([]byte, 64*1024*1024)
	mem := blockdev.NewMemoryDevice(raw, 4096, false)
	mk := btrfs.DefaultMkfsOptions()
	mk.CsumType = btrfs.CsumTypeBlake2
	if _, err := btrfs.Format([]blockdev.Device{mem}, mk); err != nil {
		t.Fatal(err)
	}
	fs, err := btrfs.OpenWithFSOptions(mem, btrfs.ResolveFSOptions(btrfs.ResolveOptionsInput{
		PostSbSync:      btrfs.PostSbSyncOnFlush,
		DirtyMB:         2,
		FlushIntervalMs: 25,
	}))
	if err != nil {
		t.Fatal(err)
	}
	defer fs.Close()

	sd, err := buildDefaultSD()
	if err != nil {
		t.Fatal(err)
	}

	fiLive, err := fs.CreateFileReturnInfo("/live.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := fs.WriteAtByInoReturnInfo(fiLive.SubvolID, fiLive.Ino, "live.bin", bytes.Repeat([]byte{0x33}, 128*1024), 0); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	const fakeFsPtr uintptr = 0x55AA1234
	h := &Host{
		fs:         fs,
		dev:        mem,
		sectorSize: 4096,
		defaultSD:  sd,
		handles:    make(map[uintptr]*openHandle),
		nodesByIno: make(map[nodeKey]*openHandle),
	}
	h.caseCache = NewDirCaseCache(&h.metrics, 64, 1024)
	activeHosts.Store(fakeFsPtr, h)
	defer activeHosts.Delete(fakeFsPtr)

	liveCtx := h.allocHandle("/live.bin", fiLive, "", winAccessReadMask|winAccessWriteMask)

	// Allocate all callback ABI buffers in native non-Go memory (VirtualAlloc) so uintptr
	// parameters passed to cPtr never reference movable Go goroutine stacks.
	allocNative := func(sz uintptr) uintptr {
		t.Helper()
		p, err := allocNativeZeroed(sz)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { freeNative(p) })
		return p
	}
	allocNativeUTF16 := func(s string) uintptr {
		t.Helper()
		u := utf16.Encode([]rune(s))
		u = append(u, 0)
		p := allocNative(uintptr(len(u) * 2))
		dst := unsafe.Slice(cPtr[uint16](p), len(u))
		copy(dst, u)
		return p
	}

	const ioLen = 16 * 1024
	wBufPtr := allocNative(ioLen)
	wSlice := unsafe.Slice(cPtr[byte](wBufPtr), ioLen)
	for i := range wSlice {
		wSlice[i] = 0x5A
	}
	wTransPtr := allocNative(unsafe.Sizeof(uint32(0)))
	wFiPtr := allocNative(unsafe.Sizeof(FileInfo{}))

	rBufPtr := allocNative(ioLen)
	rTransPtr := allocNative(unsafe.Sizeof(uint32(0)))

	fFiPtr := allocNative(unsafe.Sizeof(FileInfo{}))

	aPtr := allocNativeUTF16(`\live.bin`)
	bPtr := allocNativeUTF16(`\live_moved.bin`)

	gFiPtr := allocNative(unsafe.Sizeof(FileInfo{}))
	sdOutPtr := allocNative(256)
	sdSzPtr := allocNative(unsafe.Sizeof(uintptr(0)))

	var wg sync.WaitGroup
	// 1. Concurrent cbWrite (no OpGuardLock)
	wg.Add(1)
	go func() {
		defer wg.Done()
		for i := 0; i < 40; i++ {
			st := cbWrite(fakeFsPtr, liveCtx, wBufPtr, uintptr((i%4)*ioLen), ioLen, 0, 0, wTransPtr, wFiPtr)
			if uint32(st) != StatusSuccess {
				t.Errorf("cbWrite iter %d failed: 0x%x", i, uint32(st))
				return
			}
			if got := *cPtr[uint32](wTransPtr); got != ioLen {
				t.Errorf("cbWrite iter %d transferred=%d want %d", i, got, ioLen)
				return
			}
		}
	}()

	// 2. Concurrent cbRead (no OpGuardLock)
	wg.Add(1)
	go func() {
		defer wg.Done()
		rSlice := unsafe.Slice(cPtr[byte](rBufPtr), ioLen)
		for i := 0; i < 40; i++ {
			st := cbRead(fakeFsPtr, liveCtx, rBufPtr, 0, ioLen, rTransPtr)
			if uint32(st) != StatusSuccess {
				t.Errorf("cbRead iter %d failed: 0x%x", i, uint32(st))
				return
			}
			if got := *cPtr[uint32](rTransPtr); got != ioLen {
				t.Errorf("cbRead iter %d transferred=%d want %d", i, got, ioLen)
				return
			}
			if rSlice[0] != 0x33 && rSlice[0] != 0x5A {
				t.Errorf("cbRead iter %d unexpected byte 0x%02x", i, rSlice[0])
				return
			}
		}
	}()

	// 3. Concurrent handle-based cbFlush (no OpGuardLock)
	wg.Add(1)
	go func() {
		defer wg.Done()
		for i := 0; i < 15; i++ {
			st := cbFlush(fakeFsPtr, liveCtx, fFiPtr)
			if uint32(st) != StatusSuccess {
				t.Errorf("cbFlush iter %d failed: 0x%x", i, uint32(st))
				return
			}
		}
	}()

	// 4. Concurrent cbRename toggling /live.bin <-> /live_moved.bin (mutates oh.path/oh.name concurrently!)
	wg.Add(1)
	go func() {
		defer wg.Done()
		for i := 0; i < 20; i++ {
			if i%2 == 0 {
				if st := cbRename(fakeFsPtr, liveCtx, aPtr, bPtr, 1); uint32(st) != StatusSuccess {
					t.Errorf("cbRename a->b iter %d failed: 0x%x", i, uint32(st))
					return
				}
			} else {
				if st := cbRename(fakeFsPtr, liveCtx, bPtr, aPtr, 1); uint32(st) != StatusSuccess {
					t.Errorf("cbRename b->a iter %d failed: 0x%x", i, uint32(st))
					return
				}
			}
		}
	}()

	// 5. Concurrent cbGetFileInfo + cbGetSecurity + cbCleanup (archive bit)
	wg.Add(1)
	go func() {
		defer wg.Done()
		for i := 0; i < 30; i++ {
			if st := cbGetFileInfo(fakeFsPtr, liveCtx, gFiPtr); uint32(st) != StatusSuccess {
				t.Errorf("cbGetFileInfo iter %d failed: 0x%x", i, uint32(st))
				return
			}
			*cPtr[uintptr](sdSzPtr) = 256
			if st := cbGetSecurity(fakeFsPtr, liveCtx, sdOutPtr, sdSzPtr); uint32(st) != StatusSuccess {
				t.Errorf("cbGetSecurity iter %d failed: 0x%x", i, uint32(st))
				return
			}
			if *cPtr[uintptr](sdSzPtr) < 20 {
				t.Errorf("cbGetSecurity iter %d returned short SD len=%d", i, *cPtr[uintptr](sdSzPtr))
				return
			}
			cbCleanup(fakeFsPtr, liveCtx, 0, uintptr(FspCleanupSetArchiveBit))
		}
	}()

	wg.Wait()

	if h.metrics.GetFileInfoCalls.Load() != 30 {
		t.Fatalf("GetFileInfoCalls = %d, want 30", h.metrics.GetFileInfoCalls.Load())
	}
	if h.metrics.GetSecurityCalls.Load() != 30 {
		t.Fatalf("GetSecurityCalls = %d, want 30", h.metrics.GetSecurityCalls.Load())
	}

	rawJSON, err := btrfs.SerializeMetricsSnapshotJSON(fs, fs.DeviceSet(), &h.metrics, nil)
	if err != nil {
		t.Fatal(err)
	}
	var doc map[string]any
	if err := json.Unmarshal(rawJSON, &doc); err != nil {
		t.Fatal(err)
	}
	wf := doc["winfsp"].(map[string]any)
	for _, key := range []string{"cb_get_file_info_calls", "cb_get_file_info_us", "cb_get_security_calls", "cb_get_security_us"} {
		if _, ok := wf[key]; !ok {
			t.Fatalf("metrics.json winfsp missing key %q", key)
		}
	}
	if int64(wf["cb_get_file_info_calls"].(float64)) != 30 || int64(wf["cb_get_security_calls"].(float64)) != 30 {
		t.Fatalf("unexpected winfsp callback call counts in metrics.json: %v", wf)
	}
	rd, ok := doc["read"].(map[string]any)
	if !ok {
		t.Fatalf("metrics.json missing 'read' section")
	}
	for _, key := range []string{"read_csum_lookup_us", "read_dev_io_us", "read_verify_us"} {
		if _, ok := rd[key]; !ok {
			t.Fatalf("metrics.json read section missing key %q", key)
		}
	}
}
