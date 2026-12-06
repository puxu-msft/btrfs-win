//go:build windows

package defender

import (
	"bytes"
	"context"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"time"

	"golang.org/x/sys/windows"
)

type windowsBackend struct{}

func newPlatformBackend() Backend {
	return &windowsBackend{}
}

func (b *windowsBackend) IsAdmin() bool {
	var token windows.Token
	if err := windows.OpenProcessToken(windows.CurrentProcess(), windows.TOKEN_QUERY, &token); err != nil {
		return false
	}
	defer token.Close()
	return token.IsElevated()
}

func runEncodedPowerShell(ctx context.Context, script string, extraEnv ...string) ([]byte, error) {
	if _, hasDeadline := ctx.Deadline(); !hasDeadline {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, 45*time.Second)
		defer cancel()
	}
	encoded := EncodePowerShellCommand(script)
	cmd := exec.CommandContext(ctx, "powershell.exe", "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded)
	if len(extraEnv) > 0 {
		cmd.Env = append(os.Environ(), extraEnv...)
	}
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	if err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			msg = strings.TrimSpace(stdout.String())
		}
		if msg == "" {
			msg = err.Error()
		}
		return stdout.Bytes(), fmt.Errorf("%s", msg)
	}
	return stdout.Bytes(), nil
}

func (b *windowsBackend) QueryStatus(ctx context.Context) (Status, error) {
	out, err := runEncodedPowerShell(ctx, BuildStatusScript())
	if err != nil {
		return Status{
			Available:          false,
			ExclusionPaths:     []string{},
			ExclusionProcesses: []string{},
			Error:              err.Error(),
		}, err
	}
	st, parseErr := ParseStatusJSON(out)
	if parseErr != nil {
		return Status{
			Available:          false,
			ExclusionPaths:     []string{},
			ExclusionProcesses: []string{},
			Error:              parseErr.Error(),
		}, parseErr
	}
	return st, nil
}

func (b *windowsBackend) ApplyExclusion(ctx context.Context, action, kind, target string) error {
	script, err := BuildExclusionScript(action, kind, target)
	if err != nil {
		return &Error{
			Code:       CodeInvalidRequest,
			HTTPStatus: http.StatusBadRequest,
			Message:    err.Error(),
			Err:        err,
		}
	}
	if _, err := runEncodedPowerShell(ctx, script, DefenderTargetEnvVar+"="+target); err != nil {
		return &Error{
			Code:       CodeDefenderFailed,
			HTTPStatus: http.StatusInternalServerError,
			Message:    fmt.Sprintf("Windows Defender %s %s exclusion failed: %s", action, kind, err.Error()),
			Err:        err,
		}
	}
	return nil
}
