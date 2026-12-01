package main

import (
	"strings"
	"testing"
)

const testNativeEntry = "title wootc native (same installed system)\nlinux /EFI/wootc/promotion/kernel\ninitrd /EFI/wootc/promotion/native-initramfs\noptions root=UUID=87654321-1234-1234-1234-123456789abc rw ostree=/ostree/boot.1/example/0 wootc.host_uuid=0123456789ABCDEF loop=/wootc/disks/root.disk\n"

func chainManifest() vmBootExportManifest {
	return vmBootExportManifest{EFIVendor: "fedora", Files: map[string]string{"shimx64.efi": "a", "grubx64.efi": "b", "mmx64.efi": "c", "kernel": "d", "native-initramfs": "e"}}
}

func TestVMPromotionPlanBootsTheImageChainFromItsVendorDirectory(t *testing.T) {
	plan, err := vmPromotionESPPlan(chainManifest(), testNativeEntry, "Bonito")
	if err != nil {
		t.Fatal(err)
	}
	if plan.EFIPath != `\EFI\fedora\shimx64.efi` {
		t.Fatalf("EFI path %s", plan.EFIPath)
	}
	got := map[string]vmPromotionFile{}
	for _, f := range plan.Files {
		got[f.Rel] = f
	}
	for rel, member := range map[string]string{"EFI/fedora/shimx64.efi": "shimx64.efi", "EFI/fedora/grubx64.efi": "grubx64.efi", "EFI/fedora/mmx64.efi": "mmx64.efi", "EFI/wootc/promotion/kernel": "kernel", "EFI/wootc/promotion/native-initramfs": "native-initramfs"} {
		if got[rel].Member != member {
			t.Errorf("%s comes from %q, want %q", rel, got[rel].Member, member)
		}
	}
	menu := got["EFI/fedora/grub.cfg"].Content
	if !strings.HasPrefix(menu, wootcGrubOwnership) {
		t.Error("grub.cfg lacks the ESP ownership marker")
	}
	if !strings.Contains(menu, "linux /EFI/wootc/promotion/kernel root=UUID=87654321-1234-1234-1234-123456789abc rw ostree=/ostree/boot.1/example/0 wootc.host_uuid=0123456789ABCDEF loop=/wootc/disks/root.disk\n") {
		t.Errorf("grub.cfg does not boot the native entry:\n%s", menu)
	}
	if !strings.Contains(menu, "initrd /EFI/wootc/promotion/native-initramfs\n") || !strings.Contains(menu, "chainloader /EFI/Microsoft/Boot/bootmgfw.efi") {
		t.Errorf("grub.cfg lacks the native initramfs or the Windows entry:\n%s", menu)
	}
}

func TestVMPromotionPlanRefusesWithoutAUsableChainOrEntry(t *testing.T) {
	noChain := chainManifest()
	noChain.EFIVendor = ""
	microsoft := chainManifest()
	microsoft.EFIVendor = "Microsoft"
	cases := map[string]struct {
		m     vmBootExportManifest
		entry string
	}{
		"no signed chain":     {noChain, testNativeEntry},
		"Microsoft directory": {microsoft, testNativeEntry},
		"no Windows volume":   {chainManifest(), strings.Replace(testNativeEntry, " loop=/wootc/disks/root.disk", "", 1)},
		"GRUB metacharacters": {chainManifest(), strings.Replace(testNativeEntry, " rw ", " rw $(x) ", 1)},
		"two option lines":    {chainManifest(), testNativeEntry + "options root=UUID=x\n"},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := vmPromotionESPPlan(c.m, c.entry, "Bonito"); err == nil {
				t.Fatal("accepted")
			}
		})
	}
}
