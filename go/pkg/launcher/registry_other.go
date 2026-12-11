//go:build !windows

package launcher

import "fmt"

type unsupportedBackend struct{}

func newPlatformBackend() Backend { return unsupportedBackend{} }

func (unsupportedBackend) IsAdmin() bool { return false }

func (unsupportedBackend) QueryLauncherService() LauncherServiceStatus {
	return LauncherServiceStatus{Installed: false, State: "unsupported-os", StartType: "none"}
}

func (unsupportedBackend) ReadServiceRecord(serviceName string) (ServiceRecord, error) {
	return ServiceRecord{KeyPath: WinFspServicesFullRegPath + `\` + serviceName}, nil
}

func (unsupportedBackend) WriteServiceRecord(cfg ServiceRegConfig) error {
	return fmt.Errorf("launcher: Windows Registry registration is only supported on Windows")
}

func (unsupportedBackend) DeleteServiceRecord(serviceName string) (bool, error) {
	return false, fmt.Errorf("launcher: Windows Registry registration is only supported on Windows")
}
