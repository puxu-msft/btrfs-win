//go:build windows

package webui

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
	"github.com/puxu/btrfs-win/go/pkg/winfsp"
)

func TestWebUI_OnlineMaintenanceRoutesToControlPipeWhenMounted(t *testing.T) {
	tmp := t.TempDir()
	img := filepath.Join(tmp, "web_online.img")
	mkOpts := btrfs.DefaultMkfsOptions()
	mkOpts.DataProfile = btrfs.BlockGroupDUP
	mkOpts.HasDataProfile = true
	mkOpts.MetadataProfile = btrfs.BlockGroupDUP
	mkOpts.HasMetadataProfile = true
	if _, err := btrfs.PrepareAndFormatPaths([]string{img}, 64<<20, false, false, true, mkOpts); err != nil {
		t.Fatal(err)
	}

	dev, err := blockdev.Open(img, false)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()
	fs, err := btrfs.Open(dev)
	if err != nil {
		t.Fatal(err)
	}
	defer fs.Close()
	if err := fs.WriteFile("/hello.txt", []byte("online-web-control-plane-test"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	pipeName := fmt.Sprintf("btrfs-win-web-maint-%d", time.Now().UnixNano())
	ctx, cancel := context.WithCancel(context.Background())
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		for ctx.Err() == nil {
			srvPipe, err := winfsp.CreateControlPipeServer(pipeName)
			if err != nil {
				time.Sleep(10 * time.Millisecond)
				continue
			}
			if err := srvPipe.WaitForConnection(ctx); err != nil {
				_ = srvPipe.Close()
				return
			}
			srvPipe.SetContext(ctx)
			srvPipe.SetDeadline(time.Now().Add(5 * time.Second))
			msg, ok, err := winfsp.ReadControlFrame(srvPipe)
			if err == nil && ok {
				tab := strings.IndexByte(msg, '\t')
				cmd := msg
				arg := ""
				if tab >= 0 {
					cmd = msg[:tab]
					arg = msg[tab+1:]
				}
				if reply, handled := winfsp.HandleMaintenanceControlCommand(fs, cmd, arg); handled {
					_ = winfsp.WriteControlFrame(srvPipe, reply)
				}
			}
			_ = srvPipe.Close()
		}
	}()
	defer func() {
		cancel()
		wg.Wait()
	}()

	srv, err := NewServer(Config{StateFile: filepath.Join(tmp, "state.json")})
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	var regResp struct {
		Volumes []VolumeSummary `json:"volumes"`
	}
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/register", RegisterVolumeRequest{
		Name:    "online-vol",
		Devices: []string{img},
	}, http.StatusOK, &regResp)
	volID := regResp.Volumes[0].ID

	// Register active mount with live control pipe.
	srv.mounts.mu.Lock()
	srv.mounts.mounts["mnt_live"] = &managedMount{
		info: MountInfo{
			ID:          "mnt_live",
			VolumeID:    volID,
			Devices:     []string{img},
			MountPoint:  "Y:",
			ControlPipe: pipeName,
			Engine:      "go",
			Status:      "mounted",
		},
	}
	srv.mounts.mu.Unlock()

	// 1. Mounted scrub -repair succeeds with 200 OK (online=true), NOT 409 VOLUME_MOUNTED!
	var scrubRes OpResult
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/ops/scrub", map[string]any{"repair": true}, http.StatusOK, &scrubRes)
	if !scrubRes.OK || !scrubRes.Online || scrubRes.Maintenance == nil || scrubRes.Maintenance.State != btrfs.MaintStateCompleted {
		t.Fatalf("expected online scrub -repair success, got %+v", scrubRes)
	}

	// 2. Mounted balance (-dconvert single) succeeds with 200 OK (online=true)!
	var balRes OpResult
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/ops/balance", map[string]any{"dconvert": "single"}, http.StatusOK, &balRes)
	if !balRes.OK || !balRes.Online || balRes.Maintenance == nil || balRes.Maintenance.Balance == nil || balRes.Maintenance.Balance.DataChunksRelocated == 0 {
		t.Fatalf("expected online balance success, got %+v", balRes)
	}

	// 3. Mounted discard succeeds with 200 OK (online=true)!
	var discRes OpResult
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/ops/discard", map[string]any{}, http.StatusOK, &discRes)
	if !discRes.OK || !discRes.Online || discRes.Maintenance == nil || discRes.Maintenance.State != btrfs.MaintStateCompleted {
		t.Fatalf("expected online discard success, got %+v", discRes)
	}

	// 4. GET /ops/maintenance queries live control pipe status!
	var stResp btrfs.MaintenanceStatus
	doJSON(t, ts, http.MethodGet, "/api/v1/volumes/"+volID+"/ops/maintenance?type=balance", nil, http.StatusOK, &stResp)
	if stResp.State != btrfs.MaintStateCompleted || stResp.Type != btrfs.MaintTypeBalance {
		t.Fatalf("unexpected maintenance status: %+v", stResp)
	}

	// 5. POST /ops/maintenance/cancel when idle returns 409 MAINTENANCE_NOT_RUNNING (routed through control pipe).
	var cancelErr APIErrorPayload
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/ops/maintenance/cancel", map[string]any{"type": "balance"}, http.StatusConflict, &cancelErr)
	if cancelErr.Code != "MAINTENANCE_NOT_RUNNING" {
		t.Fatalf("expected MAINTENANCE_NOT_RUNNING, got %+v", cancelErr)
	}
}
