//go:build windows

package winfsp

import (
	"testing"
	"unsafe"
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
