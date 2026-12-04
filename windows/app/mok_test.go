package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func testCertificate(t *testing.T, name string) []byte {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: name}, NotBefore: time.Now(), NotAfter: time.Now().Add(time.Hour)}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	return der
}

func TestMOKRequestIsOneSignatureListPerCertificate(t *testing.T) {
	a, b := testCertificate(t, "akmods"), testCertificate(t, "kernel")
	mokNew, mokAuth, err := mokRequest([][]byte{a, b}, "universalblue")
	if err != nil {
		t.Fatal(err)
	}
	offset := 0
	for _, der := range [][]byte{a, b} {
		if !bytes.Equal(mokNew[offset:offset+16], efiCertX509GUID[:]) {
			t.Fatal("signature type is not EFI_CERT_X509_GUID")
		}
		listSize := int(binary.LittleEndian.Uint32(mokNew[offset+16:]))
		headerSize := binary.LittleEndian.Uint32(mokNew[offset+20:])
		sigSize := int(binary.LittleEndian.Uint32(mokNew[offset+24:]))
		if headerSize != 0 || sigSize != 16+len(der) || listSize != 28+sigSize {
			t.Fatalf("sizes list=%d header=%d sig=%d for a %d-byte certificate", listSize, headerSize, sigSize, len(der))
		}
		if !bytes.Equal(mokNew[offset+28:offset+44], shimLockOwner) || !bytes.Equal(mokNew[offset+44:offset+listSize], der) {
			t.Fatal("signature data is not owner + certificate")
		}
		offset += listSize
	}
	if offset != len(mokNew) {
		t.Fatalf("%d trailing bytes", len(mokNew)-offset)
	}
	// MokManager's compute_pw_hash: SHA-256 over the request, then the
	// password as CHAR16 code units.
	h := sha256.New()
	h.Write(mokNew)
	for _, c := range "universalblue" {
		h.Write([]byte{byte(c), 0})
	}
	if !bytes.Equal(mokAuth, h.Sum(nil)) {
		t.Fatal("MokAuth is not SHA-256(MokNew || UCS-2 password)")
	}
}

func TestMOKRequestRefusesWhatMokManagerCannotUse(t *testing.T) {
	good := testCertificate(t, "x")
	for name, c := range map[string]struct {
		certs    [][]byte
		password string
	}{
		"no certificates":   {nil, "pw"},
		"not a certificate": {[][]byte{[]byte("junk")}, "pw"},
		"empty password":    {[][]byte{good}, ""},
		"password too long": {[][]byte{good}, "seventeen-chars!!"},
	} {
		if _, _, err := mokRequest(c.certs, c.password); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestMOKAlreadyEnrolledFindsTheCertificateInMokListRT(t *testing.T) {
	enrolled, other := testCertificate(t, "enrolled"), testCertificate(t, "other")
	list, _, err := mokRequest([][]byte{enrolled}, "pw")
	if err != nil {
		t.Fatal(err)
	}
	if !mokAlreadyEnrolled(list, enrolled) || mokAlreadyEnrolled(list, other) {
		t.Fatal("enrollment check is wrong")
	}
}

func TestMOKPasswordMatchesTheCatalogRepositoryNotTheTag(t *testing.T) {
	catalog := []Image{
		{ImageRef: "ghcr.io/ublue-os/bazzite:stable", MokEnroll: "universalblue"},
		{ImageRef: "ghcr.io/tuna-os/bonito:gnome"},
	}
	digest := "@sha256:" + strings.Repeat("a", 64)
	if got := mokPasswordFor(catalog, "ghcr.io/ublue-os/bazzite"+digest); got != "universalblue" {
		t.Fatalf("bazzite: %q", got)
	}
	for _, image := range []string{"ghcr.io/tuna-os/bonito" + digest, "ghcr.io/ublue-os/bazzite-dx" + digest, "localhost:5000/bazzite" + digest} {
		if got := mokPasswordFor(catalog, image); got != "" {
			t.Errorf("%s: %q", image, got)
		}
	}
}

// TestMOKRequestFixture writes the app's MokNew and MokAuth for the native
// promotion proof (tests/vm-native), which queues them in OVMF and drives
// MokManager. It runs only when that harness sets WOOTC_MOK_REQUEST_OUT.
func TestMOKRequestFixture(t *testing.T) {
	out := os.Getenv("WOOTC_MOK_REQUEST_OUT")
	if out == "" {
		t.Skip("set by tests/vm-native/run-native-promotion.sh")
	}
	var certs [][]byte
	for _, path := range strings.Split(os.Getenv("WOOTC_MOK_CERTS"), ":") {
		der, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		certs = append(certs, der)
	}
	mokNew, mokAuth, err := mokRequest(certs, os.Getenv("WOOTC_MOK_PASSWORD"))
	if err != nil {
		t.Fatal(err)
	}
	for name, data := range map[string][]byte{"MokNew": mokNew, "MokAuth": mokAuth} {
		if err := os.WriteFile(filepath.Join(out, name), data, 0o600); err != nil {
			t.Fatal(err)
		}
	}
}
