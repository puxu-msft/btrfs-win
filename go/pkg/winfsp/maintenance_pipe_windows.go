//go:build windows

package winfsp

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

// MaintenancePipeError is returned when the mounted engine rejects a maintenance RPC with ERR\tCODE\tMSG.
type MaintenancePipeError struct {
	Code    string
	Message string
}

func (e *MaintenancePipeError) Error() string {
	if e.Code != "" {
		return fmt.Sprintf("%s: %s", e.Code, e.Message)
	}
	return e.Message
}

// HandleMaintenanceControlCommand processes MAINT_START / MAINT_STATUS / MAINT_CANCEL frames on the
// mounted control pipe server and returns the response frame without ever blocking the pipe loop.
func HandleMaintenanceControlCommand(fs *btrfs.FS, cmd, arg string) (string, bool) {
	if fs == nil {
		return "ERR\tUNAVAILABLE\tmounted filesystem is unavailable", true
	}
	maint := fs.Maintenance()
	switch cmd {
	case "MAINT_START":
		var req btrfs.MaintenanceStartRequest
		if err := json.Unmarshal([]byte(arg), &req); err != nil {
			return "ERR\tINVALID\t" + sanitizePipeLine(err.Error()), true
		}
		st, err := maint.Start(req, "pipe")
		if err != nil {
			code := "FAILED"
			switch {
			case errors.Is(err, btrfs.ErrMaintenanceBusy):
				code = "BUSY"
			case errors.Is(err, btrfs.ErrReadOnlyFS):
				code = "READ_ONLY"
			case errors.Is(err, btrfs.ErrClosed):
				code = "CLOSED"
			default:
				if strings.Contains(err.Error(), "invalid") || strings.Contains(err.Error(), "unknown") {
					code = "INVALID"
				}
			}
			return fmt.Sprintf("ERR\t%s\t%s", code, sanitizePipeLine(err.Error())), true
		}
		b, err := json.Marshal(st)
		if err != nil {
			return "ERR\tFAILED\t" + sanitizePipeLine(err.Error()), true
		}
		return "OK\t" + string(b), true

	case "MAINT_STATUS":
		filterType := parseOptionalTypeArg(arg)
		st := maint.Status(filterType)
		b, err := json.Marshal(st)
		if err != nil {
			return "ERR\tFAILED\t" + sanitizePipeLine(err.Error()), true
		}
		return "OK\t" + string(b), true

	case "MAINT_CANCEL":
		filterType := parseOptionalTypeArg(arg)
		st, err := maint.Cancel(filterType)
		if err != nil {
			code := "FAILED"
			if errors.Is(err, btrfs.ErrMaintenanceNotRunning) {
				code = "NOT_RUNNING"
			}
			return fmt.Sprintf("ERR\t%s\t%s", code, sanitizePipeLine(err.Error())), true
		}
		b, err := json.Marshal(st)
		if err != nil {
			return "ERR\tFAILED\t" + sanitizePipeLine(err.Error()), true
		}
		return "OK\t" + string(b), true

	default:
		return "", false
	}
}

func parseOptionalTypeArg(arg string) string {
	trimmed := strings.TrimSpace(arg)
	if trimmed == "" {
		return ""
	}
	if strings.HasPrefix(trimmed, "{") {
		var body struct {
			Type string `json:"type"`
		}
		if err := json.Unmarshal([]byte(trimmed), &body); err == nil {
			return strings.TrimSpace(body.Type)
		}
	}
	return trimmed
}

func sanitizePipeLine(s string) string {
	return strings.NewReplacer("\r", " ", "\n", " ", "\t", " ").Replace(s)
}

func parseMaintenancePipeReply(reply string) (btrfs.MaintenanceStatus, error) {
	if strings.HasPrefix(reply, "OK\t") {
		var st btrfs.MaintenanceStatus
		if err := json.Unmarshal([]byte(reply[3:]), &st); err != nil {
			return btrfs.MaintenanceStatus{}, fmt.Errorf("winfsp: decode maintenance status: %w", err)
		}
		return st, nil
	}
	if strings.HasPrefix(reply, "ERR\t") {
		rest := reply[4:]
		if tab := strings.IndexByte(rest, '\t'); tab >= 0 {
			return btrfs.MaintenanceStatus{}, &MaintenancePipeError{
				Code:    rest[:tab],
				Message: rest[tab+1:],
			}
		}
		return btrfs.MaintenanceStatus{}, &MaintenancePipeError{Code: "ERROR", Message: rest}
	}
	return btrfs.MaintenanceStatus{}, fmt.Errorf("winfsp: unexpected control pipe reply %q", reply)
}

func sendMaintenanceFrame(pipeName, frame string, timeout time.Duration) (btrfs.MaintenanceStatus, error) {
	if timeout <= 0 {
		timeout = 10 * time.Second
	}
	conn, err := ConnectControlPipeClient(pipeName, timeout)
	if err != nil {
		return btrfs.MaintenanceStatus{}, err
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(timeout))
	if err := WriteControlFrame(conn, frame); err != nil {
		return btrfs.MaintenanceStatus{}, err
	}
	reply, ok, err := ReadControlFrame(conn)
	if err != nil {
		return btrfs.MaintenanceStatus{}, err
	}
	if !ok {
		return btrfs.MaintenanceStatus{}, fmt.Errorf("winfsp: control pipe %q closed without reply", pipeName)
	}
	return parseMaintenancePipeReply(reply)
}

// SendMaintenanceStart starts an online maintenance task over a mounted engine's control pipe.
func SendMaintenanceStart(pipeName string, req btrfs.MaintenanceStartRequest, timeout time.Duration) (btrfs.MaintenanceStatus, error) {
	b, err := json.Marshal(req)
	if err != nil {
		return btrfs.MaintenanceStatus{}, err
	}
	return sendMaintenanceFrame(pipeName, "MAINT_START\t"+string(b), timeout)
}

// SendMaintenanceStatus queries the current/last online maintenance status over a control pipe.
func SendMaintenanceStatus(pipeName, filterType string, timeout time.Duration) (btrfs.MaintenanceStatus, error) {
	frame := "MAINT_STATUS"
	if strings.TrimSpace(filterType) != "" {
		b, _ := json.Marshal(map[string]string{"type": strings.TrimSpace(filterType)})
		frame = "MAINT_STATUS\t" + string(b)
	}
	return sendMaintenanceFrame(pipeName, frame, timeout)
}

// SendMaintenanceCancel cancels a running online maintenance task over a control pipe.
func SendMaintenanceCancel(pipeName, filterType string, timeout time.Duration) (btrfs.MaintenanceStatus, error) {
	frame := "MAINT_CANCEL"
	if strings.TrimSpace(filterType) != "" {
		b, _ := json.Marshal(map[string]string{"type": strings.TrimSpace(filterType)})
		frame = "MAINT_CANCEL\t" + string(b)
	}
	return sendMaintenanceFrame(pipeName, frame, timeout)
}

// RunMaintenanceViaPipe starts an online maintenance task and polls MAINT_STATUS until completion
// (or until waitTimeout elapses).
func RunMaintenanceViaPipe(pipeName string, req btrfs.MaintenanceStartRequest, waitTimeout time.Duration) (btrfs.MaintenanceStatus, error) {
	if waitTimeout <= 0 {
		waitTimeout = 10 * time.Minute
	}
	st, err := SendMaintenanceStart(pipeName, req, 15*time.Second)
	if err != nil {
		return btrfs.MaintenanceStatus{}, err
	}
	deadline := time.Now().Add(waitTimeout)
	for st.State == btrfs.MaintStateRunning {
		if time.Now().After(deadline) {
			return st, fmt.Errorf("winfsp: timed out waiting for online %s on pipe %q", req.Type, pipeName)
		}
		time.Sleep(40 * time.Millisecond)
		next, serr := SendMaintenanceStatus(pipeName, req.Type, 10*time.Second)
		if serr != nil {
			return st, serr
		}
		st = next
	}
	return st, nil
}
