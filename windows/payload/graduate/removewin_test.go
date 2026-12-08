//go:build linux

package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"hash/crc32"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// A native system after stage 3, on files: the Windows disk vda with ESP,
// MSR, C:, the room's /boot and root, and WinRE; mountinfo with the root on
// vda5, the Windows volume and one bridged folder; the records on the
// Windows volume; a fake ESP.

const (
	rwDisk     = "11111111-2222-3333-4444-555555555555"
	rwC        = "aaaaaaaa-0000-0000-0000-000000000001"
	rwBoot     = "bbbbbbbb-0000-0000-0000-000000000002"
	rwRoot     = "cccccccc-0000-0000-0000-000000000003"
	rwESPGUID  = "eeeeeeee-0000-0000-0000-000000000001"
	rwMSRGUID  = "eeeeeeee-0000-0000-0000-000000000002"
	rwWinREGUI = "eeeeeeee-0000-0000-0000-000000000006"
)

type rwFixture struct {
	t     *testing.T
	root  string
	r     *removeWindows
	sys   *fakeRW
	parts []part
	now   time.Time
	ms    []string
}

func (fx *rwFixture) path(p string) string { return filepath.Join(fx.root, p) }

func (fx *rwFixture) writeDisk() {
	writeGPTSlots(fx.t, fx.path("dev/vda"), rwDisk, fx.parts, 300000)
	// sysfs mirrors the GPT: vdaN for entry N.
	os.RemoveAll(fx.path("sys"))
	os.MkdirAll(fx.path("sys/class/block"), 0o755)
	real := fx.path("sys/devices/vda")
	os.MkdirAll(filepath.Join(real, "queue"), 0o755)
	os.WriteFile(filepath.Join(real, "queue/logical_block_size"), []byte("512"), 0o644)
	os.Symlink(real, fx.path("sys/class/block/vda"))
	for i, p := range fx.parts {
		if p.typ == "" {
			continue
		}
		n := strconv.Itoa(i + 1)
		dir := filepath.Join(real, "vda"+n)
		os.MkdirAll(dir, 0o755)
		os.WriteFile(filepath.Join(dir, "partition"), []byte(n), 0o644)
		os.WriteFile(filepath.Join(dir, "dev"), []byte("8:"+n), 0o644)
		os.Symlink(dir, fx.path("sys/class/block/vda"+n))
	}
}

func (fx *rwFixture) mountinfo(lines ...string) {
	fx.ms = append([]string(nil), lines...)
	var b strings.Builder
	for i, l := range lines {
		f := strings.Fields(l) // majmin point fstype source
		fmt.Fprintf(&b, "%d 1 %s / %s rw - %s %s rw\n", 20+i, f[0], f[1], f[2], f[3])
	}
	writeFile(fx.t, fx.path("proc/self/mountinfo"), []byte(b.String()))
}

const (
	mRoot   = "8:5 /sysroot xfs /dev/vda5"
	mHost   = "8:3 /run/initramfs/wootc-host ntfs3 /dev/vda3"
	mBridge = "8:3 /var/home/alice/Documents ntfs3 /dev/vda3"
)

func newRWFixture(t *testing.T) *rwFixture {
	fx := &rwFixture{t: t, root: t.TempDir(), now: time.Date(2026, 12, 6, 12, 0, 0, 0, time.UTC)}
	fx.parts = []part{
		{typeESP, rwESPGUID, 2048, 2048},
		{typeMSR, rwMSRGUID, 4096, 2048},
		{typeBasicData, rwC, 6144, 100000},
		{linuxPartitionType, rwBoot, 106144, 4096},
		{linuxPartitionType, rwRoot, 110240, 150000},
		{typeWinRE, rwWinREGUI, 260240, 20000},
	}
	fx.writeDisk()
	fx.mountinfo(mRoot, mHost, mBridge)
	writeFile(t, fx.path("proc/cmdline"), []byte("BOOT_IMAGE=/EFI/wootc/native-vmlinuz root=UUID=x rw wootc.host_uuid=1234\n"))
	writeFile(t, fx.path("proc/sys/kernel/random/boot_id"), []byte("boot-1\n"))
	room, _ := json.Marshal(map[string]any{"schemaVersion": 1, "diskGuid": rwDisk, "sourceCPartitionGuid": rwC,
		"bootPartitionGuid": rwBoot, "bootSizeBytes": 4096 * 512, "rootPartitionGuid": rwRoot, "rootSizeBytes": 150000 * 512,
		"partitionType": linuxPartitionType})
	writeFile(t, fx.path(rwHostInstall+"/linux-room.json"), room)
	rec, _ := json.Marshal(graduationRecord{SchemaVersion: 1, State: stateGraduated, BootPartitionGUID: rwBoot, RootPartitionGUID: rwRoot,
		Filesystem: "xfs", SourceRootUUID: "0f0f0f0f-2222-4222-8222-222222222222", NativeRootUUID: "0f0f0f0f-9999-4999-8999-999999999999"})
	writeFile(t, fx.path(rwHostInstall+"/linux-graduation.json"), rec)
	os.MkdirAll(fx.path("var/home/alice"), 0o755)
	writeFile(t, fx.path("esp/EFI/Microsoft/Boot/bootmgfw.efi"), []byte("windows boot manager"))
	writeFile(t, fx.path("esp/EFI/Boot/bootx64.efi"), []byte("windows boot manager"))
	writeFile(t, fx.path("esp/EFI/almalinux/shimx64.efi"), []byte("shim"))
	writeFile(t, fx.path("esp/EFI/almalinux/grubx64.efi"), []byte("grub"))
	writeFile(t, fx.path("esp/EFI/almalinux/grub.cfg"), []byte("# wootc Phase 2\n"))
	writeFile(t, fx.path("esp/EFI/wootc/phase2-vmlinuz"), []byte("k"))
	writeFile(t, fx.path("esp/EFI/wootc/native-vmlinuz"), []byte("k"))
	// The deployer installs the bridge units as files in /etc (deploy.sh).
	for unit, target := range map[string]string{"wootc-passthrough.service": "multi-user.target", "wootc-host-bind.service": "local-fs.target"} {
		writeFile(t, fx.path("etc/systemd/system/"+unit), []byte("[Unit]\n"))
		os.MkdirAll(fx.path("etc/systemd/system/"+target+".wants"), 0o755)
		os.Symlink("../"+unit, fx.path("etc/systemd/system/"+target+".wants/"+unit))
	}
	t.Setenv("WOOTC_ESP_DIR", "/esp")
	fx.sys = &fakeRW{fx: fx}
	fx.r = &removeWindows{Root: fx.root, Sys: fx.sys, Now: func() time.Time { return fx.now }, Out: &bytes.Buffer{}}
	return fx
}

func (fx *rwFixture) boots(n int, first time.Time) {
	var b []nativeBoot
	for i := 0; i < n; i++ {
		b = append(b, nativeBoot{BootID: fmt.Sprint("b", i), At: first.Add(time.Duration(i) * time.Hour).Format(time.RFC3339)})
	}
	data, _ := json.Marshal(b)
	writeFile(fx.t, fx.path(rwBootsFile), data)
}

// fakeRW plays the system tools on the fixture.
type fakeRW struct {
	fx       *rwFixture
	calls    []string
	failConv bool
	busyConv bool
	varUUID  string
}

func (f *fakeRW) Run(name string, args ...string) (string, error) {
	return f.RunInput("", name, args...)
}

func (f *fakeRW) RunInput(input, name string, args ...string) (string, error) {
	call := strings.TrimSpace(name + " " + strings.Join(args, " "))
	f.calls = append(f.calls, call)
	fx := f.fx
	switch name {
	case "wootc-convert-dir":
		if f.failConv {
			return "", errors.New("rsync failed")
		}
		if f.busyConv {
			return "PROGRESS 100\n[wootc-convert-dir] BUSY: Music is open in rhythmbox. Close these apps and try again.\n",
				errors.New("wootc-convert-dir: exit status 75")
		}
		var keep []string
		for _, l := range fx.ms {
			if !strings.Contains(l, " /var/home/"+args[0]+"/"+args[1]+" ") {
				keep = append(keep, l)
			}
		}
		fx.mountinfo(keep...)
	case "efibootmgr":
		if len(args) > 0 && args[0] == "-v" {
			return "BootCurrent: 0003\nBootOrder: 0001,0003\n" +
				"Boot0001* Windows Boot Manager\tHD(1,GPT,...)/File(\\EFI\\Microsoft\\Boot\\bootmgfw.efi)\n" +
				"Boot0003* wootc\tHD(1,GPT,...)/File(\\EFI\\fedora\\shimx64.efi)\n", nil
		}
	case "sfdisk":
		if contains(args, "--delete") {
			for _, a := range args[4:] {
				n, _ := strconv.Atoi(a)
				fx.parts[n-1] = part{}
			}
			fx.writeDiskKeepingSlots()
		}
		if contains(args, "--append") {
			var start, size uint64
			fmt.Sscanf(input, "start=%d, size=%d", &start, &size)
			fx.parts = append(fx.parts, part{linuxPartitionType, "dddddddd-0000-0000-0000-000000000007", start, size})
			fx.writeDiskKeepingSlots()
		}
		if contains(args, "-N") {
			fx.parts[4].size = 280240 - fx.parts[4].first
			fx.writeDiskKeepingSlots()
		}
	case "mkfs.xfs":
		for _, a := range args {
			if v, ok := strings.CutPrefix(a, "uuid="); ok {
				f.varUUID = v
			}
		}
	case "blkid":
		return f.varUUID + "\n", nil
	case "systemctl":
		// Like systemd: mask refuses to replace a unit file in /etc.
		if len(args) == 2 && args[0] == "mask" {
			unit := fx.path("etc/systemd/system/" + args[1])
			if fi, err := os.Lstat(unit); err == nil && fi.Mode().IsRegular() {
				return "", fmt.Errorf("Failed to mask unit: File '/etc/systemd/system/%s' already exists", args[1])
			}
			os.MkdirAll(filepath.Dir(unit), 0o755)
			os.Remove(unit)
			if err := os.Symlink("/dev/null", unit); err != nil {
				return "", err
			}
		}
	}
	return "", nil
}

func contains(xs []string, x string) bool {
	for _, v := range xs {
		if v == x {
			return true
		}
	}
	return false
}

// writeDiskKeepingSlots rewrites the GPT with empty slots for deleted
// entries, so the other partitions keep their numbers.
func (fx *rwFixture) writeDiskKeepingSlots() { fx.writeDisk() }

// writeGPTSlots is writeGPT with an empty slot for each part{}.
func writeGPTSlots(t *testing.T, path, disk string, parts []part, sectors uint64) {
	t.Helper()
	os.MkdirAll(filepath.Dir(path), 0o755)
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	f.Truncate(int64(sectors * 512))
	entries := make([]byte, 128*128)
	for i, p := range parts {
		if p.typ == "" {
			continue
		}
		e := entries[i*128:]
		copy(e[0:], guidBytes(t, p.typ))
		copy(e[16:], guidBytes(t, p.guid))
		binary.LittleEndian.PutUint64(e[32:], p.first)
		binary.LittleEndian.PutUint64(e[40:], p.first+p.size-1)
	}
	h := make([]byte, 92)
	copy(h, "EFI PART")
	binary.LittleEndian.PutUint32(h[8:], 0x00010000)
	binary.LittleEndian.PutUint32(h[12:], 92)
	binary.LittleEndian.PutUint64(h[24:], 1)
	copy(h[56:], guidBytes(t, disk))
	binary.LittleEndian.PutUint64(h[72:], 2)
	binary.LittleEndian.PutUint32(h[80:], 128)
	binary.LittleEndian.PutUint32(h[84:], 128)
	binary.LittleEndian.PutUint32(h[88:], crc32.ChecksumIEEE(entries))
	binary.LittleEndian.PutUint32(h[16:], crc32.ChecksumIEEE(h))
	f.WriteAt(h, 512)
	f.WriteAt(entries, 1024)
}

func (fx *rwFixture) state() *rwState {
	s, err := fx.r.loadState()
	if err != nil {
		fx.t.Fatal(err)
	}
	return s
}

func TestRemoveWindowsIsOfferedOnlyAfterThreeBootsAndADay(t *testing.T) {
	fx := newRWFixture(t)
	st, err := fx.r.status()
	if err != nil || st.Offered {
		t.Fatalf("offered with no native boots: %+v %v", st, err)
	}
	fx.boots(3, fx.now.Add(-2*time.Hour))
	if st, _ = fx.r.status(); st.Offered {
		t.Fatal("offered before a day passed")
	}
	fx.boots(3, fx.now.Add(-25*time.Hour))
	if st, _ = fx.r.status(); !st.Offered || len(st.Windows) != 2 || len(st.WinRE) != 1 || len(st.Bridged) != 1 {
		t.Fatalf("not offered after 3 boots and a day: %+v", st)
	}
	// E2E drive mode skips the wait.
	fx.boots(0, fx.now)
	fx.r.Drive = true
	if st, _ = fx.r.status(); !st.Offered {
		t.Fatalf("drive mode still waits: %+v", st.Reasons)
	}
	// A Phase 2 boot (root.disk) is never offered.
	writeFile(t, fx.path("proc/cmdline"), []byte("root=UUID=x loop=/wootc/disks/root.disk\n"))
	if st, _ = fx.r.status(); st.Offered {
		t.Fatal("offered on a Phase 2 boot")
	}
}

func TestNoteBootCountsNativeBootsOnce(t *testing.T) {
	fx := newRWFixture(t)
	for i := 0; i < 2; i++ {
		if err := fx.r.noteBoot(); err != nil {
			t.Fatal(err)
		}
	}
	if n := len(fx.r.boots()); n != 1 {
		t.Fatalf("%d boots recorded for one boot", n)
	}
	writeFile(t, fx.path("proc/sys/kernel/random/boot_id"), []byte("boot-2\n"))
	writeFile(t, fx.path("proc/cmdline"), []byte("root=UUID=x loop=/wootc/disks/root.disk\n"))
	fx.r.noteBoot()
	if n := len(fx.r.boots()); n != 1 {
		t.Fatal("a Phase 2 boot was counted")
	}
}

func TestRemoveWindowsWalksEveryStepToDone(t *testing.T) {
	fx := newRWFixture(t)
	fx.r.Drive = true
	if err := fx.r.run(false); err == nil {
		t.Fatal("started without confirmation")
	}
	// 1. Confirm, copy the bridged folder, detach, Linux first: restart.
	if err := fx.r.run(true); !errors.Is(err, errRebootRequired) {
		t.Fatalf("first run: %v", err)
	}
	s := fx.state()
	if s.Stage != "detach-armed" || len(s.Converted) != 1 || s.Converted[0] != "alice/Documents" {
		t.Fatalf("state %+v", s)
	}
	calls := strings.Join(fx.sys.calls, "\n")
	for _, want := range []string{"wootc-convert-dir alice Documents", "systemctl mask wootc-host-bind.service", "wootc-esp-sync", "efibootmgr -o 0003,0001"} {
		if !strings.Contains(calls, want) {
			t.Fatalf("missing %q in\n%s", want, calls)
		}
	}
	if strings.Contains(calls, "sfdisk") {
		t.Fatal("partitions changed before the detached boot")
	}
	if _, err := os.Stat(fx.path(rwRecordCopy)); err != nil {
		t.Fatal("the records were not kept on the Linux root")
	}
	// A boot that still mounts Windows does not pass.
	if err := fx.r.run(false); err == nil || errors.Is(err, errRebootRequired) {
		t.Fatalf("a boot with the Windows drive passed: %v", err)
	}
	// 2. The detached boot: commit, /var partition, restart.
	writeFile(t, fx.path("proc/cmdline"), []byte("root=UUID=x rw\n"))
	fx.mountinfo(mRoot)
	fx.sys.calls = nil
	if err := fx.r.run(false); !errors.Is(err, errRebootRequired) {
		t.Fatalf("second run: %v", err)
	}
	s = fx.state()
	if s.Stage != "var-armed" || s.VarPartUUID == "" || s.VarFSUUID == "" || s.VarFS != "xfs" {
		t.Fatalf("state %+v", s)
	}
	calls = strings.Join(fx.sys.calls, "\n")
	if !strings.Contains(calls, "sfdisk --no-reread --no-tell-kernel --delete /dev/vda 2 3") {
		t.Fatalf("C: and the MSR were not deleted in one write:\n%s", calls)
	}
	if strings.Contains(calls, "--delete /dev/vda 2 3 6") || strings.Contains(calls, "--delete /dev/vda 6") {
		t.Fatal("WinRE went before /var was moved")
	}
	if fx.parts[6].first != 6144 {
		t.Fatalf("/var does not start where C: started: %+v", fx.parts[6])
	}
	env, _ := os.ReadFile(fx.path("esp/EFI/wootc/grubenv"))
	if len(env) != 1024 || !bytes.Contains(env, []byte("wootc_varmove="+s.VarPartUUID+"\n")) {
		t.Fatalf("the one-time /var move is not armed: %q", env[:80])
	}
	// 3. The initramfs moved /var (wootc-varmove): grow, clean, done.
	fx.mountinfo(mRoot, "8:7 /var xfs /dev/vda7")
	fx.sys.calls = nil
	if err := fx.r.run(false); err != nil {
		t.Fatalf("third run: %v", err)
	}
	if s = fx.state(); s.Stage != "done" {
		t.Fatalf("stage %s", s.Stage)
	}
	calls = strings.Join(fx.sys.calls, "\n")
	for _, want := range []string{"--delete /dev/vda 6", "-N 5 /dev/vda", "xfs_growfs /sysroot", "efibootmgr -B -b 0001"} {
		if !strings.Contains(calls, want) {
			t.Fatalf("missing %q in\n%s", want, calls)
		}
	}
	for _, gone := range []string{"esp/EFI/Microsoft", "esp/EFI/wootc/phase2-vmlinuz", "esp/EFI/wootc/grubenv"} {
		if _, err := os.Stat(fx.path(gone)); !os.IsNotExist(err) {
			t.Fatalf("%s remains", gone)
		}
	}
	if b, _ := os.ReadFile(fx.path("esp/EFI/Boot/bootx64.efi")); string(b) != "shim" {
		t.Fatalf("the fallback loader is %q, not the Linux shim", b)
	}
	if _, err := os.Stat(fx.path("esp/EFI/wootc/native-vmlinuz")); err != nil {
		t.Fatal("the native kernel was removed")
	}
	// A run after done does nothing.
	fx.sys.calls = nil
	if err := fx.r.run(false); err != nil || len(fx.sys.calls) != 0 {
		t.Fatalf("a run after done acted: %v %v", err, fx.sys.calls)
	}
}

func TestRemoveWindowsRefusesBeforeTheCommitPoint(t *testing.T) {
	setup := func(t *testing.T) *rwFixture {
		fx := newRWFixture(t)
		fx.r.Drive = true
		if err := fx.r.run(true); !errors.Is(err, errRebootRequired) {
			t.Fatal(err)
		}
		writeFile(t, fx.path("proc/cmdline"), []byte("root=UUID=x rw\n"))
		fx.mountinfo(mRoot)
		fx.sys.calls = nil
		return fx
	}
	cases := map[string]func(fx *rwFixture){
		"C: changed type": func(fx *rwFixture) {
			fx.parts[2].typ = linuxPartitionType
			fx.writeDisk()
		},
		"another partition took the MSR's place": func(fx *rwFixture) {
			fx.parts[1].guid = "99999999-0000-0000-0000-000000000002"
			fx.writeDisk()
		},
		"C: is held": func(fx *rwFixture) {
			os.MkdirAll(fx.path("sys/devices/vda/vda3/holders/dm-0"), 0o755)
		},
		"C: is mounted": func(fx *rwFixture) {
			fx.mountinfo(mRoot, "8:3 /mnt ntfs3 /dev/vda3")
		},
		"the root is not the room's": func(fx *rwFixture) {
			fx.mountinfo("8:4 /sysroot xfs /dev/vda4")
		},
	}
	for name, change := range cases {
		t.Run(name, func(t *testing.T) {
			fx := setup(t)
			change(fx)
			err := fx.r.run(false)
			if err == nil || errors.Is(err, errRebootRequired) {
				t.Fatalf("not refused: %v", err)
			}
			for _, c := range fx.sys.calls {
				if strings.HasPrefix(c, "sfdisk") {
					t.Fatalf("partitions changed: %s", c)
				}
			}
			if s := fx.state(); stageIndex(s.Stage) >= stageIndex("windows-deleted") {
				t.Fatalf("stage %s after a refusal", s.Stage)
			}
		})
	}
}

func TestConversionMustLeaveNothingFromWindows(t *testing.T) {
	fx := newRWFixture(t)
	fx.r.Drive = true
	fx.sys.failConv = true
	if err := fx.r.run(true); err == nil || errors.Is(err, errRebootRequired) {
		t.Fatalf("a failed copy passed: %v", err)
	}
	if s := fx.state(); s.Stage != "confirmed" || s.Reason == "" {
		t.Fatalf("state %+v", s)
	}
	// Another mount from Windows (an Office bridge, say) also blocks.
	fx.sys.failConv = false
	fx.mountinfo(mRoot, mHost, mBridge, "8:3 /var/home/alice/.local/share/fonts ntfs3 /dev/vda3")
	err := fx.r.run(false)
	var r refusal
	if !errors.As(err, &r) || !strings.Contains(r.msg, "fonts") {
		t.Fatalf("a remaining Windows mount passed: %v", err)
	}
}

// A music player holding ~/Music open must reach the person as a plain
// refusal naming the app, and leave the removal where it was so that the
// next run converts the folder.
func TestBusyFolderIsARefusalThatResumes(t *testing.T) {
	fx := newRWFixture(t)
	fx.r.Drive = true
	fx.sys.busyConv = true
	err := fx.r.run(true)
	var r refusal
	if !errors.As(err, &r) || !strings.Contains(r.msg, "rhythmbox") || strings.Contains(r.msg, "BUSY") || strings.Contains(r.msg, "exit status") {
		t.Fatalf("a busy folder was not a plain refusal: %v", err)
	}
	if s := fx.state(); s.Stage != "confirmed" || !strings.Contains(s.Reason, "rhythmbox") {
		t.Fatalf("state %+v", s)
	}
	fx.sys.busyConv = false
	if err := fx.r.run(false); !errors.Is(err, errRebootRequired) {
		t.Fatalf("the retry did not continue: %v", err)
	}
	if s := fx.state(); s.Stage != "detach-armed" {
		t.Fatalf("stage %s after the retry", s.Stage)
	}
}

func TestFirmwareEntryIsTheOneLinuxShim(t *testing.T) {
	ours, order := firmwareEntries("BootOrder: 0001,0003,0004\n" +
		"Boot0001* Windows Boot Manager\tFile(\\EFI\\Microsoft\\Boot\\bootmgfw.efi)\n" +
		"Boot0003* wootc\tFile(\\EFI\\fedora\\shimx64.efi)\n" +
		"Boot0004* UEFI fallback\tFile(\\EFI\\Boot\\bootx64.efi)\n")
	if ours != "0003" || strings.Join(order, ",") != "0001,0003,0004" {
		t.Fatalf("%s %v", ours, order)
	}
	if ours, _ := firmwareEntries("Boot0003* a\tFile(\\EFI\\fedora\\shimx64.efi)\nBoot0005* b\tFile(\\EFI\\almalinux\\shimx64.efi)\n"); ours != "" {
		t.Fatal("two Linux shims are ambiguous, not a choice")
	}
	if got := windowsEntries("Boot0001* Windows Boot Manager\tFile(\\EFI\\Microsoft\\Boot\\bootmgfw.efi)\nBoot0003* wootc\tFile(\\EFI\\fedora\\shimx64.efi)\n"); strings.Join(got, ",") != "0001" {
		t.Fatalf("%v", got)
	}
}

func TestRemoveWindowsMasksBridgeUnitsInstalledInEtc(t *testing.T) {
	fx := newRWFixture(t)
	fx.r.Drive = true
	if err := fx.r.run(true); !errors.Is(err, errRebootRequired) {
		t.Fatalf("first run: %v", err)
	}
	for _, unit := range []string{"wootc-passthrough.service", "wootc-host-bind.service"} {
		if dst, err := os.Readlink(fx.path("etc/systemd/system/" + unit)); err != nil || dst != "/dev/null" {
			t.Fatalf("%s not masked: %q %v", unit, dst, err)
		}
	}
	if links, _ := filepath.Glob(fx.path("etc/systemd/system/*.wants/wootc-*")); len(links) != 0 {
		t.Fatalf("wants links left: %v", links)
	}
	// Retiring again (a retried run) is harmless.
	if err := fx.r.retireUnit("wootc-passthrough.service"); err != nil {
		t.Fatal(err)
	}
}
