//go:build !windows

package vhdx

import "os"

func (d *Device) punchSparseHoleLocked(_ *os.File, _, _ int64) {}

func clearSparseFlag(_ *os.File, _ int64) error { return nil }
