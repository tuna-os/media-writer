package main

import (
	"fmt"
	"path"
	"strings"
)

// vmPromotionFile is one file that native promotion places on the host ESP.
// Exactly one of Member (a verified export member) and Content is set.
type vmPromotionFile struct {
	Rel     string // ESP-relative, forward slashes
	Member  string
	Content string
}

// vmPromotionPlan is the complete host ESP change for native promotion, and
// the BCD path that boots it. The plan is pure data: staging goes through the
// ESP ownership guard and the BCD transaction (boot_txn.go), like an install.
type vmPromotionPlan struct {
	EFIPath string
	Files   []vmPromotionFile
}

// vmPromotionESPPlan boots the promoted system through the image's own signed
// chain: BCD → EFI\<vendor>\shimx64.efi (Microsoft-signed) → the image's GRUB
// (signed by the image's distribution, prefix \EFI\<vendor>) → grub.cfg → the
// installed kernel and the native initramfs. The image's shim trusts the
// image's kernel, so Secure Boot stays on and nothing is enrolled, unless the
// image signs with its own key (see MOKCertificates).
//
// nativeEntry is the separate entry that unpackVMBootExport derived; this
// takes its options line verbatim so both boot paths agree.
func vmPromotionESPPlan(manifest vmBootExportManifest, nativeEntry, label string) (vmPromotionPlan, error) {
	if !manifest.SignedChain() {
		return vmPromotionPlan{}, fmt.Errorf("this installed system was exported without its signed boot chain; prepare it again with a current runtime")
	}
	if !vmEFIVendorPattern.MatchString(manifest.EFIVendor) || strings.EqualFold(manifest.EFIVendor, "Microsoft") || strings.EqualFold(manifest.EFIVendor, "Boot") {
		return vmPromotionPlan{}, fmt.Errorf("unsupported EFI vendor directory %q", manifest.EFIVendor)
	}
	var options string
	for _, line := range strings.Split(nativeEntry, "\n") {
		if rest, ok := strings.CutPrefix(line, "options "); ok {
			if options != "" {
				return vmPromotionPlan{}, fmt.Errorf("ambiguous native boot options")
			}
			options = strings.TrimSpace(rest)
		}
	}
	if options == "" || !strings.Contains(" "+options+" ", " loop=/wootc/disks/root.disk ") || !strings.Contains(options, "wootc.host_uuid=") {
		return vmPromotionPlan{}, fmt.Errorf("native boot entry lacks the Windows volume arguments")
	}
	if strings.ContainsAny(options, "\"'\\$;{}\r\n") {
		return vmPromotionPlan{}, fmt.Errorf("native boot options contain characters GRUB would interpret")
	}
	vendor := path.Join("EFI", manifest.EFIVendor)
	plan := vmPromotionPlan{EFIPath: `\EFI\` + manifest.EFIVendor + `\shimx64.efi`}
	plan.Files = append(plan.Files,
		vmPromotionFile{Rel: vendor + "/shimx64.efi", Member: "shimx64.efi"},
		vmPromotionFile{Rel: vendor + "/grubx64.efi", Member: "grubx64.efi"},
	)
	if manifest.Files["mmx64.efi"] != "" {
		plan.Files = append(plan.Files, vmPromotionFile{Rel: vendor + "/mmx64.efi", Member: "mmx64.efi"})
	}
	plan.Files = append(plan.Files,
		vmPromotionFile{Rel: "EFI/wootc/promotion/kernel", Member: "kernel"},
		vmPromotionFile{Rel: "EFI/wootc/promotion/native-initramfs", Member: "native-initramfs"},
		vmPromotionFile{Rel: vendor + "/grub.cfg", Content: vmPromotionGrubMenu(label, options)},
	)
	return plan, nil
}

// vmPromotionGrubMenu starts the same installed system natively, and names
// Windows on the menu: the person is always one choice away from it. The
// first line is the ESP ownership marker (esp_ownership.go).
func vmPromotionGrubMenu(label, options string) string {
	title := bootMenuSafe(label)
	if title == "" {
		title = "Linux"
	}
	return wootcGrubOwnership + " native promotion\n" +
		"set default=0\nset timeout=5\n\n" +
		"menuentry \"" + title + "\" {\n" +
		"    linux /EFI/wootc/promotion/kernel " + options + "\n" +
		"    initrd /EFI/wootc/promotion/native-initramfs\n}\n\n" +
		"menuentry \"Windows\" {\n" +
		"    insmod part_gpt\n    insmod chain\n" +
		"    search --no-floppy --set=root --file /EFI/Microsoft/Boot/bootmgfw.efi\n" +
		"    chainloader /EFI/Microsoft/Boot/bootmgfw.efi\n}\n"
}
