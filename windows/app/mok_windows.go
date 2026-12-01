//go:build windows

package main

import (
	"errors"
	"fmt"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	procGetFirmwareEnvironmentVariableExW = windows.NewLazySystemDLL("kernel32.dll").NewProc("GetFirmwareEnvironmentVariableExW")
	procSetFirmwareEnvironmentVariableExW = windows.NewLazySystemDLL("kernel32.dll").NewProc("SetFirmwareEnvironmentVariableExW")
)

// EFI variable attributes: non-volatile, boot service and runtime access, as
// mokutil sets them for MokNew and MokAuth.
const efiVariableNVBSRT = 0x00000001 | 0x00000002 | 0x00000004

// enableFirmwareVariableAccess turns on SeSystemEnvironmentPrivilege for this
// process. The app runs elevated; the privilege is present but disabled.
func enableFirmwareVariableAccess() error {
	var token windows.Token
	if err := windows.OpenProcessToken(windows.CurrentProcess(), windows.TOKEN_ADJUST_PRIVILEGES|windows.TOKEN_QUERY, &token); err != nil {
		return err
	}
	defer token.Close()
	var luid windows.LUID
	name, _ := windows.UTF16PtrFromString("SeSystemEnvironmentPrivilege")
	if err := windows.LookupPrivilegeValue(nil, name, &luid); err != nil {
		return err
	}
	privileges := windows.Tokenprivileges{PrivilegeCount: 1}
	privileges.Privileges[0] = windows.LUIDAndAttributes{Luid: luid, Attributes: windows.SE_PRIVILEGE_ENABLED}
	if err := windows.AdjustTokenPrivileges(token, false, &privileges, 0, nil, nil); err != nil {
		return err
	}
	// AdjustTokenPrivileges succeeds without assigning a privilege the token lacks.
	if errors.Is(windows.GetLastError(), windows.ERROR_NOT_ALL_ASSIGNED) {
		return fmt.Errorf("this account cannot change firmware variables")
	}
	return nil
}

func readFirmwareVariable(name, guid string) ([]byte, error) {
	namePtr, _ := windows.UTF16PtrFromString(name)
	guidPtr, _ := windows.UTF16PtrFromString(guid)
	buf := make([]byte, 64<<10)
	var attributes uint32
	n, _, err := procGetFirmwareEnvironmentVariableExW.Call(uintptr(unsafe.Pointer(namePtr)), uintptr(unsafe.Pointer(guidPtr)),
		uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)), uintptr(unsafe.Pointer(&attributes)))
	if n == 0 {
		if errors.Is(err, windows.ERROR_ENVVAR_NOT_FOUND) {
			return nil, nil
		}
		return nil, err
	}
	return buf[:n], nil
}

func writeFirmwareVariable(name, guid string, data []byte) error {
	namePtr, _ := windows.UTF16PtrFromString(name)
	guidPtr, _ := windows.UTF16PtrFromString(guid)
	ok, _, err := procSetFirmwareEnvironmentVariableExW.Call(uintptr(unsafe.Pointer(namePtr)), uintptr(unsafe.Pointer(guidPtr)),
		uintptr(unsafe.Pointer(&data[0])), uintptr(len(data)), uintptr(efiVariableNVBSRT))
	if ok == 0 {
		return fmt.Errorf("could not write firmware variable %s: %w", name, err)
	}
	return nil
}

// queueMOKEnrollment proposes the certificates that are not enrolled yet. It
// returns how many it queued; zero means no MokManager screen will appear.
// The request is read back: a firmware that drops it must not be reported as
// a queued enrollment.
func queueMOKEnrollment(certs [][]byte, password string) (int, error) {
	if err := enableFirmwareVariableAccess(); err != nil {
		return 0, err
	}
	enrolled, err := readFirmwareVariable("MokListRT", shimLockGUID)
	if err != nil {
		return 0, fmt.Errorf("reading the enrolled Machine Owner Keys: %w", err)
	}
	var pending [][]byte
	for _, der := range certs {
		if !mokAlreadyEnrolled(enrolled, der) {
			pending = append(pending, der)
		}
	}
	if len(pending) == 0 {
		return 0, nil
	}
	mokNew, mokAuth, err := mokRequest(pending, password)
	if err != nil {
		return 0, err
	}
	if err := writeFirmwareVariable("MokNew", shimLockGUID, mokNew); err != nil {
		return 0, err
	}
	if err := writeFirmwareVariable("MokAuth", shimLockGUID, mokAuth); err != nil {
		return 0, err
	}
	for name, want := range map[string][]byte{"MokNew": mokNew, "MokAuth": mokAuth} {
		got, err := readFirmwareVariable(name, shimLockGUID)
		if err != nil || string(got) != string(want) {
			return 0, fmt.Errorf("the firmware did not keep the %s request", name)
		}
	}
	return len(pending), nil
}
