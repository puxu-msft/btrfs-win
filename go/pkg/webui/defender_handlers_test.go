package webui

import (
	"context"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/defender"
)

type fakeDefenderBackend struct {
	mu      sync.Mutex
	isAdmin bool
	paths   []string
	procs   []string
}

func (f *fakeDefenderBackend) IsAdmin() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.isAdmin
}

func (f *fakeDefenderBackend) QueryStatus(_ context.Context) (defender.Status, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return defender.Status{
		Available:                 true,
		AntivirusEnabled:          true,
		RealTimeProtectionEnabled: true,
		TamperProtected:           false,
		ExclusionPaths:            append([]string{}, f.paths...),
		ExclusionProcesses:        append([]string{}, f.procs...),
	}, nil
}

func (f *fakeDefenderBackend) ApplyExclusion(_ context.Context, action, kind, target string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	var list *[]string
	if kind == "path" {
		list = &f.paths
	} else {
		list = &f.procs
	}
	if action == "add" {
		for _, v := range *list {
			if strings.EqualFold(v, target) {
				return nil
			}
		}
		*list = append(*list, target)
		return nil
	}
	out := make([]string, 0, len(*list))
	for _, v := range *list {
		if !strings.EqualFold(v, target) {
			out = append(out, v)
		}
	}
	*list = out
	return nil
}

func TestWebUIDefenderAPIAndJobAudit(t *testing.T) {
	tmp := t.TempDir()
	backend := &fakeDefenderBackend{isAdmin: false, paths: []string{}, procs: []string{}}
	srv, err := NewServer(Config{
		ListenAddr: "127.0.0.1:0",
		StateFile:  filepath.Join(tmp, "volumes.json"),
		Defender:   defender.NewManager(backend),
	})
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()

	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	// 1. GET /api/v1/defender/status (non-admin)
	var st defender.Status
	doJSON(t, ts, http.MethodGet, "/api/v1/defender/status", nil, http.StatusOK, &st)
	if !st.Available || st.IsAdmin || st.CanManage || !st.RealTimeProtectionEnabled {
		t.Fatalf("unexpected non-admin defender status: %+v", st)
	}

	// 2. Missing confirmed=true -> 400 CONFIRMATION_REQUIRED
	var apiErr APIErrorPayload
	doJSON(t, ts, http.MethodPost, "/api/v1/defender/exclusion", defender.ExclusionRequest{
		Action: "add", Kind: "path", Target: `Z:\`, Confirmed: false,
	}, http.StatusBadRequest, &apiErr)
	if apiErr.Code != defender.CodeConfirmationRequired {
		t.Fatalf("want %s, got %+v", defender.CodeConfirmationRequired, apiErr)
	}

	// 3. Unsafe system paths -> 400 UNSAFE_TARGET
	for _, bad := range []string{`C:\`, `C:\Windows`, `C:\Program Files`, `%SystemRoot%`} {
		apiErr = APIErrorPayload{}
		doJSON(t, ts, http.MethodPost, "/api/v1/defender/exclusion", defender.ExclusionRequest{
			Action: "add", Kind: "path", Target: bad, Confirmed: true,
		}, http.StatusBadRequest, &apiErr)
		if apiErr.Code != defender.CodeUnsafeTarget {
			t.Fatalf("target=%q: want %s, got %+v", bad, defender.CodeUnsafeTarget, apiErr)
		}
	}

	// 4. Non-admin valid request -> 403 ELEVATION_REQUIRED
	apiErr = APIErrorPayload{}
	doJSON(t, ts, http.MethodPost, "/api/v1/defender/exclusion", defender.ExclusionRequest{
		Action: "add", Kind: "path", Target: `Z:\`, Confirmed: true,
	}, http.StatusForbidden, &apiErr)
	if apiErr.Code != defender.CodeElevationRequired {
		t.Fatalf("want %s, got %+v", defender.CodeElevationRequired, apiErr)
	}

	// 5. Elevate mock backend -> add path + add process -> remove path + remove process
	backend.mu.Lock()
	backend.isAdmin = true
	backend.mu.Unlock()

	var res defender.ExclusionResult
	doJSON(t, ts, http.MethodPost, "/api/v1/defender/exclusion", defender.ExclusionRequest{
		Action: "add", Kind: "path", Target: `Z:\`, Confirmed: true,
	}, http.StatusOK, &res)
	if !res.OK || res.Action != "add" || res.Kind != "path" || res.Target != `Z:\` || len(res.Status.ExclusionPaths) != 1 {
		t.Fatalf("unexpected add path response: %+v", res)
	}

	res = defender.ExclusionResult{}
	doJSON(t, ts, http.MethodPost, "/api/v1/defender/exclusion", defender.ExclusionRequest{
		Action: "add", Kind: "process", Target: `btrfs-win-go.exe`, Confirmed: true,
	}, http.StatusOK, &res)
	if !res.OK || len(res.Status.ExclusionProcesses) != 1 || res.Status.ExclusionProcesses[0] != "btrfs-win-go.exe" {
		t.Fatalf("unexpected add process response: %+v", res)
	}

	// Remove does not require confirmed=true
	res = defender.ExclusionResult{}
	doJSON(t, ts, http.MethodPost, "/api/v1/defender/exclusion", defender.ExclusionRequest{
		Action: "remove", Kind: "path", Target: `Z:\`, Confirmed: false,
	}, http.StatusOK, &res)
	if !res.OK || len(res.Status.ExclusionPaths) != 0 {
		t.Fatalf("unexpected remove path response: %+v", res)
	}

	res = defender.ExclusionResult{}
	doJSON(t, ts, http.MethodPost, "/api/v1/defender/exclusion", defender.ExclusionRequest{
		Action: "remove", Kind: "process", Target: `btrfs-win-go.exe`, Confirmed: false,
	}, http.StatusOK, &res)
	if !res.OK || len(res.Status.ExclusionProcesses) != 0 {
		t.Fatalf("unexpected remove process response: %+v", res)
	}

	// 6. Verify all mutations and rejections were audited in /api/v1/jobs
	var jobsResp struct {
		Jobs []JobRecord `json:"jobs"`
	}
	doJSON(t, ts, http.MethodGet, "/api/v1/jobs", nil, http.StatusOK, &jobsResp)
	var okAdd, okRemove, errCount int
	for _, j := range jobsResp.Jobs {
		if j.Action == "defender.exclusion.add" && j.Status == "ok" {
			okAdd++
		}
		if j.Action == "defender.exclusion.remove" && j.Status == "ok" {
			okRemove++
		}
		if strings.HasPrefix(j.Action, "defender.exclusion.") && j.Status == "error" {
			errCount++
		}
	}
	if okAdd != 2 || okRemove != 2 || errCount < 6 {
		t.Fatalf("unexpected defender job audit counts: okAdd=%d okRemove=%d errCount=%d jobs=%+v", okAdd, okRemove, errCount, jobsResp.Jobs)
	}
}
