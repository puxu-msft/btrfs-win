package winfsp

import (
	"encoding/json"
	"strings"
)

// CaseSensitiveControlRequest is sent over the local control pipe for CASE_GET / CASE_SET.
type CaseSensitiveControlRequest struct {
	Path   string `json:"path"`
	Enable bool   `json:"enable,omitempty"`
}

// CaseSensitiveControlResponse is returned over the local control pipe for CASE_GET / CASE_SET.
type CaseSensitiveControlResponse struct {
	Path                string `json:"path"`
	CaseSensitive       bool   `json:"caseSensitive"`
	VolumeCaseSensitive bool   `json:"volumeCaseSensitive"`
}

// HandleCaseSensitiveControlCommand processes CASE_GET and CASE_SET control pipe RPCs on a live Host.
func HandleCaseSensitiveControlCommand(host *Host, cmd, arg string) (string, bool) {
	if cmd != "CASE_GET" && cmd != "CASE_SET" {
		return "", false
	}
	if host == nil {
		return "ERR\tmount host is not active", true
	}
	var req CaseSensitiveControlRequest
	if err := json.Unmarshal([]byte(arg), &req); err != nil {
		return "ERR\tinvalid request JSON: " + sanitizePipeErr(err.Error()), true
	}
	target := strings.TrimSpace(req.Path)
	if target == "" {
		target = "/"
	}

	if cmd == "CASE_SET" {
		if err := host.SetDirCaseSensitiveByPath(target, req.Enable); err != nil {
			return "ERR\t" + sanitizePipeErr(err.Error()), true
		}
	}
	cs, err := host.GetDirCaseSensitiveByPath(target)
	if err != nil {
		return "ERR\t" + sanitizePipeErr(err.Error()), true
	}
	resp := CaseSensitiveControlResponse{
		Path:                WinPathToBtrfs(target),
		CaseSensitive:       cs,
		VolumeCaseSensitive: host.VolumeCaseSensitive(),
	}
	b, err := json.Marshal(resp)
	if err != nil {
		return "ERR\t" + sanitizePipeErr(err.Error()), true
	}
	return "OK\t" + string(b), true
}

func sanitizePipeErr(s string) string {
	return strings.NewReplacer("\r", " ", "\n", " ", "\t", " ").Replace(s)
}
