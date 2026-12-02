//go:build windows

package main

import (
	"crypto/sha256"
	"fmt"
	"golang.org/x/sys/windows"
	"os"
	"path/filepath"
	"strings"
)

func currentVMStoragePlan() (vmStoragePlan, vmStorageMinimums, error) {
	plan := defaultVMStoragePlan()
	metadata, err := readLocalMetadata(filepath.Join(qemuDir(), "builder-protocol.json"), 64<<10)
	if err != nil {
		return plan, vmStorageMinimums{}, err
	}
	minimums, err := parseVMStorageMinimums(metadata)
	if err != nil {
		return plan, minimums, err
	}
	_, err = plan.requiredFree(minimums)
	return plan, minimums, err
}

func selectCurrentVMStorageProfile(image string) (vmStorageSelection, error) {
	_, minimums, err := currentVMStoragePlan()
	if err != nil {
		return vmStorageSelection{}, err
	}
	manifest, err := readLocalMetadata(filepath.Join(qemuDir(), "SHA256SUMS"), 1<<20)
	if err != nil {
		return vmStorageSelection{}, err
	}
	identity := fmt.Sprintf("%x", sha256.Sum256(manifest))
	return selectVMStorageProfile(vmCapacityExperiment, image, identity, minimums, approvedVMStorageProfiles())
}

func createVMImageFiles(selection vmStorageSelection) error {
	// Selection uses the complete authenticated runtime while the image lease
	// is held. Metadata cannot lower the image profile by itself.
	plan, minimums := selection.Plan, selection.Minimums
	available, err := vmFreeBytes(wootcDir())
	if err != nil {
		return err
	}
	if err := plan.admit(minimums, available); err != nil {
		return err
	}
	// root.disk is allocated and its Valid Data Length extended, as the
	// deployer path does (createRootDisk): native boot mounts it through Linux
	// ntfs3, which must only overwrite clusters Windows already settled. With
	// a sparse root.disk, blocks one NTFS driver allocated read back as zeros
	// through another (XFS inode corruption, run 46915549023).
	root := managedVMRootDisk()
	if err := allocateNewRootDiskFile(root, int64(plan.Target), func(path string) error {
		if out, err := runCmd("fsutil", "file", "setvaliddata", path, fmt.Sprintf("%d", plan.Target)); err != nil {
			return fmt.Errorf("fsutil setvaliddata (VDL extension): %w: %s", err, strings.TrimSpace(out))
		}
		return nil
	}); err != nil {
		return err
	}
	// Scratch is only ever used by the helper through Windows file APIs.
	file, err := os.OpenFile(filepath.Join(previewDir(), "scratch.disk"), os.O_CREATE|os.O_EXCL|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	var returned uint32
	err = windows.DeviceIoControl(windows.Handle(file.Fd()), windows.FSCTL_SET_SPARSE, nil, 0, nil, 0, &returned, nil)
	if err == nil {
		err = file.Truncate(int64(plan.Scratch))
	}
	if err == nil {
		err = file.Sync()
	}
	closeErr := file.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return nil
}

func vmFreeBytes(root string) (uint64, error) {
	pointer, err := windows.UTF16PtrFromString(root)
	if err != nil {
		return 0, err
	}
	var available, total, free uint64
	err = windows.GetDiskFreeSpaceEx(pointer, &available, &total, &free)
	return available, err
}
