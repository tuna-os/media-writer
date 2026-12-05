package main

import (
	"fmt"
	"strconv"
	"strings"
)

// normalizeBitLockerRecoveryPassword accepts the two staging representations,
// validates BitLocker's group checksums, and returns cryptsetup's canonical form.
// Errors never include recovery-key material.
func normalizeBitLockerRecoveryPassword(raw string) (string, error) {
	raw = strings.TrimSpace(raw)
	if len(raw) == 55 {
		for i := 6; i < 55; i += 7 {
			if raw[i] != '-' {
				return "", fmt.Errorf("invalid BitLocker recovery password format")
			}
		}
		raw = strings.ReplaceAll(raw, "-", "")
	}
	if len(raw) != 48 {
		return "", fmt.Errorf("invalid BitLocker recovery password length")
	}
	groups := make([]string, 0, 8)
	for i := 0; i < 48; i += 6 {
		group := raw[i : i+6]
		for _, digit := range group {
			if digit < '0' || digit > '9' {
				return "", fmt.Errorf("invalid BitLocker recovery password digits")
			}
		}
		value, err := strconv.Atoi(group)
		if err != nil || value%11 != 0 || value/11 > 65535 {
			return "", fmt.Errorf("invalid BitLocker recovery password checksum")
		}
		groups = append(groups, group)
	}
	return strings.Join(groups, "-"), nil
}

// classifyBitLockerVolume maps Get-BitLockerVolume's VolumeStatus and
// ProtectionStatus to "off" | "on" | "encrypting" | "decrypting".
//
// The conversion status decides, not the protection status. Windows 11
// Device Encryption leaves a volume FullyEncrypted with protection Off
// until a Microsoft account backs up its key (a "clear key"). Linux sees
// that volume as BitLocker ciphertext, so the deployer cannot read a
// root.disk placed on it. Reading only ProtectionStatus called that volume
// "off" and put root.disk on it (E2E run 47529793442: "/dev/sda3=BitLocker
// (skipped)", "Could not find /wootc/disks/root.disk on any partition").
// A paused conversion still holds ciphertext, so it counts as in progress.
// An unknown status counts as encrypted: the safe answer keeps root.disk
// off the volume.
func classifyBitLockerVolume(volumeStatus, protectionStatus string) string {
	switch strings.TrimSpace(volumeStatus) {
	case "", "FullyDecrypted":
		if strings.TrimSpace(protectionStatus) == "On" {
			return "on"
		}
		return "off"
	case "EncryptionInProgress", "EncryptionPaused":
		return "encrypting"
	case "DecryptionInProgress", "DecryptionPaused":
		return "decrypting"
	default:
		return "on"
	}
}

// classifyManageBdeStatus applies the same rule to `manage-bde -status`
// output, the fallback when the BitLocker cmdlets are missing. Output with
// no conversion status line means the volume has no BitLocker metadata.
func classifyManageBdeStatus(text string) string {
	var conversion, protection string
	for _, line := range strings.Split(text, "\n") {
		key, value, ok := strings.Cut(strings.TrimSpace(line), ":")
		if !ok {
			continue
		}
		switch strings.TrimSpace(key) {
		case "Conversion Status":
			conversion = strings.TrimSpace(value)
		case "Protection Status":
			protection = strings.TrimSpace(value)
		}
	}
	protected := strings.HasPrefix(protection, "Protection On")
	switch {
	case conversion == "", conversion == "Fully Decrypted":
		if protected {
			return "on"
		}
		return "off"
	case strings.HasPrefix(conversion, "Encryption"):
		return "encrypting"
	case strings.HasPrefix(conversion, "Decryption"):
		return "decrypting"
	default:
		return "on"
	}
}
