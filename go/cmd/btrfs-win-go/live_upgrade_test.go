package main

import (
	"context"
	"fmt"
	"runtime"
	"testing"
	"time"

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
