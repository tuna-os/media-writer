package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"strings"
)

// builderResult distinguishes a guest's explicit completion from QEMU exiting.
// A preallocated target file exists even when the guest never installed it.
type builderResult struct {
	complete bool
	failure  string
	readErr  error
}

func readBuilderProgress(input io.Reader, emit func(VMEvent)) builderResult {
	var result builderResult
	scanner := bufio.NewScanner(input)
	for scanner.Scan() {
		line := scanner.Text()
		if line == "STATUS=SUCCESS" {
			result.complete = true
			continue
		}
		var msg struct {
			Step    string  `json:"step"`
			Pct     float64 `json:"pct"`
			Message string  `json:"msg"`
		}
		if json.Unmarshal([]byte(line), &msg) != nil || msg.Step == "" {
			continue
		}
		if msg.Step == "error" {
			result.failure = msg.Message
			if result.failure == "" {
				result.failure = "builder reported failure"
			}
		}
		emit(VMEvent{Stage: msg.Step, Percent: msg.Pct, Message: builderStepMessage(msg.Step)})
	}
	result.readErr = scanner.Err()
	return result
}

func (r builderResult) verify(processErr error) error {
	if processErr != nil {
		return fmt.Errorf("builder process failed: %w", processErr)
	}
	if r.readErr != nil {
		return fmt.Errorf("read builder result: %w", r.readErr)
	}
	if r.failure != "" {
		return fmt.Errorf("builder failed: %s", r.failure)
	}
	if !r.complete {
		return fmt.Errorf("builder exited without an explicit success result; disk is not ready")
	}
	return nil
}

func vmDiskDrive(path string) string {
	// QEMU keyval syntax escapes commas by doubling them.
	return "file=" + strings.ReplaceAll(path, ",", ",,") + ",format=raw,if=virtio"
}

// vmHelperDisk attaches an image file to the helper VM as a VirtIO disk with
// a serial number the helper checks (wootc-root, wootc-scratch). The serial
// belongs on the device: current QEMU refuses `serial=` on -drive ("Block
// format 'raw' does not support the option 'serial'", hosted run
// 46737918210), and the bundled Windows QEMU is current.
func vmHelperDisk(path, serial string, readonly bool) []string {
	drive := "file=" + strings.ReplaceAll(path, ",", ",,") + ",format=raw,if=none,id=" + serial
	if readonly {
		drive += ",readonly=on"
	}
	return []string{"-drive", drive, "-device", "virtio-blk-pci,drive=" + serial + ",serial=" + serial}
}

func builderStepMessage(step string) string {
	switch step {
	case "pulling":
		return "Downloading the operating system image…"
	case "installing":
		return "Installing onto the Linux disk…"
	case "finalizing":
		return "Finishing up…"
	}
	return step
}

// vmAccelerator picks how QEMU runs. The Linux window needs WHPX. A one-time
// preparation (install, boot export) may fall back to software emulation on
// a PC without hardware virtualization: about 50 minutes instead of 6 in the
// hosted measurements, but no BIOS change and no Windows feature to enable.
func vmAccelerator(whpx, preparation bool) string {
	switch {
	case whpx:
		return "whpx"
	case preparation:
		return "tcg"
	}
	return ""
}

// vmProbeAccelerator is the exact -accel value of the execution probe, the
// same mode the run itself uses.
func vmProbeAccelerator(accelerator string) string {
	if accelerator == "tcg" {
		return "tcg"
	}
	return "whpx,kernel-irqchip=off"
}
