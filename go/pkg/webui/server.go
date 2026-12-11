package webui

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
	"github.com/puxu/btrfs-win/go/pkg/defender"
)

// Config configures the Go Btrfs control-plane HTTP API server.
type Config struct {
	ListenAddr       string
	StateFile        string
	EngineSearchDirs []string
	Defender         *defender.Manager
}

// Server serves the frozen /api/v1/* REST control plane for btrfs-win (without embedded frontend assets;
// intended to run behind Caddy or standalone on 127.0.0.1:8787).
type Server struct {
	cfg       Config
	store     *Store
	leases    *VolumeLeaseManager
	mounts    *MountManager
	defender  *defender.Manager
	mux       *http.ServeMux
	enginesMu sync.RWMutex
	engines   []EngineInfo
	enginesAt time.Time
}

func NewServer(cfg Config) (*Server, error) {
	if cfg.ListenAddr == "" {
		cfg.ListenAddr = "127.0.0.1:8787"
	}
	store, err := NewStore(cfg.StateFile)
	if err != nil {
		return nil, err
	}
	defMgr := cfg.Defender
	if defMgr == nil {
		defMgr = defender.DefaultManager()
	}
	leases := NewVolumeLeaseManager()
	s := &Server{
		cfg:      cfg,
		store:    store,
		leases:   leases,
		mounts:   NewMountManager(leases),
		defender: defMgr,
		mux:      http.NewServeMux(),
	}
	s.registerRoutes()
	return s, nil
}

// Close gracefully unmounts all active WinFsp mounts supervised by this control plane.
func (s *Server) Close() {
	s.mounts.StopAll()
}

// Handler returns the root http.Handler with standard CORS and reverse-proxy header handling.
func (s *Server) Handler() http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Access-Control-Allow-Origin", "*")
		w.Header().Set("Access-Control-Allow-Methods", "GET, POST, PUT, PATCH, DELETE, OPTIONS")
		w.Header().Set("Access-Control-Allow-Headers", "Content-Type, Accept, X-Requested-With")
		if r.Method == http.MethodOptions {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		s.mux.ServeHTTP(w, r)
	})
}

func (s *Server) registerRoutes() {
	// Root health / service metadata (no embedded frontend; Caddy serves web/dist separately)
	s.mux.HandleFunc("GET /{$}", s.handleRootHealth)
	s.mux.HandleFunc("GET /api/v1/health", s.handleRootHealth)

	// System & Disks
	s.mux.HandleFunc("GET /api/v1/system", s.handleGetSystem)
	s.mux.HandleFunc("GET /api/v1/disks", s.handleGetDisks)

	// Windows Defender opt-in exclusion management (never invoked automatically)
	s.mux.HandleFunc("GET /api/v1/defender/status", s.handleGetDefenderStatus)
	s.mux.HandleFunc("POST /api/v1/defender/exclusion", s.handleDefenderExclusion)

	// Volumes registry & creation & inspection
	s.mux.HandleFunc("GET /api/v1/volumes", s.handleListVolumes)
	s.mux.HandleFunc("POST /api/v1/volumes/probe", s.handleProbeVolume)
	s.mux.HandleFunc("POST /api/v1/volumes/register", s.handleRegisterVolumes)
	s.mux.HandleFunc("POST /api/v1/volumes/create", s.handleCreateVolume)
	s.mux.HandleFunc("DELETE /api/v1/volumes/{id}", s.handleDeleteVolume)
	s.mux.HandleFunc("GET /api/v1/volumes/{id}/inspect", s.handleInspectVolume)

	// Mounts lifecycle
	s.mux.HandleFunc("GET /api/v1/mounts", s.handleListMounts)
	s.mux.HandleFunc("POST /api/v1/mounts", s.handleCreateMount)
	s.mux.HandleFunc("DELETE /api/v1/mounts/{id}", s.handleDeleteMount)

	// Subvolumes & Snapshots
	s.mux.HandleFunc("GET /api/v1/volumes/{id}/subvols", s.handleListSubvols)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/subvols", s.handleCreateSubvol)
	s.mux.HandleFunc("DELETE /api/v1/volumes/{id}/subvols", s.handleDeleteSubvol)
	s.mux.HandleFunc("PATCH /api/v1/volumes/{id}/subvols/ro", s.handleSetSubvolRO)
	s.mux.HandleFunc("PUT /api/v1/volumes/{id}/subvols/default", s.handleSetDefaultSubvol)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/snapshots", s.handleCreateSnapshot)

	// Maintenance operations (auto-routes to control pipe when volume is mounted; offline lease when unmounted)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/ops/scrub", s.handleOpScrub)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/ops/balance", s.handleOpBalance)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/ops/discard", s.handleOpDiscard)
	s.mux.HandleFunc("GET /api/v1/volumes/{id}/ops/maintenance", s.handleOpMaintenanceStatus)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/ops/maintenance/cancel", s.handleOpMaintenanceCancel)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/scrub", s.handleOpScrub)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/balance", s.handleOpBalance)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/discard", s.handleOpDiscard)
	s.mux.HandleFunc("GET /api/v1/volumes/{id}/maintenance", s.handleOpMaintenanceStatus)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/maintenance/cancel", s.handleOpMaintenanceCancel)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/ops/verify", s.handleOpVerify)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/ops/check", s.handleOpCheck)

	// Quota (squota)
	s.mux.HandleFunc("GET /api/v1/volumes/{id}/quota", s.handleGetQuota)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/quota/enable", s.handleEnableQuota)
	s.mux.HandleFunc("PUT /api/v1/volumes/{id}/quota/limit", s.handleSetQuotaLimit)

	// Files, Xattrs, Chattr, Reflink, Verity
	s.mux.HandleFunc("GET /api/v1/volumes/{id}/files", s.handleListFiles)
	s.mux.HandleFunc("DELETE /api/v1/volumes/{id}/files", s.handleDeleteFile)
	s.mux.HandleFunc("GET /api/v1/volumes/{id}/files/content", s.handleFileContent)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/files/mkdir", s.handleMkdir)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/files/upload", s.handleUploadFile)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/files/reflink", s.handleReflink)
	s.mux.HandleFunc("GET /api/v1/volumes/{id}/files/xattr", s.handleGetXattrs)
	s.mux.HandleFunc("PUT /api/v1/volumes/{id}/files/xattr", s.handleSetXattr)
	s.mux.HandleFunc("DELETE /api/v1/volumes/{id}/files/xattr", s.handleDeleteXattr)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/files/chattr", s.handleChattr)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/files/verity/enable", s.handleEnableVerity)
	s.mux.HandleFunc("GET /api/v1/volumes/{id}/files/verity/measure", s.handleMeasureVerity)

	// Send & Receive
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/send", s.handleSend)
	s.mux.HandleFunc("POST /api/v1/volumes/{id}/receive", s.handleReceive)

	// Jobs history
	s.mux.HandleFunc("GET /api/v1/jobs", s.handleListJobs)
}

func (s *Server) handleRootHealth(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{
		"service":      "btrfs-win-api",
		"controlPlane": "go",
		"version":      ControlPlaneVersion,
		"apiBase":      "/api/v1",
	})
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func writeAPIError(w http.ResponseWriter, status int, code, msg string) {
	writeJSON(w, status, APIErrorPayload{Error: msg, Code: code})
}

const maxJSONBodyBytes int64 = 4 << 20 // 4 MiB cap on control-plane JSON payloads

func decodeJSON(r *http.Request, dst any) error {
	return decodeJSONImpl(r, dst, false)
}

// decodeOptionalJSONStrict allows an empty request body (keeping zero defaults) while strictly
// rejecting malformed JSON or wrong field types (WEB-CHECK-BODY).
func decodeOptionalJSONStrict(r *http.Request, dst any) error {
	return decodeJSONImpl(r, dst, true)
}

func decodeJSONImpl(r *http.Request, dst any, allowEmpty bool) error {
	if r.Body == nil {
		if allowEmpty {
			return nil
		}
		return fmt.Errorf("empty request body")
	}
	limited := io.LimitReader(r.Body, maxJSONBodyBytes+1)
	raw, err := io.ReadAll(limited)
	if err != nil {
		return err
	}
	if int64(len(raw)) > maxJSONBodyBytes {
		return fmt.Errorf("JSON request body exceeds %d bytes", maxJSONBodyBytes)
	}
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		if allowEmpty {
			return nil
		}
		return fmt.Errorf("empty request body")
	}
	dec := json.NewDecoder(bytes.NewReader(trimmed))
	if err := dec.Decode(dst); err != nil {
		return err
	}
	// Reject trailing garbage after the first JSON value.
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return fmt.Errorf("unexpected trailing tokens in JSON body")
	}
	return nil
}

// requireVolume loads the registered volume by {id} path parameter or writes 404.
func (s *Server) requireVolume(w http.ResponseWriter, r *http.Request) (VolumeRecord, bool) {
	id := r.PathValue("id")
	rec, ok := s.store.GetVolume(id)
	if !ok {
		writeAPIError(w, http.StatusNotFound, "VOLUME_NOT_FOUND", fmt.Sprintf("volume %q not found", id))
		return VolumeRecord{}, false
	}
	return rec, true
}

// writeMountConflict writes HTTP 409 Conflict with live mountId and canUnmount metadata (mounted-retry-stale-id).
func writeMountConflict(w http.ResponseWriter, volName, mountID, mountPoint, engine string, canUnmount bool) {
	msg := fmt.Sprintf("volume %q is currently mounted (mountId=%s); unmount first before offline write operations", volName, mountID)
	if mountPoint != "" {
		msg = fmt.Sprintf("volume %q is currently mounted at %s (engine=%s, mountId=%s); unmount first before offline write operations",
			volName, mountPoint, engine, mountID)
	}
	writeJSON(w, http.StatusConflict, struct {
		Error      string `json:"error"`
		Code       string `json:"code"`
		MountID    string `json:"mountId"`
		CanUnmount bool   `json:"canUnmount"`
	}{
		Error:      msg,
		Code:       "VOLUME_MOUNTED",
		MountID:    mountID,
		CanUnmount: canUnmount,
	})
}

// acquireVolumeWriteLease atomically enforces mutual exclusion against active mounts AND
// concurrent offline RW operations (WEB-VOLUME-LEASE + mounted-retry-stale-id).
func (s *Server) acquireVolumeWriteLease(w http.ResponseWriter, vol VolumeRecord, opName string) (func(), bool) {
	if m, active := s.mounts.ActiveForVolume(vol.ID, vol.Devices); active {
		canUnmount := m.Status == "mounted" || m.Status == "mounting"
		writeMountConflict(w, vol.Name, m.ID, m.MountPoint, m.Engine, canUnmount)
		return nil, false
	}
	release, conflict, ok := s.leases.AcquireOp(opName, vol.Devices, 0)
	if !ok {
		if conflict != nil && conflict.IsMount {
			writeMountConflict(w, vol.Name, conflict.MountID, "", "", conflict.CanUnmount)
			return nil, false
		}
		holder := "another operation"
		if conflict != nil && conflict.Holder != "" {
			holder = conflict.Holder
		}
		writeAPIError(w, http.StatusConflict, "VOLUME_BUSY",
			fmt.Sprintf("volume %q is currently busy (%s); retry after completion", vol.Name, holder))
		return nil, false
	}
	return release, true
}

// requireNotMounted checks whether vol is currently mounted (legacy wrapper used where lease is acquired in callee).
func (s *Server) requireNotMounted(w http.ResponseWriter, vol VolumeRecord) bool {
	if m, active := s.mounts.ActiveForVolume(vol.ID, vol.Devices); active {
		canUnmount := m.Status == "mounted" || m.Status == "mounting"
		writeMountConflict(w, vol.Name, m.ID, m.MountPoint, m.Engine, canUnmount)
		return false
	}
	return true
}

// discoverEngines locates Go, C#, and Zig binaries and caches their inspect -backends capabilities.
func (s *Server) discoverEngines(forceRefresh bool) []EngineInfo {
	s.enginesMu.RLock()
	if !forceRefresh && len(s.engines) > 0 && time.Since(s.enginesAt) < 30*time.Second {
		out := make([]EngineInfo, len(s.engines))
		copy(out, s.engines)
		s.enginesMu.RUnlock()
		return out
	}
	s.enginesMu.RUnlock()

	exePath, _ := os.Executable()
	exeDir := filepath.Dir(exePath)
	cwd, _ := os.Getwd()

	// Build candidate root directories (executable dir, cwd, and parents up to 3 levels).
	roots := append([]string{}, s.cfg.EngineSearchDirs...)
	for _, base := range []string{exeDir, cwd} {
		cur := base
		for i := 0; i < 4 && cur != "" && cur != filepath.Dir(cur); i++ {
			roots = append(roots, cur)
			cur = filepath.Dir(cur)
		}
	}

	ext := ""
	if runtime.GOOS == "windows" {
		ext = ".exe"
	}

	specs := []struct {
		name      string
		relPaths  []string
		selfMatch bool
	}{
		{"go", []string{"btrfs-win-go" + ext, filepath.Join("go", "bin", "btrfs-win-go"+ext)}, true},
		{"csharp", []string{"btrfs-win-csharp" + ext, filepath.Join("csharp", "bin", "btrfs-win-csharp"+ext)}, false},
		{"zig", []string{"btrfs-win-zig" + ext, filepath.Join("zig", "bin", "btrfs-win-zig"+ext)}, false},
	}

	results := make([]EngineInfo, 0, len(specs))
	for _, sp := range specs {
		foundPath := ""
		for _, root := range roots {
			for _, rel := range sp.relPaths {
				cand := filepath.Join(root, rel)
				if st, err := os.Stat(cand); err == nil && !st.IsDir() {
					foundPath = cand
					break
				}
			}
			if foundPath != "" {
				break
			}
		}
		if foundPath == "" && sp.selfMatch && exePath != "" {
			if st, err := os.Stat(exePath); err == nil && !st.IsDir() && strings.Contains(strings.ToLower(filepath.Base(exePath)), "btrfs-win-go") {
				foundPath = exePath
			}
		}

		info := EngineInfo{
			Name:      sp.name,
			ActiveISA: []string{},
		}
		if foundPath != "" {
			info.Available = true
			info.Path = foundPath
			if st, err := os.Stat(foundPath); err == nil {
				info.SizeBytes = st.Size()
			}
			if sp.name == "go" {
				info.SupportsMkfs = true
				bi := btrfs.ActiveBackendInfo()
				info.ActiveISA = bi.CPU.EnabledList()
				info.BackendsRaw = formatGoBackendsRaw(bi)
			} else {
				raw, isa, supportsMkfs := probeExternalEngine(foundPath)
				info.BackendsRaw = raw
				info.ActiveISA = isa
				info.SupportsMkfs = supportsMkfs
			}
		} else if sp.name == "go" {
			// In-process Go engine is always available for API operations even during `go test`.
			bi := btrfs.ActiveBackendInfo()
			info.Available = true
			info.Path = exePath
			info.SupportsMkfs = true
			info.ActiveISA = bi.CPU.EnabledList()
			info.BackendsRaw = formatGoBackendsRaw(bi)
		}
		results = append(results, info)
	}

	s.enginesMu.Lock()
	s.engines = results
	s.enginesAt = time.Now()
	s.enginesMu.Unlock()
	return results
}

func (s *Server) findEngineBinary(name string) (EngineInfo, bool) {
	if name == "" {
		name = "go"
	}
	name = strings.ToLower(strings.TrimSpace(name))
	for _, e := range s.discoverEngines(false) {
		if e.Name == name && e.Available {
			return e, true
		}
	}
	return EngineInfo{}, false
}

func formatGoBackendsRaw(bi btrfs.BackendInfo) string {
	return fmt.Sprintf("BuildProfile: %s\nCodecBackend: %s\nHashBackend: %s\nCPUFeatures: %s\nCRC32C: %s\nXXHash64: %s\nSHA256: %s\nBlake2b: %s\nZlib: %s\nZstd: %s\nLZO: %s\nZeroScan: %s",
		bi.BuildProfile, bi.CodecBackend, bi.HashBackend, bi.CPU.String(),
		bi.CRC32CImpl, bi.XXHash64Impl, bi.SHA256Impl, bi.Blake2bImpl,
		bi.ZlibImpl, bi.ZstdImpl, bi.LZOImpl, bi.ZeroScanImpl)
}

func probeExternalEngine(binPath string) (string, []string, bool) {
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, binPath, "inspect", "-backends").CombinedOutput()
	raw := strings.TrimSpace(string(out))
	var isa []string
	if err == nil && raw != "" {
		isa = parseISAListFromBackends(raw)
	}
	if isa == nil {
		isa = []string{}
	}

	ctx2, cancel2 := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel2()
	helpOut, _ := exec.CommandContext(ctx2, binPath).CombinedOutput()
	supportsMkfs := strings.Contains(strings.ToLower(string(helpOut)), "mkfs")
	return raw, isa, supportsMkfs
}

func parseISAListFromBackends(raw string) []string {
	for _, line := range strings.Split(raw, "\n") {
		trim := strings.TrimSpace(line)
		lower := strings.ToLower(trim)
		if strings.HasPrefix(lower, "activeisa:") {
			val := strings.TrimSpace(trim[len("ActiveISA:"):])
			return splitISATokens(val)
		}
		if strings.HasPrefix(lower, "cpu_features:") || strings.HasPrefix(lower, "cpufeatures:") || strings.HasPrefix(lower, "cpu:") {
			if l := strings.IndexByte(trim, '['); l >= 0 {
				if r := strings.IndexByte(trim[l+1:], ']'); r >= 0 {
					return splitISATokens(trim[l+1 : l+1+r])
				}
			}
			if idx := strings.IndexByte(trim, ':'); idx >= 0 {
				return splitISATokens(trim[idx+1:])
			}
		}
	}
	return []string{}
}

func splitISATokens(s string) []string {
	var out []string
	var parts []string
	if strings.ContainsRune(s, ',') {
		parts = strings.Split(s, ",")
	} else {
		parts = strings.Fields(s)
	}
	for _, tok := range parts {
		tok = strings.TrimSpace(tok)
		if tok != "" && !strings.EqualFold(tok, "none") {
			out = append(out, tok)
		}
	}
	return out
}

// runExternalCLI invokes an external engine (csharp or zig) binary with args and returns combined output.
func runExternalCLI(binPath string, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	out, err := exec.CommandContext(ctx, binPath, args...).CombinedOutput()
	txt := strings.TrimSpace(string(out))
	if err != nil {
		if txt != "" {
			return txt, fmt.Errorf("%s: %w", txt, err)
		}
		return "", err
	}
	return txt, nil
}
