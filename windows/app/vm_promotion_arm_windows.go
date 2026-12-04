//go:build windows

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"golang.org/x/sys/windows"
)

// armVMNativeBoot is the native promotion transaction: the stopped VM's own
// installed system starts natively at the next restart, from root.disk on
// the Windows volume, through the image's own signed boot chain.
//
// Windows stays the default. Only a one-time BCD boot is armed, so any
// restart after that one, or a chain the firmware refuses, lands in
// Windows. root.disk is not modified and the VM path keeps working.
func (a *App) armVMNativeBoot() (resultErr error) {
	release, err := acquireVMLock(managedVMRootDisk())
	if err != nil {
		return err
	}
	defer release()
	state, err := readVMState(vmStatePath(wootcDir()))
	if err != nil {
		return err
	}
	if state.Phase != vmStopped && state.Phase != vmReady {
		return fmt.Errorf("native boot needs the VM stopped cleanly first; it is %s", state.Phase)
	}
	if err := vmLaunchAllowed(state, managedVMRootDisk()); err != nil {
		return err
	}
	if err := verifyVMDiskReleased(state.DiskPath); err != nil {
		return err
	}
	journalPath := filepath.Join(previewDir(), "promotion.json")
	record, err := readVMPromotionRecord(journalPath)
	if err != nil {
		return fmt.Errorf("no verified native boot inputs: %w", err)
	}
	if record.Phase != "boot-inputs-verified" || record.InstallID != state.InstallID || record.DiskID != state.DiskID {
		return fmt.Errorf("native boot inputs are %q for another installation; prepare them again", record.Phase)
	}
	exportDir := filepath.Clean(record.ExportPath)
	if filepath.Dir(exportDir) != filepath.Clean(previewDir()) || !strings.HasPrefix(filepath.Base(exportDir), "native-boot-") {
		return fmt.Errorf("native boot inputs are outside this installation")
	}
	drive := strings.TrimSuffix(filepath.VolumeName(state.DiskPath), ":")
	hostUUID, err := ntfsHostUUID(drive)
	if err != nil {
		return err
	}
	expected := state
	expected.RunID = record.RunID
	manifest, nativeEntry, err := readVerifiedVMBootExport(exportDir, expected, hostUUID)
	if err != nil {
		return err
	}
	plan, err := vmPromotionESPPlan(manifest, nativeEntry, bootMenuLabel(effectiveBranding()))
	if err != nil {
		return err
	}

	// Secure Boot: the firmware must trust the Microsoft CA that signed this
	// image's shim. The same check and plain-language refusal as an install.
	sbOn, sbKnown := secureBootState()
	trusted, dbRead := trustedUefiAuthorities()
	shimGens, err := shimSigningAuthorities(filepath.Join(exportDir, "shimx64.efi"))
	if err != nil {
		return err
	}
	if sbOn && sbKnown && len(shimGens) == 0 {
		return fmt.Errorf("this Linux image's startup file is not signed by Microsoft, so your PC's Secure Boot would refuse it. Nothing has been changed")
	}
	if verdict := checkSecureBootChain(sbOn, sbKnown, dbRead, trusted, shimGens); verdict.Blocked {
		return fmt.Errorf("%s", verdict.Message)
	}

	// Linux mounts this volume read-write at the native boot; a hibernated
	// or Fast Startup volume must not be (docs/ntfs-on-linux.md).
	if err := disableFastStartup(); err != nil {
		return fmt.Errorf("turning off Fast Startup before Linux uses the Windows drive: %w", err)
	}

	espPath, err := findESP()
	if err != nil {
		return err
	}
	defer releaseESPLetter()
	var rels []string
	var need int64
	for _, f := range plan.Files {
		rels = append(rels, filepath.FromSlash(f.Rel))
		if f.Member != "" {
			info, err := os.Stat(filepath.Join(exportDir, f.Member))
			if err != nil {
				return err
			}
			need += info.Size()
		} else {
			need += int64(len(f.Content))
		}
	}
	if err := guardESPDestinations(espPath, rels); err != nil {
		return err
	}
	var freeBytes uint64
	espPtr, _ := syscall.UTF16PtrFromString(espPath)
	if err := windows.GetDiskFreeSpaceEx(espPtr, &freeBytes, nil, nil); err == nil && int64(freeBytes) < need+4<<20 {
		return fmt.Errorf("the EFI system partition has %d MB free and Linux needs %d MB there; nothing was changed", freeBytes>>20, (need+4<<20)>>20)
	}
	for _, f := range plan.Files {
		rel := filepath.FromSlash(f.Rel)
		dest := filepath.Join(espPath, rel)
		if err := os.MkdirAll(filepath.Dir(dest), 0o755); err != nil {
			return err
		}
		if err := stageESPFile(espPath, rel, func() error {
			if f.Member != "" {
				return copyFile(filepath.Join(exportDir, f.Member), dest)
			}
			return writeFileSynced(dest, f.Content)
		}); err != nil {
			return fmt.Errorf("staging %s: %w", f.Rel, err)
		}
	}

	// Machine Owner Keys, only for images the catalog says sign their own
	// modules, and only under Secure Boot. MokManager asks the person to
	// confirm at the next boot; nothing is enrolled without that.
	queued := 0
	if password := vmImageMokPassword(state.Image); password != "" && sbOn && sbKnown && len(manifest.MOKCertificates()) > 0 {
		var certs [][]byte
		for _, name := range manifest.MOKCertificates() {
			der, err := os.ReadFile(filepath.Join(exportDir, name))
			if err != nil {
				return err
			}
			certs = append(certs, der)
		}
		if queued, err = queueMOKEnrollment(certs, password); err != nil {
			return fmt.Errorf("queuing the image's signing keys for enrollment: %w", err)
		}
	}

	cfg := InstallConfig{ImageRef: state.Image, StorageDrive: drive, Bootloader: "grub2"}
	if err := configureBCDPath(cfg, plan.EFIPath); err != nil {
		return err
	}
	if err := armBootChain(); err != nil {
		return err
	}
	record.Phase = "armed"
	record.EFIPath = plan.EFIPath
	record.MOKQueued = queued
	record.Error = ""
	return writeVMPromotionRecord(journalPath, record)
}

// shimSigningAuthorities names the Microsoft UEFI CA generations that signed
// a shim, from its Authenticode signer. Windows does not trust that chain
// for its own code, so the signature status is not checked here; the
// firmware's db decides, and checkSecureBootChain compares against it.
func shimSigningAuthorities(path string) ([]string, error) {
	quoted := "'" + strings.ReplaceAll(path, "'", "''") + "'"
	out, err := runPowerShellOutput(`$c = (Get-AuthenticodeSignature -LiteralPath ` + quoted + `).SignerCertificate; ` +
		`if ($c) { $c.Issuer }`)
	if err != nil {
		return nil, fmt.Errorf("reading the signature of the image's shim: %w", err)
	}
	return normalizeAuthorities(matchMicrosoftUefiCA(strings.TrimSpace(out))), nil
}
