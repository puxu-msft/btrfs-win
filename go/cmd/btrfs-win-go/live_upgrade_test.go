package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
	"github.com/puxu/btrfs-win/go/pkg/winfsp"
)

// Regression test for P0 race: main exit ctx being cancelled during HANDOFF must NOT abort
// delivery of the HANDOFF response frame back to cmdUpgrade.
func TestWriteControlResponseDetachedSurvivesCanceledMainCtx(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("Windows NamedPipe live-upgrade control test")
	}

	pipeName := fmt.Sprintf("btrfs-win-go-p0-detached-%d", time.Now().UnixNano())
	srv, err := winfsp.CreateControlPipeServer(pipeName)
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()

	mainCtx, mainCancel := context.WithCancel(context.Background())
	defer mainCancel()

	srvErrCh := make(chan error, 1)
	go func() {
		if err := srv.WaitForConnection(mainCtx); err != nil {
			srvErrCh <- err
			return
		}
		// Simulate runMountedHostLoop binding mainCtx before reading HANDOFF request.
		srv.SetContext(mainCtx)
		srv.SetDeadline(time.Now().Add(5 * time.Second))
		msg, ok, err := winfsp.ReadControlFrame(srv)
		if err != nil || !ok || msg != "HANDOFF\t{}" {
			srvErrCh <- fmt.Errorf("unexpected server read: (%q, %v, %v)", msg, ok, err)
			return
		}

		// Simulate main exit ctx getting cancelled BEFORE the HANDOFF response is written!
		mainCancel()

		respBytes, err := winfsp.MarshalHandoffResponse(&winfsp.LiveUpgradeHandoffResponse{
			Succeeded:          true,
			OldPid:             1001,
			NewPid:             2002,
			HandlesTransferred: 42,
			HasDetailedTimings: true,
			TotalMs:            12.5,
		})
		if err != nil {
			srvErrCh <- err
			return
		}
		srvErrCh <- writeControlResponseDetached(srv, string(respBytes), 5*time.Second)
	}()

	cli, err := winfsp.ConnectControlPipeClient(pipeName, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer cli.Close()
	cli.SetDeadline(time.Now().Add(5 * time.Second))

	if err := winfsp.WriteControlFrame(cli, "HANDOFF\t{}"); err != nil {
		t.Fatal(err)
	}
	rawResp, ok, err := winfsp.ReadControlFrame(cli)
	if err != nil || !ok {
		t.Fatalf("client failed to read HANDOFF response after mainCtx cancel: ok=%v err=%v", ok, err)
	}
	if err := <-srvErrCh; err != nil {
		t.Fatalf("writeControlResponseDetached failed: %v", err)
	}
	resp, err := winfsp.UnmarshalHandoffResponse([]byte(rawResp))
	if err != nil {
		t.Fatal(err)
	}
	if !resp.Succeeded || resp.OldPid != 1001 || resp.NewPid != 2002 || resp.HandlesTransferred != 42 {
		t.Fatalf("unexpected decoded HANDOFF response: %+v", resp)
	}
}

// Regression test for P0 safeguard: when old process closes control pipe without sending HANDOFF
// response, probeControlPipeOwnerAfterHandoffError distinguishes standby takeover vs old-process rollback.
func TestProbeControlPipeOwnerAfterHandoffError(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("Windows NamedPipe live-upgrade control test")
	}

	const oldPid = 11111
	const standbyPid = 22222

	t.Run("standby_took_over", func(t *testing.T) {
		pipeName := fmt.Sprintf("btrfs-win-go-p0-probe-new-%d", time.Now().UnixNano())
		done := make(chan error, 1)
		go func() {
			// Delay slightly to mimic standby waiting for old process exit before creating pipe.
			time.Sleep(120 * time.Millisecond)
			srv, err := winfsp.CreateControlPipeServer(pipeName)
			if err != nil {
				done <- err
				return
			}
			defer srv.Close()
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			if err := srv.WaitForConnection(ctx); err != nil {
				done <- err
				return
			}
			msg, ok, err := winfsp.ReadControlFrame(srv)
			if err != nil || !ok || msg != "STATUS" {
				done <- fmt.Errorf("expected STATUS, got (%q, %v, %v)", msg, ok, err)
				return
			}
			b, _ := winfsp.MarshalStatusResponse(&winfsp.LiveUpgradeStatusResponse{
				Pid:               standbyPid,
				MountPoint:        "S:",
				ControlPipe:       pipeName,
				LiveUpgradeActive: true,
				LastTakeover: &winfsp.StandbyTakeoverTimings{
					HandlesTransferred: 77,
					PayloadBytes:       8192,
					StandbyVhdxOpenMs:  1.5,
				},
			})
			done <- winfsp.WriteControlFrame(srv, "OK\t"+string(b))
		}()

		st, tookOver, activeOld := probeControlPipeOwnerAfterHandoffError(pipeName, standbyPid, oldPid, 3*time.Second)
		if err := <-done; err != nil {
			t.Fatal(err)
		}
		if !tookOver || activeOld || st == nil || st.Pid != standbyPid || st.LastTakeover == nil || st.LastTakeover.HandlesTransferred != 77 {
			t.Fatalf("expected standby takeover confirmation, got tookOver=%v activeOld=%v st=%+v", tookOver, activeOld, st)
		}
	})

	t.Run("old_process_rolled_back", func(t *testing.T) {
		pipeName := fmt.Sprintf("btrfs-win-go-p0-probe-old-%d", time.Now().UnixNano())
		done := make(chan error, 1)
		go func() {
			srv, err := winfsp.CreateControlPipeServer(pipeName)
			if err != nil {
				done <- err
				return
			}
			defer srv.Close()
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			if err := srv.WaitForConnection(ctx); err != nil {
				done <- err
				return
			}
			_, _, _ = winfsp.ReadControlFrame(srv)
			b, _ := winfsp.MarshalStatusResponse(&winfsp.LiveUpgradeStatusResponse{
				Pid:               oldPid,
				MountPoint:        "S:",
				ControlPipe:       pipeName,
				LiveUpgradeActive: true,
			})
			done <- winfsp.WriteControlFrame(srv, "OK\t"+string(b))
		}()

		st, tookOver, activeOld := probeControlPipeOwnerAfterHandoffError(pipeName, standbyPid, oldPid, 3*time.Second)
		if err := <-done; err != nil {
			t.Fatal(err)
		}
		if tookOver || !activeOld || st == nil || st.Pid != oldPid {
			t.Fatalf("expected activeOld=true tookOver=false pid=%d, got tookOver=%v activeOld=%v st=%+v", oldPid, tookOver, activeOld, st)
		}
	})
}

func TestUpgradeOverridesHandshakeValidatesAckAndPostSbSync(t *testing.T) {
	// 1. Verify resolveExpectedUpgradePostSbSync covers explicit override, inherited status, and default "always".
	ovOnFlush := "on-flush"
	ovAlways := "ALWAYS"
	if got := resolveExpectedUpgradePostSbSync(&winfsp.LiveUpgradeHandoffRequest{OverridePostSbSync: &ovOnFlush}, &winfsp.LiveUpgradeStatusResponse{PostSbSync: "always"}); got != "on-flush" {
		t.Fatalf("explicit override: got %q want on-flush", got)
	}
	if got := resolveExpectedUpgradePostSbSync(&winfsp.LiveUpgradeHandoffRequest{OverridePostSbSync: &ovAlways}, &winfsp.LiveUpgradeStatusResponse{PostSbSync: "on-flush"}); got != "always" {
		t.Fatalf("explicit uppercase override: got %q want always", got)
	}
	if got := resolveExpectedUpgradePostSbSync(&winfsp.LiveUpgradeHandoffRequest{}, &winfsp.LiveUpgradeStatusResponse{PostSbSync: "always"}); got != "always" {
		t.Fatalf("inherited always: got %q want always", got)
	}
	if got := resolveExpectedUpgradePostSbSync(&winfsp.LiveUpgradeHandoffRequest{}, &winfsp.LiveUpgradeStatusResponse{}); got != "always" {
		t.Fatalf("default fallback: got %q want always", got)
	}

	// 2. Verify sendAndValidateStandbyOverrides over real duplex pipes for all ACK/failure cases
	//    AND verify wire payload always carries resolved overridePostSbSync even when req had nil (inherited).
	runCase := func(name string, serverReply string, closeWithoutReply bool, passNilOverride bool, expected string, wantErrSubstr string) {
		t.Run(name, func(t *testing.T) {
			c1, c2 := net.Pipe()
			defer c1.Close()
			defer c2.Close()

			wireErrCh := make(chan error, 1)
			go func() {
				defer c2.Close()
				msg, ok, err := winfsp.ReadControlFrame(c2)
				if err != nil || !ok || !strings.HasPrefix(msg, "OVERRIDES\t") {
					wireErrCh <- fmt.Errorf("missing OVERRIDES prefix: %q (%v)", msg, err)
					return
				}
				parsedReq, uerr := winfsp.UnmarshalHandoffRequest([]byte(msg[len("OVERRIDES\t"):]))
				if uerr != nil {
					wireErrCh <- uerr
					return
				}
				if parsedReq.OverridePostSbSync == nil || *parsedReq.OverridePostSbSync != expected {
					wireErrCh <- fmt.Errorf("wire OVERRIDES did not send resolved overridePostSbSync=%q: got %+v", expected, parsedReq.OverridePostSbSync)
					return
				}
				wireErrCh <- nil
				if closeWithoutReply {
					return
				}
				_ = winfsp.WriteControlFrame(c2, serverReply)
			}()

			req := &winfsp.LiveUpgradeHandoffRequest{TargetPid: 4242}
			if !passNilOverride && expected != "" {
				v := expected
				req.OverridePostSbSync = &v
			}
			err := sendAndValidateStandbyOverrides(c1, req, expected)
			if werr := <-wireErrCh; werr != nil {
				t.Fatalf("wire verification failed: %v", werr)
			}
			if wantErrSubstr == "" {
				if err != nil {
					t.Fatalf("expected success, got error: %v", err)
				}
			} else {
				if err == nil || !strings.Contains(err.Error(), wantErrSubstr) {
					t.Fatalf("expected error containing %q, got %v", wantErrSubstr, err)
				}
			}
		})
	}

	runCase("confirm_explicit_always", "OK\tpost_sb_sync=always", false, false, "always", "")
	runCase("confirm_inherited_always", "OK\tpost_sb_sync=always", false, true, "always", "")
	runCase("confirm_explicit_on_flush", "OK\tpost_sb_sync=on-flush", false, false, "on-flush", "")
	runCase("confirm_inherited_on_flush", "OK\tpost_sb_sync=on-flush", false, true, "on-flush", "")
	runCase("reject_err_reply", "ERR\tinvalid override", false, false, "always", "rejected OVERRIDES")
	runCase("reject_eof", "", true, false, "always", "read OVERRIDES ACK failed")
	runCase("reject_bare_ok", "OK", false, true, "always", `did not match required "OK\tpost_sb_sync=always"`)
	runCase("reject_legacy_capability_token", "OK\tPOST_SB_SYNC", false, true, "always", `did not match required "OK\tpost_sb_sync=always"`)
	runCase("reject_inherit_ack", "OK\tpost_sb_sync=inherit", false, true, "always", `did not match required "OK\tpost_sb_sync=always"`)
	runCase("reject_mismatched_policy", "OK\tpost_sb_sync=on-flush", false, false, "always", `did not match required "OK\tpost_sb_sync=always"`)
	runCase("reject_extra_trailing_tokens", "OK\tpost_sb_sync=always\textra=1", false, false, "always", `did not match required "OK\tpost_sb_sync=always"`)
}

// TestMountSessionHandoffAndRollbackTransitions exercises mountSession's replaceable engine
// ownership and state transitions (Active -> Draining -> HandedOff / Active / Closed) without
// requiring a live WinFsp kernel mount.
func TestMountSessionHandoffAndRollbackTransitions(t *testing.T) {
	newTestSession := func() (*mountSession, *btrfs.FS, *btrfs.DeviceSet, *[]string) {
		fs1 := &btrfs.FS{}
		ds1 := &btrfs.DeviceSet{}
		var steps []string
		sess := newMountSession(nil, ds1, fs1, winfsp.LiveUpgradeMountConfig{
			MountPoint:  "U:",
			DeviceSpec:  `C:\Temp\unit.vhdx`,
			ControlPipe: "btrfs-win-ctrl-U",
			PostSbSync:  "always",
		}, nil)
		sess.ops = mountSessionOps{
			liveUpgradeActive:  func() bool { return true },
			duplicateHandles:   func(uint32) (int64, int64, error) { steps = append(steps, "dup"); return 0x10, 0x21, nil },
			drainHost:          func() error { steps = append(steps, "drain"); return nil },
			exportHandles:      func() ([]winfsp.OpenHandleState, int64) { return []winfsp.OpenHandleState{{ID: 1, Path: "/a"}}, 2 },
			kernelVolumeName:   func() string { return `\Device\Volume{unit}` },
			currentVolumeLabel: func() string { return "UNIT" },
			completeDetach:     func() { steps = append(steps, "detach") },
			resumeAfterRollback: func(fs *btrfs.FS) error {
				steps = append(steps, "resume")
				return nil
			},
			stopHost:    func() error { steps = append(steps, "stopHost"); return nil },
			syncFS:      func(fs *btrfs.FS) error { steps = append(steps, "syncFS"); return nil },
			closeFS:     func(fs *btrfs.FS) error { steps = append(steps, "closeFS"); return nil },
			closeDS:     func(ds *btrfs.DeviceSet) error { steps = append(steps, "closeDS"); return nil },
			quitStandby: func(pipe string) { steps = append(steps, "quitStandby:"+pipe) },
			writeMetrics: func(fs *btrfs.FS, ds *btrfs.DeviceSet) {
				steps = append(steps, "metrics")
			},
		}
		return sess, fs1, ds1, &steps
	}

	t.Run("handoff_success_detaches_and_skips_unmount_close", func(t *testing.T) {
		sess, _, _, steps := newTestSession()
		sess.ops.sendTakeover = func(pipe string, payload []byte) (string, float64, error) {
			*steps = append(*steps, "takeover:"+pipe)
			return "OK\t9876", 1.25, nil
		}

		resp := sess.ExecuteLiveHandoff(&winfsp.LiveUpgradeHandoffRequest{
			TakeoverPipe: "pipe-ok",
			TargetPid:    9876,
		})
		if !resp.Succeeded || resp.RolledBack || resp.NewPid != 9876 || resp.HandlesTransferred != 1 {
			t.Fatalf("unexpected success response: %+v", resp)
		}
		if sess.State() != mountSessionHandedOff || !sess.WasHandedOff() {
			t.Fatalf("expected state=HandedOff, got %v", sess.State())
		}
		if sess.activeFS != nil || sess.activeDS != nil {
			t.Fatalf("expected activeFS/activeDS nil after handoff")
		}
		// Second handoff attempt on already-handed-off session must be rejected immediately.
		dupResp := sess.ExecuteLiveHandoff(&winfsp.LiveUpgradeHandoffRequest{TakeoverPipe: "pipe-dup", TargetPid: 1111})
		if dupResp.Succeeded || !strings.Contains(dupResp.Error, "not active") {
			t.Fatalf("expected rejection on handed-off session, got %+v", dupResp)
		}
		// ShutdownOnUnmount after handoff must NOT stop host or double-close engine.
		if err := sess.ShutdownOnUnmount(nil); err != nil {
			t.Fatalf("ShutdownOnUnmount after handoff failed: %v", err)
		}
		want := []string{"dup", "drain", "syncFS", "closeFS", "closeDS", "takeover:pipe-ok", "detach"}
		if !slices.Equal(*steps, want) {
			t.Fatalf("step order mismatch:\n got: %v\nwant: %v", *steps, want)
		}
	})

	t.Run("takeover_failure_reopens_replaces_engine_and_resumes_metrics", func(t *testing.T) {
		sess, fs1, ds1, steps := newTestSession()
		fs2 := &btrfs.FS{}
		ds2 := &btrfs.DeviceSet{}
		var resumedFS, closedFS *btrfs.FS
		var closedDS *btrfs.DeviceSet

		sess.ops.sendTakeover = func(pipe string, payload []byte) (string, float64, error) {
			*steps = append(*steps, "takeover_fail")
			return "ERR\tsimulated failure", 0.5, nil
		}
		sess.ops.openEngine = func(cfg winfsp.LiveUpgradeMountConfig, evLog *btrfs.EventLog) (*btrfs.DeviceSet, *btrfs.FS, error) {
			*steps = append(*steps, "reopen")
			return ds2, fs2, nil
		}
		sess.ops.resumeAfterRollback = func(fs *btrfs.FS) error {
			resumedFS = fs
			*steps = append(*steps, "resume")
			return nil
		}
		sess.ops.closeFS = func(fs *btrfs.FS) error {
			closedFS = fs
			*steps = append(*steps, "closeFS")
			return nil
		}
		sess.ops.closeDS = func(ds *btrfs.DeviceSet) error {
			closedDS = ds
			*steps = append(*steps, "closeDS")
			return nil
		}

		resp := sess.ExecuteLiveHandoff(&winfsp.LiveUpgradeHandoffRequest{
			TakeoverPipe:    "pipe-rb",
			TargetPid:       7777,
			SimulateFailure: true,
		})
		if resp.Succeeded || !resp.RolledBack || !strings.Contains(resp.Error, "simulated failure") {
			t.Fatalf("unexpected rollback response: %+v", resp)
		}
		if sess.State() != mountSessionActive || sess.WasHandedOff() {
			t.Fatalf("expected restored Active state, got %v", sess.State())
		}
		if resumedFS != fs2 || sess.activeFS != fs2 || sess.activeDS != ds2 || sess.activeFS == fs1 || sess.activeDS == ds1 {
			t.Fatalf("expected activeFS/activeDS swapped to reopened instances")
		}
		if sess.metricsPaused.Load() {
			t.Fatalf("expected metricsPaused cleared after rollback")
		}
		// Subsequent ShutdownOnUnmount MUST close the newly reopened engine (fs2, ds2).
		if err := sess.ShutdownOnUnmount(nil); err != nil {
			t.Fatalf("ShutdownOnUnmount after rollback failed: %v", err)
		}
		if closedFS != fs2 || closedDS != ds2 || sess.State() != mountSessionClosed {
			t.Fatalf("expected unmount to close reopened engine (fs2, ds2) and set state=Closed")
		}
	})

	t.Run("flush_error_aborts_before_takeover_quits_standby_and_resumes_live_fs", func(t *testing.T) {
		sess, fs1, ds1, steps := newTestSession()
		var resumedFS *btrfs.FS
		sess.ops.syncFS = func(fs *btrfs.FS) error {
			*steps = append(*steps, "syncFS_err")
			return errors.New("disk I/O failure")
		}
		sess.ops.resumeAfterRollback = func(fs *btrfs.FS) error {
			resumedFS = fs
			*steps = append(*steps, "resume")
			return nil
		}
		sess.ops.sendTakeover = func(string, []byte) (string, float64, error) {
			t.Fatal("sendTakeover MUST NOT be called after fs.Sync failure")
			return "", 0, nil
		}

		resp := sess.ExecuteLiveHandoff(&winfsp.LiveUpgradeHandoffRequest{
			TakeoverPipe: "pipe-sync-fail",
			TargetPid:    5555,
		})
		if resp.Succeeded || !resp.RolledBack || !strings.Contains(resp.Error, "disk I/O failure") {
			t.Fatalf("unexpected flush-failure response: %+v", resp)
		}
		if sess.State() != mountSessionActive || resumedFS != fs1 || sess.activeFS != fs1 || sess.activeDS != ds1 {
			t.Fatalf("expected still-open fs1/ds1 preserved and resumed on sync error")
		}
		if sess.metricsPaused.Load() {
			t.Fatalf("expected metricsPaused restored to false after sync-error rollback")
		}
		want := []string{"dup", "drain", "syncFS_err", "quitStandby:pipe-sync-fail", "resume"}
		if !slices.Equal(*steps, want) {
			t.Fatalf("step order mismatch:\n got: %v\nwant: %v", *steps, want)
		}
	})

	t.Run("drain_error_restores_active_without_closing_engine", func(t *testing.T) {
		sess, fs1, ds1, steps := newTestSession()
		sess.ops.drainHost = func() error {
			*steps = append(*steps, "drain_err")
			return errors.New("drain timeout")
		}
		resp := sess.ExecuteLiveHandoff(&winfsp.LiveUpgradeHandoffRequest{
			TakeoverPipe: "pipe-drain-fail",
			TargetPid:    4444,
		})
		if resp.Succeeded || resp.RolledBack || !strings.Contains(resp.Error, "drain timeout") {
			t.Fatalf("unexpected drain-error response: %+v", resp)
		}
		if sess.State() != mountSessionActive || sess.activeFS != fs1 || sess.activeDS != ds1 || sess.metricsPaused.Load() {
			t.Fatalf("expected Active state, untouched engine, and unpaused metrics after drain error")
		}
	})

	t.Run("unmount_waits_for_inflight_handoff_before_calling_stop_host", func(t *testing.T) {
		sess, _, _, steps := newTestSession()
		inTakeover := make(chan struct{})
		releaseTakeover := make(chan struct{})
		sess.ops.sendTakeover = func(pipe string, payload []byte) (string, float64, error) {
			close(inTakeover)
			<-releaseTakeover
			*steps = append(*steps, "takeover_done")
			return "OK\t8888", 0.5, nil
		}

		handoffDone := make(chan *winfsp.LiveUpgradeHandoffResponse, 1)
		go func() {
			handoffDone <- sess.ExecuteLiveHandoff(&winfsp.LiveUpgradeHandoffRequest{
				TakeoverPipe: "pipe-race-unmount",
				TargetPid:    8888,
			})
		}()

		<-inTakeover
		// Trigger ShutdownOnUnmount while handoff is actively Draining/transferring:
		// ShutdownOnUnmount MUST wait for waitCtrl BEFORE checking WasHandedOff / calling stopHost!
		waitCtrlCalled := make(chan struct{})
		unmountDone := make(chan error, 1)
		go func() {
			unmountDone <- sess.ShutdownOnUnmount(func() {
				close(waitCtrlCalled)
				<-handoffDone
			})
		}()

		<-waitCtrlCalled
		close(releaseTakeover)
		if err := <-unmountDone; err != nil {
			t.Fatalf("ShutdownOnUnmount returned error: %v", err)
		}
		if slices.Contains(*steps, "stopHost") {
			t.Fatalf("ShutdownOnUnmount called stopHost while handoff succeeded! steps=%v", *steps)
		}
	})

	t.Run("unrecoverable_rollback_enters_closed_and_unmount_stops_host_and_cleans_up", func(t *testing.T) {
		sess, _, _, steps := newTestSession()
		fsReopened := &btrfs.FS{}
		dsReopened := &btrfs.DeviceSet{}
		var closedFS *btrfs.FS
		var closedDS *btrfs.DeviceSet
		sess.ops.sendTakeover = func(string, []byte) (string, float64, error) {
			return "ERR\tstandby failed", 0.2, nil
		}
		sess.ops.openEngine = func(winfsp.LiveUpgradeMountConfig, *btrfs.EventLog) (*btrfs.DeviceSet, *btrfs.FS, error) {
			return dsReopened, fsReopened, nil
		}
		sess.ops.resumeAfterRollback = func(*btrfs.FS) error {
			return errors.New("resume dispatcher failed")
		}
		sess.ops.closeFS = func(fs *btrfs.FS) error {
			closedFS = fs
			*steps = append(*steps, "closeFS")
			return nil
		}
		sess.ops.closeDS = func(ds *btrfs.DeviceSet) error {
			closedDS = ds
			*steps = append(*steps, "closeDS")
			return nil
		}

		resp := sess.ExecuteLiveHandoff(&winfsp.LiveUpgradeHandoffRequest{
			TakeoverPipe: "pipe-unrec",
			TargetPid:    6666,
		})
		if resp.Succeeded || resp.RolledBack || sess.State() != mountSessionClosed {
			t.Fatalf("expected unrecoverable rollback -> state=Closed, RolledBack=false, got state=%v resp=%+v", sess.State(), resp)
		}
		// Control loop triggers exit on state==Closed; ShutdownOnUnmount stops drained host & closes reopened handles.
		if err := sess.ShutdownOnUnmount(nil); err != nil {
			t.Fatalf("ShutdownOnUnmount failed: %v", err)
		}
		if !slices.Contains(*steps, "stopHost") || closedFS != fsReopened || closedDS != dsReopened {
			t.Fatalf("expected ShutdownOnUnmount to stop host and close reopened engine, steps=%v", *steps)
		}
	})
}


