package main

import (
	"bytes"
	"context"
	"encoding/json"
	"strings"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/defender"
)

type cliMockDefenderBackend struct {
	isAdmin bool
	paths   []string
	procs   []string
}

func (m *cliMockDefenderBackend) IsAdmin() bool { return m.isAdmin }

func (m *cliMockDefenderBackend) QueryStatus(_ context.Context) (defender.Status, error) {
	return defender.Status{
		Available:                 true,
		AntivirusEnabled:          true,
		RealTimeProtectionEnabled: true,
		ExclusionPaths:            append([]string{}, m.paths...),
		ExclusionProcesses:        append([]string{}, m.procs...),
	}, nil
}

func (m *cliMockDefenderBackend) ApplyExclusion(_ context.Context, action, kind, target string) error {
	list := &m.paths
	if kind == "process" {
		list = &m.procs
	}
	if action == "add" {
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

func TestDefenderCLISubcommands(t *testing.T) {
	mb := &cliMockDefenderBackend{isAdmin: true}
	mgr := defender.NewManager(mb)

	// status -json
	var buf bytes.Buffer
	if err := runDefenderCLI(mgr, []string{"status", "-json"}, &buf); err != nil {
		t.Fatalf("status -json failed: %v", err)
	}
	var st defender.Status
	if err := json.Unmarshal(buf.Bytes(), &st); err != nil {
		t.Fatalf("unmarshal status JSON: %v", err)
	}
	if !st.Available || !st.CanManage || len(st.ExclusionPaths) != 0 {
		t.Fatalf("unexpected CLI status: %+v", st)
	}

	// add without -confirm must fail
	buf.Reset()
	err := runDefenderCLI(mgr, []string{"add", `Z:\`}, &buf)
	if de, ok := defender.AsError(err); !ok || de.Code != defender.CodeConfirmationRequired {
		t.Fatalf("expected CONFIRMATION_REQUIRED, got %v", err)
	}

	// add -confirm C:\ must fail with UNSAFE_TARGET
	buf.Reset()
	err = runDefenderCLI(mgr, []string{"add", "-confirm", `C:\`}, &buf)
	if de, ok := defender.AsError(err); !ok || de.Code != defender.CodeUnsafeTarget {
		t.Fatalf("expected UNSAFE_TARGET, got %v", err)
	}

	// add -confirm Z:\ succeeds
	buf.Reset()
	if err := runDefenderCLI(mgr, []string{"add", "-confirm", `Z:\`}, &buf); err != nil {
		t.Fatalf("add -confirm Z:\\ failed: %v", err)
	}
	if !strings.Contains(buf.String(), `Z:\`) {
		t.Fatalf("expected Z:\\ in output, got: %s", buf.String())
	}

	// add -confirm -process btrfs-win-go.exe succeeds
	buf.Reset()
	if err := runDefenderCLI(mgr, []string{"add", "-confirm", "-process", "btrfs-win-go.exe"}, &buf); err != nil {
		t.Fatalf("add process failed: %v", err)
	}

	// remove works without -confirm
	buf.Reset()
	if err := runDefenderCLI(mgr, []string{"remove", `Z:\`}, &buf); err != nil {
		t.Fatalf("remove path failed: %v", err)
	}
	buf.Reset()
	if err := runDefenderCLI(mgr, []string{"remove", "-process", "btrfs-win-go.exe"}, &buf); err != nil {
		t.Fatalf("remove process failed: %v", err)
	}
	if len(mb.paths) != 0 || len(mb.procs) != 0 {
		t.Fatalf("expected empty exclusions after removal, got paths=%v procs=%v", mb.paths, mb.procs)
	}
}
