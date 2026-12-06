package webui

import (
	"bytes"
	"encoding/json"
	"io"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func doJSON(t *testing.T, ts *httptest.Server, method, urlPath string, body any, wantStatus int, out any) []byte {
	t.Helper()
	var rdr io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			t.Fatalf("marshal %s %s: %v", method, urlPath, err)
		}
		rdr = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, ts.URL+urlPath, rdr)
	if err != nil {
		t.Fatal(err)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := ts.Client().Do(req)
	if err != nil {
		t.Fatalf("%s %s failed: %v", method, urlPath, err)
	}
	defer resp.Body.Close()
	rawResp, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != wantStatus {
		t.Fatalf("%s %s: status=%d want=%d\nbody=%s", method, urlPath, resp.StatusCode, wantStatus, string(rawResp))
	}
	if out != nil && len(rawResp) > 0 {
		if err := json.Unmarshal(rawResp, out); err != nil {
			t.Fatalf("unmarshal %s %s: %v\nraw=%s", method, urlPath, err, string(rawResp))
		}
	}
	return rawResp
}

func TestWebUIFullRESTLifecycleAnd409MountedGuard(t *testing.T) {
	tmp := t.TempDir()
	stateFile := filepath.Join(tmp, "volumes.json")

	srv, err := NewServer(Config{
		ListenAddr: "127.0.0.1:0",
		StateFile:  stateFile,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()

	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	// 1. Root health & CORS preflight
	var health map[string]string
	doJSON(t, ts, http.MethodGet, "/", nil, http.StatusOK, &health)
	if health["controlPlane"] != "go" || health["apiBase"] != "/api/v1" {
		t.Fatalf("unexpected health payload: %+v", health)
	}
	optReq, _ := http.NewRequest(http.MethodOptions, ts.URL+"/api/v1/system", nil)
	optResp, err := ts.Client().Do(optReq)
	if err != nil || optResp.StatusCode != http.StatusNoContent {
		t.Fatalf("OPTIONS preflight failed: resp=%v err=%v", optResp, err)
	}
	_ = optResp.Body.Close()

	// 2. GET /api/v1/system & GET /api/v1/disks
	var sys SystemInfo
	doJSON(t, ts, http.MethodGet, "/api/v1/system", nil, http.StatusOK, &sys)
	if sys.ControlPlane != "go" || len(sys.Engines) != 3 {
		t.Fatalf("unexpected system info: %+v", sys)
	}
	var goEng *EngineInfo
	for i := range sys.Engines {
		if sys.Engines[i].Name == "go" {
			goEng = &sys.Engines[i]
		}
	}
	if goEng == nil || !goEng.Available || !goEng.SupportsMkfs {
		t.Fatalf("expected available Go engine with supportsMkfs=true, got %+v", goEng)
	}

	var disksResp struct {
		Disks []PhysicalDisk `json:"disks"`
	}
	doJSON(t, ts, http.MethodGet, "/api/v1/disks", nil, http.StatusOK, &disksResp)

	// 3. POST /api/v1/volumes/create (2-disk RAID1 volume + target volume for receive)
	d1 := filepath.Join(tmp, "raid_d1.img")
	d2 := filepath.Join(tmp, "raid_d2.img")
	var createRes CreateVolumeResponse
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/create", CreateVolumeRequest{
		Name:        "raid1-test",
		Kind:        "image",
		Paths:       []string{d1, d2},
		SizeBytes:   128 * 1024 * 1024,
		Label:       "webui-raid1",
		Csum:        "crc32c",
		DataProfile: "raid1",
		MetaProfile: "raid1",
		Features:    []string{"free-space-tree", "no-holes", "skinny-metadata"},
		Engine:      "go",
	}, http.StatusCreated, &createRes)
	volID := createRes.Volume.ID
	if volID == "" || createRes.Volume.Label != "webui-raid1" || createRes.Volume.Kind != "raid" {
		t.Fatalf("unexpected created volume: %+v", createRes.Volume)
	}

	dstImg := filepath.Join(tmp, "recv_dst.img")
	var createDst CreateVolumeResponse
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/create", CreateVolumeRequest{
		Name:        "recv-dst",
		Kind:        "image",
		Paths:       []string{dstImg},
		SizeBytes:   128 * 1024 * 1024,
		Label:       "recv-dst",
		Csum:        "crc32c",
		DataProfile: "single",
		MetaProfile: "dup",
	}, http.StatusCreated, &createDst)
	dstVolID := createDst.Volume.ID

	// Test VHDX creation via API on Windows!
	if runtime.GOOS == "windows" {
		vhdxPath := filepath.Join(tmp, "api_vol.vhdx")
		var createVhdx CreateVolumeResponse
		doJSON(t, ts, http.MethodPost, "/api/v1/volumes/create", CreateVolumeRequest{
			Name:        "vhdx-vol",
			Kind:        "vhdx",
			Paths:       []string{vhdxPath},
			SizeBytes:   128 * 1024 * 1024,
			Label:       "api-vhdx",
			Csum:        "crc32c",
			DataProfile: "single",
			MetaProfile: "dup",
		}, http.StatusCreated, &createVhdx)
		if createVhdx.Volume.Kind != "vhdx" || createVhdx.Volume.Label != "api-vhdx" {
			t.Fatalf("unexpected vhdx volume: %+v", createVhdx.Volume)
		}
		doJSON(t, ts, http.MethodDelete, "/api/v1/volumes/"+createVhdx.Volume.ID+"?deleteFiles=true", nil, http.StatusOK, nil)
	}

	// 4. GET /api/v1/volumes & inspect
	var volsResp struct {
		Volumes []VolumeSummary `json:"volumes"`
	}
	doJSON(t, ts, http.MethodGet, "/api/v1/volumes", nil, http.StatusOK, &volsResp)
	if len(volsResp.Volumes) < 2 {
		t.Fatalf("expected >=2 volumes, got %d", len(volsResp.Volumes))
	}
	var insp VolumeInspect
	doJSON(t, ts, http.MethodGet, "/api/v1/volumes/"+volID+"/inspect", nil, http.StatusOK, &insp)
	if insp.Superblock.Label != "webui-raid1" || insp.Superblock.NumDevices != 2 || len(insp.Devices) != 2 {
		t.Fatalf("unexpected inspect result: %+v", insp.Superblock)
	}

	// 5. Subvolumes & Snapshots lifecycle
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/subvols", map[string]any{"path": "/work"}, http.StatusOK, nil)
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/files/mkdir", map[string]any{"path": "/work/dir"}, http.StatusOK, nil)

	// 6. Multipart upload (with zstd compression) + readback content
	filePayload := bytes.Repeat([]byte("WEBUI_BTRFS_ZSTD_CONTENT_LINE_0123456789\n"), 2048)
	var mpBuf bytes.Buffer
	mw := multipart.NewWriter(&mpBuf)
	fw, _ := mw.CreateFormFile("file", "hello.txt")
	_, _ = fw.Write(filePayload)
	_ = mw.Close()

	upReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/volumes/"+volID+"/files/upload?path=/work/dir/hello.txt&compress=zstd", &mpBuf)
	upReq.Header.Set("Content-Type", mw.FormDataContentType())
	upResp, err := ts.Client().Do(upReq)
	if err != nil || upResp.StatusCode != http.StatusOK {
		t.Fatalf("upload failed: resp=%v err=%v", upResp, err)
	}
	_ = upResp.Body.Close()

	// List files & download content
	var listRes struct {
		Path    string      `json:"path"`
		Entries []FileEntry `json:"entries"`
	}
	doJSON(t, ts, http.MethodGet, "/api/v1/volumes/"+volID+"/files?path=/work/dir", nil, http.StatusOK, &listRes)
	if len(listRes.Entries) != 1 || listRes.Entries[0].Name != "hello.txt" {
		t.Fatalf("unexpected file list: %+v", listRes)
	}
	dlResp, err := ts.Client().Get(ts.URL + "/api/v1/volumes/" + volID + "/files/content?path=/work/dir/hello.txt")
	if err != nil || dlResp.StatusCode != http.StatusOK {
		t.Fatalf("download failed: resp=%v err=%v", dlResp, err)
	}
	gotContent, _ := io.ReadAll(dlResp.Body)
	_ = dlResp.Body.Close()
	if !bytes.Equal(gotContent, filePayload) {
		t.Fatalf("downloaded content mismatch (%d vs %d bytes)", len(gotContent), len(filePayload))
	}

	// 7. Reflink, Xattr, Chattr, Verity
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/files/reflink", map[string]any{
		"srcPath": "/work/dir/hello.txt",
		"dstPath": "/work/dir/hello_clone.txt",
	}, http.StatusOK, nil)

	doJSON(t, ts, http.MethodPut, "/api/v1/volumes/"+volID+"/files/xattr", map[string]any{
		"path": "/work/dir/hello.txt", "name": "user.webui", "value": "phase7-ok",
	}, http.StatusOK, nil)
	var xRes struct {
		Xattrs []XattrEntry `json:"xattrs"`
	}
	doJSON(t, ts, http.MethodGet, "/api/v1/volumes/"+volID+"/files/xattr?path=/work/dir/hello.txt", nil, http.StatusOK, &xRes)
	if len(xRes.Xattrs) != 1 || xRes.Xattrs[0].Name != "user.webui" || xRes.Xattrs[0].Value != "phase7-ok" {
		t.Fatalf("unexpected xattrs: %+v", xRes.Xattrs)
	}
	doJSON(t, ts, http.MethodDelete, "/api/v1/volumes/"+volID+"/files/xattr?path=/work/dir/hello.txt&name=user.webui", nil, http.StatusOK, nil)

	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/files/chattr", map[string]any{
		"path": "/work/dir/hello_clone.txt", "flag": "+m",
	}, http.StatusOK, nil)

	var verEn, verMs map[string]string
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/files/verity/enable", map[string]any{
		"path": "/work/dir/hello_clone.txt",
	}, http.StatusOK, &verEn)
	doJSON(t, ts, http.MethodGet, "/api/v1/volumes/"+volID+"/files/verity/measure?path=/work/dir/hello_clone.txt", nil, http.StatusOK, &verMs)
	if !strings.HasPrefix(verEn["digest"], "sha256:") || verEn["digest"] != verMs["digest"] {
		t.Fatalf("verity enable/measure mismatch: %v vs %v", verEn, verMs)
	}

	// 8. Snapshot RO -> toggle RO -> set-default -> Send/Receive to dstVolID!
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/snapshots", map[string]any{
		"srcPath": "/work", "dstPath": "/snap1", "readOnly": true,
	}, http.StatusOK, nil)
	doJSON(t, ts, http.MethodPatch, "/api/v1/volumes/"+volID+"/subvols/ro", map[string]any{
		"path": "/snap1", "readOnly": false,
	}, http.StatusOK, nil)
	doJSON(t, ts, http.MethodPatch, "/api/v1/volumes/"+volID+"/subvols/ro", map[string]any{
		"path": "/snap1", "readOnly": true,
	}, http.StatusOK, nil)

	streamFile := filepath.Join(tmp, "snap1.stream")
	var sendRes SendResponse
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/send", SendRequest{
		SubvolPath: "/snap1",
		Proto:      2,
		Compressed: true,
		OutFile:    streamFile,
	}, http.StatusOK, &sendRes)
	if !sendRes.OK || sendRes.SizeBytes == 0 {
		t.Fatalf("send failed: %+v", sendRes)
	}

	var recvRes ReceiveResponse
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+dstVolID+"/receive", ReceiveRequest{
		TargetDir: "/",
		InFile:    streamFile,
	}, http.StatusOK, &recvRes)
	if !recvRes.OK {
		t.Fatalf("receive failed: %+v", recvRes)
	}
	dlRecv, err := ts.Client().Get(ts.URL + "/api/v1/volumes/" + dstVolID + "/files/content?path=/snap1/dir/hello.txt")
	if err != nil || dlRecv.StatusCode != http.StatusOK {
		t.Fatalf("read received file failed: resp=%v err=%v", dlRecv, err)
	}
	gotRecv, _ := io.ReadAll(dlRecv.Body)
	_ = dlRecv.Body.Close()
	if !bytes.Equal(gotRecv, filePayload) {
		t.Fatalf("received file content mismatch")
	}

	// 9. Quota enable + limit + show
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/quota/enable", map[string]any{"simple": true}, http.StatusOK, nil)
	doJSON(t, ts, http.MethodPut, "/api/v1/volumes/"+volID+"/quota/limit", map[string]any{
		"subvolPath": "/work", "maxReferenced": 10 * 1024 * 1024,
	}, http.StatusOK, nil)
	var qInfo QuotaInfo
	doJSON(t, ts, http.MethodGet, "/api/v1/volumes/"+volID+"/quota", nil, http.StatusOK, &qInfo)
	if !qInfo.Enabled || qInfo.Mode != "simple" || len(qInfo.Groups) == 0 {
		t.Fatalf("unexpected quota info: %+v", qInfo)
	}

	// 10. Ops: verify, check, probe, scrub, balance (raid1 -> raid0!), discard
	var opRes OpResult
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/ops/verify", map[string]any{}, http.StatusOK, &opRes)
	if !opRes.OK {
		t.Fatalf("verify op failed: %+v", opRes)
	}
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/ops/check", map[string]any{"repair": false, "data": true}, http.StatusOK, &opRes)
	if !opRes.OK || !strings.Contains(opRes.Output, "remaining=0") {
		t.Fatalf("check op failed: %+v", opRes)
	}
	var probeRes ProbeVolumeResponse
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/probe", ProbeVolumeRequest{Path: d1}, http.StatusOK, &probeRes)
	if probeRes.Scheme != "raw" || len(probeRes.Partitions) != 1 || !probeRes.Partitions[0].IsBtrfs {
		t.Fatalf("unexpected probe response: %+v", probeRes)
	}
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/ops/scrub", map[string]any{"repair": false}, http.StatusOK, &opRes)
	if !opRes.OK {
		t.Fatalf("scrub op failed: %+v", opRes)
	}
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/ops/balance", map[string]any{"dconvert": "raid0"}, http.StatusOK, &opRes)
	if !opRes.OK {
		t.Fatalf("balance op failed: %+v", opRes)
	}
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/ops/discard", map[string]any{}, http.StatusOK, &opRes)
	if !opRes.OK {
		t.Fatalf("discard op failed: %+v", opRes)
	}

	// 11. Verify 409 Conflict (VOLUME_MOUNTED) double-write guard when volume is mounted!
	srv.mounts.mu.Lock()
	srv.mounts.mounts["mnt_sim"] = &managedMount{
		info: MountInfo{
			ID:         "mnt_sim",
			VolumeID:   volID,
			Devices:    []string{d1, d2},
			MountPoint: "Z:",
			Engine:     "go",
			Status:     "mounted",
		},
	}
	srv.mounts.mu.Unlock()

	check409 := func(method, urlPath string, body any) {
		var errPayload APIErrorPayload
		doJSON(t, ts, method, urlPath, body, http.StatusConflict, &errPayload)
		if errPayload.Code != "VOLUME_MOUNTED" {
			t.Fatalf("%s %s: expected code=VOLUME_MOUNTED, got %+v", method, urlPath, errPayload)
		}
	}
	check409(http.MethodPost, "/api/v1/volumes/"+volID+"/subvols", map[string]any{"path": "/blocked"})
	check409(http.MethodPost, "/api/v1/volumes/"+volID+"/snapshots", map[string]any{"srcPath": "/work", "dstPath": "/blocked_snap"})
	check409(http.MethodPatch, "/api/v1/volumes/"+volID+"/subvols/ro", map[string]any{"path": "/snap1", "readOnly": false})
	check409(http.MethodPut, "/api/v1/volumes/"+volID+"/subvols/default", map[string]any{"target": "/work"})
	check409(http.MethodDelete, "/api/v1/volumes/"+volID+"/subvols", map[string]any{"path": "/snap1"})
	check409(http.MethodPost, "/api/v1/volumes/"+volID+"/ops/scrub", map[string]any{"repair": true})
	check409(http.MethodPost, "/api/v1/volumes/"+volID+"/ops/check", map[string]any{"repair": true, "data": true})
	check409(http.MethodPost, "/api/v1/volumes/"+volID+"/ops/balance", map[string]any{"dconvert": "raid1"})
	check409(http.MethodPost, "/api/v1/volumes/"+volID+"/ops/discard", map[string]any{})
	check409(http.MethodPost, "/api/v1/volumes/"+volID+"/quota/enable", map[string]any{"simple": true})
	check409(http.MethodPut, "/api/v1/volumes/"+volID+"/quota/limit", map[string]any{"subvolPath": "/work", "maxReferenced": 1024})
	check409(http.MethodPost, "/api/v1/volumes/"+volID+"/files/mkdir", map[string]any{"path": "/blocked_dir"})
	check409(http.MethodPost, "/api/v1/volumes/"+volID+"/files/upload?path=/blocked.txt", "abc")
	check409(http.MethodDelete, "/api/v1/volumes/"+volID+"/files?path=/work/dir/hello.txt", nil)
	check409(http.MethodPost, "/api/v1/volumes/"+volID+"/files/reflink", map[string]any{"srcPath": "/a", "dstPath": "/b"})
	check409(http.MethodPut, "/api/v1/volumes/"+volID+"/files/xattr", map[string]any{"path": "/work/dir/hello.txt", "name": "user.x", "value": "1"})
	check409(http.MethodPost, "/api/v1/volumes/"+volID+"/files/chattr", map[string]any{"path": "/work/dir/hello.txt", "flag": "+m"})
	check409(http.MethodPost, "/api/v1/volumes/"+volID+"/files/verity/enable", map[string]any{"path": "/work/dir/hello.txt"})
	check409(http.MethodPost, "/api/v1/volumes/"+volID+"/receive", ReceiveRequest{TargetDir: "/", InFile: streamFile})
	check409(http.MethodDelete, "/api/v1/volumes/"+volID, nil)

	// Read-only operations MUST still succeed while mounted!
	doJSON(t, ts, http.MethodGet, "/api/v1/volumes/"+volID+"/inspect", nil, http.StatusOK, nil)
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/"+volID+"/ops/scrub", map[string]any{"repair": false}, http.StatusOK, nil)

	// Remove simulated mount
	srv.mounts.mu.Lock()
	delete(srv.mounts.mounts, "mnt_sim")
	srv.mounts.mu.Unlock()

	// 12. Scan directory auto-registration & Jobs history
	var jobsRes struct {
		Jobs []JobRecord `json:"jobs"`
	}
	doJSON(t, ts, http.MethodGet, "/api/v1/jobs", nil, http.StatusOK, &jobsRes)
	if len(jobsRes.Jobs) < 10 {
		t.Fatalf("expected >=10 recorded jobs, got %d", len(jobsRes.Jobs))
	}

	var scanRes struct {
		Volumes []VolumeSummary `json:"volumes"`
	}
	doJSON(t, ts, http.MethodPost, "/api/v1/volumes/register", RegisterVolumeRequest{ScanDir: tmp}, http.StatusOK, &scanRes)
	if len(scanRes.Volumes) < 2 {
		t.Fatalf("expected scanDir to discover >=2 Btrfs volumes, got %d", len(scanRes.Volumes))
	}

	// Clean delete
	doJSON(t, ts, http.MethodDelete, "/api/v1/volumes/"+volID+"?deleteFiles=true", nil, http.StatusOK, nil)
	doJSON(t, ts, http.MethodDelete, "/api/v1/volumes/"+dstVolID+"?deleteFiles=true", nil, http.StatusOK, nil)
}
