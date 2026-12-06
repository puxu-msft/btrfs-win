package webui

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// TestBatch3_WebUIHardeningAndSubvolSink verifies WEB-SYSTEM-DISK-FAIL-OPEN, WEB-VOLUME-LEASE,
// mounted-retry-stale-id, WEB-CHECK-BODY, WEB-MKFS-ENGINE-CONTRACT, web-subvol-sink,
// delete-false-success, mount-effective-mode, and SEND-OUTPUT-ALIAS.
func TestBatch3_WebUIHardeningAndSubvolSink(t *testing.T) {
	tmp := t.TempDir()
	srv, err := NewServer(Config{
		ListenAddr: "127.0.0.1:0",
		StateFile:  filepath.Join(tmp, "state.json"),
	})
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	// 1. WEB-SYSTEM-DISK-FAIL-OPEN: raw system drive path MUST be rejected even when kind="image"!
	var errPay APIErrorPayload
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/create", CreateVolumeRequest{
		Name:  "evil",
		Kind:  "image", // deliberately spoofed as "image"!
		Paths: []string{`\\.\C:`},
	}, http.StatusForbidden, &errPay)
	if errPay.Code != "SYSTEM_DISK_PROTECTED" && errPay.Code != "SYSTEM_DISK_CHECK_FAILED" {
		t.Fatalf("WEB-SYSTEM-DISK-FAIL-OPEN: unexpected error code %+v", errPay)
	}

	// 2. WEB-MKFS-ENGINE-CONTRACT: unavailable explicit engine rejected BEFORE creating file!
	badEngPath := filepath.Join(tmp, "never_created.img")
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/create", CreateVolumeRequest{
		Name:      "bad-eng",
		Kind:      "image",
		Paths:     []string{badEngPath},
		SizeBytes: 64 << 20,
		Engine:    "nonexistent_engine",
	}, http.StatusBadRequest, &errPay)
	if errPay.Code != "ENGINE_NOT_AVAILABLE" {
		t.Fatalf("WEB-MKFS-ENGINE-CONTRACT: expected ENGINE_NOT_AVAILABLE, got %+v", errPay)
	}
	if _, err := os.Stat(badEngPath); !os.IsNotExist(err) {
		t.Fatalf("WEB-MKFS-ENGINE-CONTRACT: file was created despite unavailable engine")
	}

	// Create a valid volume for remaining tests.
	volPath := filepath.Join(tmp, "vol.img")
	var createRes CreateVolumeResponse
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/create", CreateVolumeRequest{
		Name:      "v1",
		Kind:      "image",
		Paths:     []string{volPath},
		SizeBytes: 64 << 20,
		Label:     "B3TEST",
		Engine:    "go",
	}, http.StatusCreated, &createRes)
	volID := createRes.Volume.ID

	// 3. WEB-CHECK-BODY: malformed JSON rejected with 400; unavailable engine rejected with 400!
	resp, err := ts.Client().Post(ts.URL+"/api/v1/volumes/"+volID+"/ops/check", "application/json", strings.NewReader(`{"repair":true, "data": "not-a-bool"}`))
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("WEB-CHECK-BODY: expected 400 for malformed JSON, got %d", resp.StatusCode)
	}
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/ops/check", map[string]any{
		"repair": false, "data": true, "engine": "nonexistent_engine",
	}, http.StatusBadRequest, &errPay)
	if errPay.Code != "ENGINE_NOT_AVAILABLE" {
		t.Fatalf("WEB-CHECK-BODY: expected ENGINE_NOT_AVAILABLE, got %+v", errPay)
	}

	// 4. web-subvol-sink: explicit subvol targets that subvol (NOT default subvol), and invalid subvol -> 400!
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/subvols", map[string]any{"path": "/svA"}, http.StatusOK, nil)
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/files/mkdir", map[string]any{
		"path": "/insideA", "subvol": "/svA",
	}, http.StatusOK, nil)

	// Verify /insideA exists in /svA and NOT in top-level /!
	var listA, listRoot struct {
		Entries []FileEntry `json:"entries"`
	}
	doJSON(t, ts, http.MethodGet, "/api/v1/volumes/"+volID+"/files?path=/&subvol=/svA", nil, http.StatusOK, &listA)
	foundInA := false
	for _, e := range listA.Entries {
		if e.Name == "insideA" {
			foundInA = true
		}
	}
	if !foundInA {
		t.Fatalf("web-subvol-sink: mkdir with subvol=/svA did not create insideA in /svA: %+v", listA.Entries)
	}
	doJSON(t, ts, http.MethodGet, "/api/v1/volumes/"+volID+"/files?path=/", nil, http.StatusOK, &listRoot)
	for _, e := range listRoot.Entries {
		if e.Name == "insideA" {
			t.Fatalf("web-subvol-sink: mkdir with subvol=/svA leaked into default root subvolume!")
		}
	}
	// Invalid subvol MUST return 400 INVALID_SUBVOL (never silently fall back to default subvolume)!
	doJSON(t, ts, http.MethodGet, "/api/v1/volumes/"+volID+"/files?path=/&subvol=999999", nil, http.StatusBadRequest, &errPay)
	if errPay.Code != "INVALID_SUBVOL" {
		t.Fatalf("web-subvol-sink: expected 400 INVALID_SUBVOL for nonexistent subvol, got %+v", errPay)
	}
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/files/mkdir", map[string]any{
		"path": "/should_fail", "subvol": "no_such_subvol",
	}, http.StatusBadRequest, &errPay)
	if errPay.Code != "INVALID_SUBVOL" {
		t.Fatalf("web-subvol-sink: expected 400 INVALID_SUBVOL on mkdir with bad subvol, got %+v", errPay)
	}

	// 5. SEND-OUTPUT-ALIAS: handleSend refuses overwriting source volume volPath!
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/snapshots", map[string]any{
		"srcPath": "/svA", "dstPath": "/svA_ro", "readOnly": true,
	}, http.StatusOK, nil)
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/send", SendRequest{
		SubvolPath: "/svA_ro",
		OutFile:    volPath, // aliases source volume!
	}, http.StatusBadRequest, &errPay)

	// 6. WEB-VOLUME-LEASE + mounted-retry-stale-id: active mount (including stopping) returns 409 with mountId & canUnmount!
	srv.mounts.mu.Lock()
	srv.mounts.mounts["mnt_live_1"] = &managedMount{
		info: MountInfo{
			ID:         "mnt_live_1",
			VolumeID:   volID,
			Devices:    []string{volPath},
			MountPoint: "Z:",
			Engine:     "go",
			Status:     "mounted",
		},
	}
	srv.mounts.mu.Unlock()

	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/ops/check", map[string]any{
		"repair": true, "data": false,
	}, http.StatusConflict, &errPay)
	if errPay.Code != "VOLUME_MOUNTED" || errPay.MountID != "mnt_live_1" || !errPay.CanUnmount {
		t.Fatalf("mounted-retry-stale-id: expected mountId=mnt_live_1 canUnmount=true, got %+v", errPay)
	}

	// Even in "stopping" state, writes MUST still be blocked with canUnmount=false!
	srv.mounts.mu.Lock()
	srv.mounts.mounts["mnt_live_1"].mu.Lock()
	srv.mounts.mounts["mnt_live_1"].info.Status = "stopping"
	srv.mounts.mounts["mnt_live_1"].mu.Unlock()
	srv.mounts.mu.Unlock()
	var errPayStop APIErrorPayload
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/ops/discard", map[string]any{}, http.StatusConflict, &errPayStop)
	if errPayStop.Code != "VOLUME_MOUNTED" || errPayStop.MountID != "mnt_live_1" || errPayStop.CanUnmount {
		t.Fatalf("WEB-VOLUME-LEASE: stopping mount should block with canUnmount=false, got %+v", errPayStop)
	}

	srv.mounts.mu.Lock()
	delete(srv.mounts.mounts, "mnt_live_1")
	srv.mounts.mu.Unlock()

	// 7. WEB-VOLUME-LEASE: offline RW ops are mutually exclusive!
	rel, _, ok := srv.leases.AcquireOp("test_holder", []string{volPath}, 0)
	if !ok {
		t.Fatal("failed to acquire test lease")
	}
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/ops/discard", map[string]any{}, http.StatusConflict, &errPay)
	if errPay.Code != "VOLUME_BUSY" {
		t.Fatalf("WEB-VOLUME-LEASE: expected VOLUME_BUSY under concurrent offline lease, got %+v", errPay)
	}
	rel()

	// 8. mount-effective-mode: parseReadyFileContent extracts mountPoint + forced read-only metadata!
	mp, ro, roForced, roReason := parseReadyFileContent("Z:\nMETA={\"mountPoint\":\"Z:\",\"readOnly\":true,\"readOnlyForced\":true,\"readOnlyReason\":\"unknown compat_ro\"}\n")
	if mp != "Z:" || !ro || !roForced || roReason != "unknown compat_ro" {
		t.Fatalf("mount-effective-mode parse failed: mp=%q ro=%v forced=%v reason=%q", mp, ro, roForced, roReason)
	}

	// 9. delete-false-success: force os.Remove(volPath) to fail across all OSes (including Linux/root)
	// by swapping volPath with a non-empty directory -> DELETE MUST return 500 & keep volume registered!
	volBak := volPath + ".bak"
	if err := os.Rename(volPath, volBak); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(volPath, "nonempty_blocker"), 0o755); err != nil {
		t.Fatal(err)
	}
	var delFail DeleteVolumeResponse
	delResp, err := ts.Client().Do(mustReq(t, http.MethodDelete, ts.URL+"/api/v1/volumes/"+volID+"?deleteFiles=true"))
	if err != nil {
		t.Fatal(err)
	}
	_ = json.NewDecoder(delResp.Body).Decode(&delFail)
	_ = delResp.Body.Close()
	if err := os.RemoveAll(volPath); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(volBak, volPath); err != nil {
		t.Fatal(err)
	}
	if delResp.StatusCode != http.StatusInternalServerError || delFail.OK || delFail.Deleted || delFail.FilesDeleted || len(delFail.FailedFiles) == 0 {
		t.Fatalf("delete-false-success: expected 500 with deleted=false, filesDeleted=false & failedFiles, got status=%d body=%+v", delResp.StatusCode, delFail)
	}
	if _, stillRegistered := srv.store.GetVolume(volID); !stillRegistered {
		t.Fatalf("delete-false-success: volume was dropped from store despite file deletion failure")
	}

	// Now with handle closed, deleteFiles=true succeeds cleanly with structured DeleteVolumeResponse!
	var delOK DeleteVolumeResponse
	doJSON(t, ts, http.MethodDelete, "/api/v1/volumes/"+volID+"?deleteFiles=true", nil, http.StatusOK, &delOK)
	if !delOK.OK || !delOK.Deleted || delOK.ID != volID || !delOK.FilesDeleted || len(delOK.DeletedFiles) != 1 || len(delOK.FailedFiles) != 0 {
		t.Fatalf("delete-false-success: unexpected success response %+v", delOK)
	}
	_ = bytes.NewReader(nil)
}

func mustReq(t *testing.T, method, url string) *http.Request {
	t.Helper()
	r, err := http.NewRequest(method, url, nil)
	if err != nil {
		t.Fatal(err)
	}
	return r
}
