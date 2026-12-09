package winfsp

import (
	"bytes"
	"context"
	"fmt"
	"runtime"
	"testing"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

func TestDirCaseCacheCollisionsStampInvalidationAndLRU(t *testing.T) {
	metrics := &btrfs.WinFspMetrics{}
	cache := NewDirCaseCache(metrics, 2, 10)

	stamp1 := btrfs.DirStamp{InodeGen: 1, Sequence: 10, Size: 20}
	scans := 0
	scanFn := func() ([]string, error) {
		scans++
		return []string{"Foo", "foo", "Bar.txt"}, nil
	}

	// First lookup misses and scans once; exact collision match ("foo" vs "Foo") must work.
	m, ok, err := cache.LookupOrLoad(5, 256, stamp1, "foo", scanFn)
	if err != nil || !ok || m != "foo" {
		t.Fatalf("expected exact collision 'foo', got (%q, %v, %v)", m, ok, err)
	}
	m, ok, err = cache.LookupOrLoad(5, 256, stamp1, "Foo", scanFn)
	if err != nil || !ok || m != "Foo" {
		t.Fatalf("expected exact collision 'Foo', got (%q, %v, %v)", m, ok, err)
	}
	m, ok, err = cache.LookupOrLoad(5, 256, stamp1, "BAR.TXT", scanFn)
	if err != nil || !ok || m != "Bar.txt" {
		t.Fatalf("expected case-folded 'Bar.txt', got (%q, %v, %v)", m, ok, err)
	}
	if scans != 1 {
		t.Fatalf("expected 1 dir scan (cache hit on subsequent lookups), got %d", scans)
	}

	// Incremental add & remove primary collision ("Foo" removed -> "foo" promoted!)
	stamp2 := btrfs.DirStamp{InodeGen: 1, Sequence: 11, Size: 26}
	cache.OnEntryAdded(btrfs.DirMutationStamp{SubvolID: 5, DirIno: 256, PrevSeq: 10, NewStamp: stamp2}, "Baz")
	m, ok, err = cache.LookupOrLoad(5, 256, stamp2, "baz", scanFn)
	if err != nil || !ok || m != "Baz" || scans != 1 {
		t.Fatalf("incremental add failed: (%q, %v, %v, scans=%d)", m, ok, err, scans)
	}

	stamp3 := btrfs.DirStamp{InodeGen: 1, Sequence: 12, Size: 20}
	cache.OnEntryRemoved(btrfs.DirMutationStamp{SubvolID: 5, DirIno: 256, PrevSeq: 11, NewStamp: stamp3}, "Foo")
	m, ok, err = cache.LookupOrLoad(5, 256, stamp3, "FOO", scanFn)
	if err != nil || !ok || m != "foo" || scans != 1 {
		t.Fatalf("collision promotion after removing primary failed: (%q, %v, %v, scans=%d)", m, ok, err, scans)
	}

	// External DirStamp jump must automatically invalidate & rescan!
	stampExternal := btrfs.DirStamp{InodeGen: 1, Sequence: 99, Size: 40}
	_, _, err = cache.LookupOrLoad(5, 256, stampExternal, "bar.txt", scanFn)
	if err != nil || scans != 2 {
		t.Fatalf("expected auto-invalidation rescan on external stamp change, got scans=%d err=%v", scans, err)
	}

	// LRU eviction when maxDirs=2 is exceeded
	_, _, _ = cache.LookupOrLoad(5, 257, stamp1, "x", func() ([]string, error) { return []string{"a", "b"}, nil })
	_, _, _ = cache.LookupOrLoad(5, 258, stamp1, "x", func() ([]string, error) { return []string{"c", "d"}, nil })
	if cache.CachedDirCount() > 2 {
		t.Fatalf("expected CachedDirCount <= 2, got %d", cache.CachedDirCount())
	}
}

func TestLiveUpgradeTypesFramingAndPipeRoundTrip(t *testing.T) {
	if got := DefaultControlPipeName("u:"); got != "btrfs-win-ctrl-U" {
		t.Fatalf("DefaultControlPipeName(u:) = %q", got)
	}
	if got := DefaultControlPipeName(`U:\`); got != "btrfs-win-ctrl-U" {
		t.Fatalf("DefaultControlPipeName(U:\\) = %q", got)
	}
	if v, err := ParseFileInfoTimeoutMs("infinite"); err != nil || v != btrfs.FileInfoTimeoutInfinite {
		t.Fatalf("ParseFileInfoTimeoutMs(infinite) = (%d, %v)", v, err)
	}
	if v, err := ParseFileInfoTimeoutMs("2500"); err != nil || v != 2500 {
		t.Fatalf("ParseFileInfoTimeoutMs(2500) = (%d, %v)", v, err)
	}

	// Verify 12-field OpenHandleState + large (> 2 MiB) chunked frame round-trip.
	handles := make([]OpenHandleState, 12000)
	sName := "Zone.Identifier"
	sKey := "user.ads.zone.identifier"
	for i := range handles {
		handles[i] = OpenHandleState{
			ID:                int64(i + 1),
			Path:              fmt.Sprintf("/dir/file_%05d.bin", i),
			Name:              fmt.Sprintf("file_%05d.bin", i),
			SubvolID:          5,
			Ino:               uint64(256 + i),
			IsDir:             i == 0,
			IsSymlink:         i == 1,
			IsEmptySubvolStub: i == 2,
			StreamName:        &sName,
			StreamXattrKey:    &sKey,
			IsOrphaned:        i == 3,
			RefCount:          2,
			GrantedAccess:     0x0012019F,
		}
	}
	payload := &LiveUpgradeHandoffPayload{
		ProtocolVersion: LiveUpgradeProtocolVersion,
		OldPid:          12345,
		VolumeHandle:    0x100,
		MountHandle:     0x201, // preserve low bit 0!
		VolumeName:      `\Device\Volume{test}`,
		MountPoint:      "U:",
		VolumeLabel:     "TestVol",
		NextHandleID:    12001,
		Handles:         handles,
		Config: LiveUpgradeMountConfig{
			DeviceSpec:    `C:\Temp\test.vhdx`,
			MountPoint:    "U:",
			EnableStreams: true,
			Profile:       "ssd",
			PostSbSync:    "always",
		},
		RequestDetailedTiming: true,
	}

	rawJSON, err := MarshalHandoffPayload(payload)
	if err != nil {
		t.Fatal(err)
	}
	if len(rawJSON) <= 2*1024*1024 {
		t.Fatalf("expected > 2 MiB payload to test multi-chunk framing, got %d bytes", len(rawJSON))
	}

	var wire bytes.Buffer
	if err := WriteTakeoverRawFrame(&wire, rawJSON); err != nil {
		t.Fatal(err)
	}
	frame, err := ReadControlFrameBytes(&wire)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.HasPrefix(frame, takeoverPrefixBytes) {
		t.Fatal("missing TAKEOVER prefix")
	}
	decoded, err := UnmarshalHandoffPayload(frame[len(takeoverPrefixBytes):])
	if err != nil {
		t.Fatal(err)
	}
	if len(decoded.Handles) != len(handles) || decoded.MountHandle != 0x201 ||
		decoded.Handles[3].IsOrphaned != true || decoded.Handles[0].GrantedAccess != 0x0012019F ||
		decoded.Config.EffectivePostSbSync() != btrfs.PostSbSyncAlways {
		t.Fatalf("decoded payload mismatch: handles=%d mountHandle=0x%x granted=0x%x postSbSync=%q",
			len(decoded.Handles), decoded.MountHandle, decoded.Handles[0].GrantedAccess, decoded.Config.PostSbSync)
	}
	// Verify ApplyOverrides propagates OverridePostSbSync and legacy empty string defaults to always.
	overrideMode := "on-flush"
	overridden := decoded.Config.ApplyOverrides(&LiveUpgradeHandoffRequest{OverridePostSbSync: &overrideMode}, "U:")
	if overridden.EffectivePostSbSync() != btrfs.PostSbSyncOnFlush || overridden.BuildFSOptions(nil).PostSbSync != btrfs.PostSbSyncOnFlush {
		t.Fatalf("OverridePostSbSync failed: cfg=%+v", overridden)
	}
	legacy := LiveUpgradeMountConfig{}
	if legacy.EffectivePostSbSync() != btrfs.PostSbSyncAlways {
		t.Fatalf("legacy empty PostSbSync did not default to always: %v", legacy.EffectivePostSbSync())
	}

	// Windows-only: verify real NamedPipe round-trip.
	if runtime.GOOS == "windows" {
		pipeName := fmt.Sprintf("btrfs-win-go-unit-%d", time.Now().UnixNano())
		srv, err := CreateControlPipeServer(pipeName)
		if err != nil {
			t.Fatal(err)
		}
		defer srv.Close()

		done := make(chan error, 1)
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			if err := srv.WaitForConnection(ctx); err != nil {
				done <- err
				return
			}
			got, err := ReadControlFrameBytes(srv)
			if err != nil {
				done <- err
				return
			}
			if !bytes.Equal(got[len(takeoverPrefixBytes):], rawJSON) {
				done <- fmt.Errorf("named pipe payload mismatch (%d vs %d)", len(got), len(rawJSON))
				return
			}
			done <- WriteControlFrame(srv, "OK\t99999")
		}()

		cli, err := ConnectControlPipeClient(pipeName, 5*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		defer cli.Close()
		if err := WriteTakeoverRawFrame(cli, rawJSON); err != nil {
			t.Fatal(err)
		}
		reply, ok, err := ReadControlFrame(cli)
		if err != nil || !ok || reply != "OK\t99999" {
			t.Fatalf("unexpected pipe reply: (%q, %v, %v)", reply, ok, err)
		}
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	}
}

func TestControlPipeReadCancellationAndDeadline(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("Windows NamedPipe OVERLAPPED cancellation test")
	}
	pipeName := fmt.Sprintf("btrfs-win-go-cancel-%d", time.Now().UnixNano())
	srv, err := CreateControlPipeServer(pipeName)
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()

	connDone := make(chan error, 1)
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		connDone <- srv.WaitForConnection(ctx)
	}()

	cli, err := ConnectControlPipeClient(pipeName, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer cli.Close()
	if err := <-connDone; err != nil {
		t.Fatal(err)
	}

	// Server stalls without writing; client Read with 100ms deadline must abort cleanly via CancelIoEx!
	cli.SetDeadline(time.Now().Add(100 * time.Millisecond))
	t0 := time.Now()
	_, _, rerr := ReadControlFrame(cli)
	dt := time.Since(t0)
	if rerr == nil {
		t.Fatal("expected deadline error on stalled pipe Read")
	}
	if dt > 2*time.Second {
		t.Fatalf("stalled pipe Read took too long to cancel: %v", dt)
	}

	// Context cancellation on server Read when client stays silent.
	ctx, cancel := context.WithCancel(context.Background())
	srv.SetContext(ctx)
	go func() {
		time.Sleep(60 * time.Millisecond)
		cancel()
	}()
	t1 := time.Now()
	_, _, serr := ReadControlFrame(srv)
	if serr == nil {
		t.Fatal("expected context cancellation error on stalled server Read")
	}
	if time.Since(t1) > 2*time.Second {
		t.Fatalf("cancelled server Read took too long: %v", time.Since(t1))
	}
}
