//go:build windows

package launcher

import (
	"errors"
	"fmt"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/mgr"
)

var (
	advapi32DLL         = windows.NewLazySystemDLL("advapi32.dll")
	procRegDeleteKeyExW = advapi32DLL.NewProc("RegDeleteKeyExW")
)

type windowsBackend struct{}

func newPlatformBackend() Backend { return windowsBackend{} }

func (windowsBackend) IsAdmin() bool {
	return windows.GetCurrentProcessToken().IsElevated()
}

func (windowsBackend) QueryLauncherService() LauncherServiceStatus {
	// Read-only SCM query (SC_MANAGER_CONNECT works for non-admin users).
	hScm, err := windows.OpenSCManager(nil, nil, windows.SC_MANAGER_CONNECT)
	if err != nil {
		return LauncherServiceStatus{Installed: false, State: "unknown", Error: err.Error()}
	}
	m := &mgr.Mgr{Handle: hScm}
	defer m.Disconnect()

	hSvc, err := windows.OpenService(m.Handle, windows.StringToUTF16Ptr(WinFspLauncherServiceName),
		windows.SERVICE_QUERY_STATUS|windows.SERVICE_QUERY_CONFIG)
	if err != nil {
		if errors.Is(err, windows.ERROR_SERVICE_DOES_NOT_EXIST) {
			return LauncherServiceStatus{Installed: false, State: "not-installed", StartType: "none"}
		}
		return LauncherServiceStatus{Installed: false, State: "unknown", Error: err.Error()}
	}
	s := &mgr.Service{Name: WinFspLauncherServiceName, Handle: hSvc}
	defer s.Close()

	st := LauncherServiceStatus{Installed: true, State: "unknown", StartType: "unknown"}
	if q, qerr := s.Query(); qerr == nil {
		st.State = serviceStateName(q.State)
	} else {
		st.Error = qerr.Error()
	}
	if cfg, cerr := s.Config(); cerr == nil {
		st.StartType = startTypeName(cfg.StartType)
	}
	return st
}

func serviceStateName(state svc.State) string {
	switch state {
	case svc.Stopped:
		return "Stopped"
	case svc.StartPending:
		return "StartPending"
	case svc.StopPending:
		return "StopPending"
	case svc.Running:
		return "Running"
	case svc.ContinuePending:
		return "ContinuePending"
	case svc.PausePending:
		return "PausePending"
	case svc.Paused:
		return "Paused"
	default:
		return fmt.Sprintf("State(%d)", state)
	}
}

func startTypeName(startType uint32) string {
	switch startType {
	case mgr.StartAutomatic:
		return "Automatic"
	case mgr.StartManual:
		return "Manual"
	case mgr.StartDisabled:
		return "Disabled"
	default:
		return fmt.Sprintf("StartType(%d)", startType)
	}
}

func (windowsBackend) ReadServiceRecord(serviceName string) (ServiceRecord, error) {
	subKey := WinFspServicesSubKey32 + `\` + serviceName
	rec := ServiceRecord{
		KeyPath: WinFspServicesFullRegPath + `\` + serviceName,
	}
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, subKey, registry.QUERY_VALUE|registry.WOW64_32KEY)
	if err != nil {
		if errors.Is(err, registry.ErrNotExist) || errors.Is(err, windows.ERROR_FILE_NOT_FOUND) {
			return rec, nil
		}
		return rec, fmt.Errorf("launcher: query registry %s: %w", rec.KeyPath, err)
	}
	defer k.Close()

	rec.Registered = true
	if v, _, err := k.GetStringValue("Executable"); err == nil {
		rec.Executable = v
	}
	if v, _, err := k.GetStringValue("CommandLine"); err == nil {
		rec.CommandLine = v
	}
	if v, _, err := k.GetStringValue("WorkDirectory"); err == nil {
		rec.WorkDirectory = v
	}
	if v, _, err := k.GetStringValue("Security"); err == nil {
		rec.Security = v
	}
	if v, _, err := k.GetIntegerValue("JobControl"); err == nil {
		rec.JobControl = uint32(v)
		rec.HasJobControl = true
	}
	if v, _, err := k.GetIntegerValue("Credentials"); err == nil {
		rec.Credentials = uint32(v)
	}
	return rec, nil
}

func (windowsBackend) WriteServiceRecord(cfg ServiceRegConfig) error {
	subKey := WinFspServicesSubKey32 + `\` + cfg.ServiceName
	k, _, err := registry.CreateKey(registry.LOCAL_MACHINE, subKey, registry.SET_VALUE|registry.WOW64_32KEY)
	if err != nil {
		return fmt.Errorf("launcher: create registry key %s\\%s: %w", WinFspServicesFullRegPath, cfg.ServiceName, err)
	}
	defer k.Close()

	if err := k.SetStringValue("Executable", cfg.Executable); err != nil {
		return fmt.Errorf("launcher: set Executable: %w", err)
	}
	if err := k.SetStringValue("CommandLine", cfg.CommandLine); err != nil {
		return fmt.Errorf("launcher: set CommandLine: %w", err)
	}
	if err := k.SetDWordValue("JobControl", cfg.JobControl); err != nil {
		return fmt.Errorf("launcher: set JobControl: %w", err)
	}
	if cfg.WorkDirectory != "" {
		if err := k.SetStringValue("WorkDirectory", cfg.WorkDirectory); err != nil {
			return fmt.Errorf("launcher: set WorkDirectory: %w", err)
		}
	} else {
		_ = k.DeleteValue("WorkDirectory")
	}
	if cfg.Security != "" {
		if err := k.SetStringValue("Security", cfg.Security); err != nil {
			return fmt.Errorf("launcher: set Security: %w", err)
		}
	} else {
		_ = k.DeleteValue("Security")
	}
	return nil
}

func (windowsBackend) DeleteServiceRecord(serviceName string) (bool, error) {
	subKey := WinFspServicesSubKey32 + `\` + serviceName
	p16, err := windows.UTF16PtrFromString(subKey)
	if err != nil {
		return false, err
	}
	r0, _, _ := procRegDeleteKeyExW.Call(
		uintptr(windows.HKEY_LOCAL_MACHINE),
		uintptr(unsafe.Pointer(p16)),
		uintptr(windows.KEY_WOW64_32KEY),
		0,
	)
	if r0 != 0 {
		errno := syscall.Errno(r0)
		if errors.Is(errno, windows.ERROR_FILE_NOT_FOUND) {
			return false, nil
		}
		return false, fmt.Errorf("launcher: delete registry key %s\\%s: %w", WinFspServicesFullRegPath, serviceName, errno)
	}
	return true, nil
}
