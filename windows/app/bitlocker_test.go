package main

import (
	"strings"
	"testing"
)

func TestNormalizeBitLockerRecoveryPassword(t *testing.T) {
	const canonical = "013574-062458-099132-038016-086790-025795-074679-720885"
	for _, input := range []string{canonical, strings.ReplaceAll(canonical, "-", ""), canonical + "\r\n"} {
		got, err := normalizeBitLockerRecoveryPassword(input)
		if err != nil || got != canonical {
			t.Fatalf("valid fixture did not canonicalize (length %d): %v", len(input), err)
		}
	}
	// Repetition is not a format error: 111111 / 11 = 10101, within
	// BitLocker's uint16 group domain. Entropy is not this parser's policy.
	if got, err := normalizeBitLockerRecoveryPassword(strings.Repeat("1", 48)); err != nil || got != strings.TrimSuffix(strings.Repeat("111111-", 8), "-") {
		t.Fatalf("valid repeated-digit groups refused: %v", err)
	}
	for _, input := range []string{
		"", strings.Repeat("9", 48), strings.Repeat("a", 48),
		strings.Replace(canonical, "013574", "013575", 1),
		strings.Replace(canonical, "720885", "720896", 1),
		strings.Replace(canonical, "-", "+", 1),
		canonical + "-", "fixture-secret=" + canonical,
	} {
		if _, err := normalizeBitLockerRecoveryPassword(input); err == nil {
			t.Fatal("invalid recovery-password fixture accepted")
		} else if input != "" && strings.Contains(err.Error(), input) {
			t.Fatal("recovery-password error disclosed secret input")
		}
	}
}

func TestClassifyBitLockerVolume(t *testing.T) {
	for _, tc := range []struct{ status, protection, want string }{
		{"", "", "off"},
		{"FullyDecrypted", "Off", "off"},
		{"FullyDecrypted", "On", "on"},
		{"FullyEncrypted", "On", "on"},
		// Windows 11 Device Encryption before key backup: encrypted, clear
		// key, protection Off. Linux still sees ciphertext (run 47529793442).
		{"FullyEncrypted", "Off", "on"},
		{"FullyEncrypted", "Unknown", "on"},
		{"EncryptionInProgress", "Off", "encrypting"},
		{"EncryptionPaused", "Off", "encrypting"},
		{"DecryptionInProgress", "Off", "decrypting"},
		{"DecryptionPaused", "On", "decrypting"},
		{"SomeFutureStatus", "Off", "on"},
	} {
		if got := classifyBitLockerVolume(tc.status, tc.protection); got != tc.want {
			t.Errorf("classifyBitLockerVolume(%q, %q) = %q, want %q", tc.status, tc.protection, got, tc.want)
		}
	}
}

func TestClassifyManageBdeStatus(t *testing.T) {
	status := func(conversion, protection string) string {
		return "Volume C: [Windows]\r\n[OS Volume]\r\n\r\n" +
			"    Size:                 79.37 GB\r\n" +
			"    BitLocker Version:    2.0\r\n" +
			"    Conversion Status:    " + conversion + "\r\n" +
			"    Percentage Encrypted: 100.0%\r\n" +
			"    Protection Status:    " + protection + "\r\n"
	}
	for _, tc := range []struct{ text, want string }{
		{"", "off"},
		{"Volume C: [Windows]\r\n    Size: 79.37 GB\r\n", "off"},
		{status("Fully Decrypted", "Protection Off"), "off"},
		{status("Fully Encrypted", "Protection On"), "on"},
		{status("Fully Encrypted", "Protection Off"), "on"},
		{status("Used Space Only Encrypted", "Protection Off"), "on"},
		{status("Encryption in Progress", "Protection Off"), "encrypting"},
		{status("Encryption Paused", "Protection Off"), "encrypting"},
		{status("Decryption in Progress", "Protection Off"), "decrypting"},
		{status("Decryption Paused", "Protection Off"), "decrypting"},
	} {
		if got := classifyManageBdeStatus(tc.text); got != tc.want {
			t.Errorf("classifyManageBdeStatus(%q) = %q, want %q", tc.text, got, tc.want)
		}
	}
}
