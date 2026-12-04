package main

import (
	"bytes"
	"crypto/sha256"
	"crypto/x509"
	"encoding/binary"
	"fmt"
	"unicode/utf16"
)

// Machine Owner Key enrollment requests, in the format `mokutil --import`
// writes and shim's MokManager reads. The request is only a proposal:
// MokManager shows it at the next boot and enrolls nothing until the person
// at the keyboard confirms it and types the password. That confirmation is
// deliberate in shim's design and cannot be automated, so the app must tell
// the person about the one blue screen before it restarts.

// shimLockGUID owns the MOK variables (MokNew, MokAuth, MokListRT).
const shimLockGUID = "{605DAB50-E046-4300-ABB6-3DD810DD8B23}"

// shimLockOwner is shimLockGUID in EFI_GUID byte layout; mokutil records it as
// the owner of each signature it imports.
var shimLockOwner = []byte{0x50, 0xab, 0x5d, 0x60, 0x46, 0xe0, 0x00, 0x43, 0xab, 0xb6, 0x3d, 0xd8, 0x10, 0xdd, 0x8b, 0x23}

// mokRequest builds MokNew (one EFI_SIGNATURE_LIST per certificate) and
// MokAuth (SHA-256 of MokNew followed by the UCS-2 password, the 32-byte
// form MokManager accepts next to the crypt form).
func mokRequest(certs [][]byte, password string) (mokNew, mokAuth []byte, err error) {
	if len(certs) == 0 {
		return nil, nil, fmt.Errorf("no certificates to enroll")
	}
	if len(password) < 1 || len(password) > 16 {
		// MokManager reads at most 16 characters.
		return nil, nil, fmt.Errorf("MOK password must be 1 to 16 characters")
	}
	var list bytes.Buffer
	for _, der := range certs {
		if _, err := x509.ParseCertificate(der); err != nil {
			return nil, nil, fmt.Errorf("not an X.509 certificate: %w", err)
		}
		signatureSize := uint32(16 + len(der))
		list.Write(efiCertX509GUID[:])
		binary.Write(&list, binary.LittleEndian, uint32(28)+signatureSize) // SignatureListSize
		binary.Write(&list, binary.LittleEndian, uint32(0))                // SignatureHeaderSize
		binary.Write(&list, binary.LittleEndian, signatureSize)            // SignatureSize
		list.Write(shimLockOwner)
		list.Write(der)
	}
	mokNew = list.Bytes()
	hash := sha256.New()
	hash.Write(mokNew)
	for _, unit := range utf16.Encode([]rune(password)) {
		binary.Write(hash, binary.LittleEndian, unit)
	}
	return mokNew, hash.Sum(nil), nil
}

// mokAlreadyEnrolled reports whether a certificate is in MokListRT, the
// runtime mirror of the enrolled keys that shim publishes on each boot.
func mokAlreadyEnrolled(mokListRT, der []byte) bool {
	return len(der) > 0 && bytes.Contains(mokListRT, der)
}
