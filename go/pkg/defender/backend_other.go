//go:build !windows

package defender

import (
	"context"
	"net/http"
)

type unsupportedBackend struct{}

func newPlatformBackend() Backend {
	return &unsupportedBackend{}
}

func (b *unsupportedBackend) IsAdmin() bool {
	return false
}

func (b *unsupportedBackend) QueryStatus(ctx context.Context) (Status, error) {
	return Status{
		Available:          false,
		IsAdmin:            false,
		CanManage:          false,
		ExclusionPaths:     []string{},
		ExclusionProcesses: []string{},
		Error:              "Windows Defender management is only supported on Windows",
	}, nil
}

func (b *unsupportedBackend) ApplyExclusion(ctx context.Context, action, kind, target string) error {
	return &Error{
		Code:       CodeDefenderUnavailable,
		HTTPStatus: http.StatusNotImplemented,
		Message:    "Windows Defender management is only supported on Windows",
	}
}
