//go:build windows

package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"fmt"
	"math/big"
	"os"
	"testing"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// deleteFirmwareVariable removes a variable: a zero-size write deletes it.
func deleteFirmwareVariable(name, guid string) error {
	namePtr, _ := windows.UTF16PtrFromString(name)
	guidPtr, _ := windows.UTF16PtrFromString(guid)
	ok, _, err := procSetFirmwareEnvironmentVariableExW.Call(uintptr(unsafe.Pointer(namePtr)), uintptr(unsafe.Pointer(guidPtr)),
		0, 0, uintptr(efiVariableNVBSRT))
	if ok == 0 {
		return err
	}
	return nil
}

// TestQueueMOKEnrollmentOnFirmware runs the app's own MOK request path
// against the firmware of the Windows machine it runs on: the elevated
// privilege, the two variable writes under the shim GUID, and the read-back.
// It writes real NVRAM, so it runs only when WOOTC_MOK_FIRMWARE=1, and it
// deletes the request again. A pending request found at the start fails the
// test without a write: it belongs to someone else.
func TestQueueMOKEnrollmentOnFirmware(t *testing.T) {
	if os.Getenv("WOOTC_MOK_FIRMWARE") != "1" {
		t.Skip("set WOOTC_MOK_FIRMWARE=1 on a disposable UEFI Windows machine")
	}
	if err := enableFirmwareVariableAccess(); err != nil {
		t.Fatalf("firmware variable privilege: %v", err)
	}
	for _, name := range []string{"MokNew", "MokAuth"} {
		existing, err := readFirmwareVariable(name, shimLockGUID)
		if err != nil {
			t.Fatalf("reading %s before the test: %v", name, err)
		}
		if existing != nil {
			t.Fatalf("%s already holds a pending request; refusing to touch it", name)
		}
	}

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	template := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "wootc MOK firmware test"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	const password = "universalblue"

	t.Cleanup(func() {
		for _, name := range []string{"MokNew", "MokAuth"} {
			if err := deleteFirmwareVariable(name, shimLockGUID); err != nil {
				t.Errorf("deleting %s: %v", name, err)
			}
			if left, _ := readFirmwareVariable(name, shimLockGUID); left != nil {
				t.Errorf("%s is still pending after cleanup", name)
			}
		}
	})

	queued, err := queueMOKEnrollment([][]byte{der}, password)
	if err != nil {
		t.Fatalf("queueMOKEnrollment: %v", err)
	}
	if queued != 1 {
		t.Fatalf("queued %d certificates, want 1", queued)
	}

	wantNew, wantAuth, err := mokRequest([][]byte{der}, password)
	if err != nil {
		t.Fatal(err)
	}
	evidence := ""
	for _, v := range []struct {
		name string
		want []byte
	}{{"MokNew", wantNew}, {"MokAuth", wantAuth}} {
		got, err := readFirmwareVariable(v.name, shimLockGUID)
		if err != nil {
			t.Fatalf("reading %s back: %v", v.name, err)
		}
		if string(got) != string(v.want) {
			t.Fatalf("%s on the firmware differs from the request the app built", v.name)
		}
		line := fmt.Sprintf("%s bytes=%d sha256=%x", v.name, len(got), sha256.Sum256(got))
		t.Log(line)
		evidence += line + "\n"
	}
	if out := os.Getenv("WOOTC_MOK_FIRMWARE_OUT"); out != "" {
		if err := os.WriteFile(out, []byte(evidence), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}
