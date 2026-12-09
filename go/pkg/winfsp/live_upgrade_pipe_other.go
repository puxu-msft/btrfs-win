//go:build !windows

package winfsp

import (
	"context"
	"fmt"
	"time"
)

type ControlPipeConn struct{}

func CreateControlPipeServer(_ string) (*ControlPipeConn, error) {
	return nil, fmt.Errorf("winfsp: control pipe is only supported on Windows")
}

func (c *ControlPipeConn) WaitForConnection(_ context.Context) error {
	return fmt.Errorf("winfsp: control pipe is only supported on Windows")
}

func ConnectControlPipeClient(_ string, _ time.Duration) (*ControlPipeConn, error) {
	return nil, fmt.Errorf("winfsp: control pipe is only supported on Windows")
}

func (c *ControlPipeConn) SetContext(_ context.Context) {}
func (c *ControlPipeConn) SetDeadline(_ time.Time)      {}
func (c *ControlPipeConn) Read(_ []byte) (int, error)   { return 0, fmt.Errorf("winfsp: unsupported") }
func (c *ControlPipeConn) Write(_ []byte) (int, error) { return 0, fmt.Errorf("winfsp: unsupported") }
func (c *ControlPipeConn) Close() error                { return nil }

func SpawnDetachedStandby(_ string, _ string) (uint32, error) {
	return 0, fmt.Errorf("winfsp: live upgrade is only supported on Windows")
}

func CloseDuplicatedTakeoverHandles(_, _ int64) {}
