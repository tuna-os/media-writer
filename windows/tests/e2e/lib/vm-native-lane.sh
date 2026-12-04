#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2016  # single-quoted strings are PowerShell for the guest
# VM-native lane (--vm-native): the deployer-less product path, driven
# through the real app in a Windows 11 guest with Secure Boot on.
#
#   1. stage wootc.exe and the signed VM runtime (C:\wootc\qemu)
#   2. wootc.exe vm prepare   - the helper VM installs the image into
#                               C:\wootc\disks\root.disk (tcg: no WHPX here)
#   3. wootc.exe vm promote   - read-only export, ESP files, one-shot BCD
#   4. restart: firmware -> image shim -> image GRUB -> Linux from C:
#   5. power button: Linux shuts down; Windows must come back by itself
#   6. offline: the guest's own journal in root.disk must show the native
#      boot (wootc.host_uuid on its command line) under Secure Boot
#
# Sourced by run-e2e.sh after Windows identity; uses its helpers (step, info,
# product_pass, product_fail, infra_fail, qga_*, snapshot_serial, $DOCKER,
# $CONTAINER_NAME, $STORAGE_DIR, $PTY, $IMAGE_REF, $SCRIPT_DIR).

VMN_USER=tuna
VMN_PASSWORD=tuna-e2e-native
VMN_PREPARE_BUDGET="${WOOTC_E2E_VMN_PREPARE_BUDGET:-9000}"
VMN_EVIDENCE="${WOOTC_E2E_VMN_EVIDENCE:-$SCRIPT_DIR/vm-native-evidence}"

vmn_hmp() {
    "$DOCKER" exec "$CONTAINER_NAME" python3 -c 'import socket,sys,time; s=socket.socket(socket.AF_UNIX); s.connect("/run/shm/monitor.sock"); time.sleep(.2); s.recv(4096); s.sendall((sys.argv[1]+"\n").encode()); time.sleep(.5); s.recv(65536); s.close()' "$1"
}

# vmn_frame NAME: a screenshot for the evidence and the video.
vmn_frame() {
    vmn_hmp "screendump /storage/vmn-$1.ppm" >/dev/null 2>&1 || return 0
    sleep 1
    [ -s "$STORAGE_DIR/vmn-$1.ppm" ] && cp "$STORAGE_DIR/vmn-$1.ppm" "$VMN_EVIDENCE/" 2>/dev/null
    return 0
}

# Guest commands never abort the lane on PowerShell's exit status (a
# SilentlyContinue error still makes it 1, run 46819596360); every caller
# checks the output it needs.
vmn_guest() { { qga_powershell "$1" 2>&1 || true; } | tr -d '\r'; }
# vmn_guest_long SECONDS SCRIPT: qga.py waits 60 s for a guest process unless
# told otherwise (run 46829016972: the runtime unpack outlived it).
vmn_guest_long() {
    { WOOTC_QGA_CALL_TIMEOUT=$(( $1 + 60 )) qga_call --exec-timeout "$1" powershell "$2" 2>&1 || true; } | tr -d '\r'
}

vmn_fail() {
    product_fail "vm-native: $*"
    vmn_collect_guest_logs
    capture_vm_diagnostics
    exit 1
}

vmn_collect_guest_logs() {
    vmn_guest '$ErrorActionPreference = "SilentlyContinue"
foreach ($f in @("C:\wootc-e2e\prepare.out","C:\wootc-e2e\prepare.err","C:\wootc-e2e\promote.out","C:\wootc-e2e\promote.err")) {
  if (Test-Path $f) { Write-Output "=== $f"; Get-Content -Tail 60 $f } }
Get-ChildItem C:\wootc\vm -Filter *.log | ForEach-Object { Write-Output "=== $($_.FullName)"; Get-Content -Tail 40 $_.FullName }' \
        > "$VMN_EVIDENCE/guest-logs.txt" 2>&1 || true
    sed 's/^/    guest: /' "$VMN_EVIDENCE/guest-logs.txt" | tail -80
}

# vmn_ps1 NAME ARGS [PASSWORD]: copy a script that runs wootc.exe ARGS to
# completion. wootc.exe is a GUI-subsystem program, so neither PowerShell's &
# nor cmd.exe /c is a reliable wait (run 46840014916 read C:\wootc\qemu
# before the install ended); Start-Process -Wait -PassThru is. The script
# writes NAME.out, NAME.err and NAME.exit under C:\wootc-e2e.
vmn_ps1() {
    local name=$1 args=$2 password=${3:-} host="$SCRIPT_DIR/wootc-files/vmn-$1.ps1"
    {
        printf '$ErrorActionPreference = "Stop"\n'
        printf '$a = @{ FilePath = "C:\\wootc-e2e\\wootc.exe"; ArgumentList = "%s"; Wait = $true; PassThru = $true; NoNewWindow = $true;\n' "$args"
        printf '  RedirectStandardOutput = "C:\\wootc-e2e\\%s.out"; RedirectStandardError = "C:\\wootc-e2e\\%s.err" }\n' "$name" "$name"
        if [ -n "$password" ]; then
            printf 'Set-Content -NoNewline -Path C:\\wootc-e2e\\%s.in -Value "%s`n"\n' "$name" "$password"
            printf '$a.RedirectStandardInput = "C:\\wootc-e2e\\%s.in"\n' "$name"
        fi
        printf '$p = Start-Process @a\n'
        [ -z "$password" ] || printf 'Remove-Item -Force C:\\wootc-e2e\\%s.in\n' "$name"
        printf 'Set-Content -Path C:\\wootc-e2e\\%s.exit -Value $p.ExitCode\n' "$name"
        printf 'Write-Output ("exit=" + $p.ExitCode)\n'
    } > "$host"
    qga_call write "/shared/vmn-$name.ps1" "C:\\wootc-e2e\\$name.ps1" >/dev/null ||
        { infra_fail "vm-native: cannot copy $name.ps1 into the guest"; exit 1; }
}

vmn_stage() {
    step "vm-native: stage the app and the signed runtime"
    [ -s "$SCRIPT_DIR/wootc-files/wootc.exe" ] || { infra_fail "vm-native: wootc-files/wootc.exe is missing"; exit 1; }
    [ -s "$SCRIPT_DIR/wootc-files/wootc-vm-runtime.zip" ] || { infra_fail "vm-native: wootc-files/wootc-vm-runtime.zip is missing"; exit 1; }
    # Preparation reserves 40 GiB + 40 GiB + 8 GiB on C:. Dockur grew the
    # virtual disk (WOOTC_E2E_DISK_SIZE); give C: the new space.
    # Run 46819596360: Dockur grew the disk, but C: kept 60 GiB free.
    local space
    # Run 46824652878: the fixture's WinRE partition sits right after C:
    # and blocks the extension. This is a disposable test guest: disable
    # WinRE and remove that partition so C: can take the grown disk.
    space=$(vmn_guest 'Update-HostStorageCache
$p = Get-Partition -DriveLetter C
$after = Get-Partition -DiskNumber $p.DiskNumber | Where-Object { $_.Type -eq "Recovery" -and $_.Offset -gt $p.Offset }
if ($after) { reagentc.exe /disable | Out-Null; $after | Remove-Partition -Confirm:$false; Write-Output "removed-recovery-after-c" }
$s = Get-PartitionSupportedSize -DriveLetter C
Write-Output ("c-size=" + $p.Size + " c-max=" + $s.SizeMax)
if ($p.Size -lt ($s.SizeMax - 1MB)) { try { Resize-Partition -DriveLetter C -Size $s.SizeMax -ErrorAction Stop; Write-Output "resized" } catch { Write-Output ("resize-error=" + $_) } }
Get-Partition -DiskNumber $p.DiskNumber | ForEach-Object { Write-Output ("part " + $_.PartitionNumber + " " + $_.Type + " " + [math]::Round($_.Size / 1GB, 1) + "GiB") }
Write-Output ("free-gib=" + [math]::Floor((Get-Volume C).SizeRemaining / 1GB))')
    printf '%s\n' "$space" | sed 's/^/    /'
    [ "$(printf '%s\n' "$space" | sed -n 's/^free-gib=//p')" -ge 88 ] 2>/dev/null ||
        { infra_fail "vm-native: C: has under the 88 GiB that preparation reserves"; exit 1; }
    vmn_guest 'New-Item -ItemType Directory -Force C:\wootc-e2e | Out-Null; Remove-Item -Recurse -Force C:\wootc -ErrorAction SilentlyContinue' >/dev/null
    WOOTC_QGA_CALL_TIMEOUT=3600 qga_call write /shared/wootc-vm-runtime.zip 'C:\wootc-e2e\wootc-vm-runtime.zip' >/dev/null ||
        { infra_fail "vm-native: cannot copy the runtime into the guest"; exit 1; }
    WOOTC_QGA_CALL_TIMEOUT=600 qga_call write /shared/wootc.exe 'C:\wootc-e2e\wootc.exe' >/dev/null ||
        { infra_fail "vm-native: cannot copy wootc.exe into the guest"; exit 1; }
    # The app creates C:\wootc itself with a protected DACL and installs the
    # runtime through its verified installer. A harness-made C:\wootc
    # inherits C:'s ACL and the app refuses it (run 46833968318).
    local staged sum
    sum=$(sha256sum "$SCRIPT_DIR/wootc-files/wootc-vm-runtime.zip" | cut -d' ' -f1)
    vmn_ps1 install-runtime "vm install-runtime -archive C:\\wootc-e2e\\wootc-vm-runtime.zip -sha256 $sum"
    staged=$(vmn_guest_long 900 "& C:\\wootc-e2e\\install-runtime.ps1
Get-Content C:\\wootc-e2e\\install-runtime.out, C:\\wootc-e2e\\install-runtime.err -ErrorAction SilentlyContinue
Write-Output (\"qemu=\" + (Test-Path C:\\wootc\\qemu\\qemu-system-x86_64.exe))
Write-Output (\"sums=\" + (Test-Path C:\\wootc\\qemu\\SHA256SUMS.sig))
Write-Output (\"sb=\" + (Confirm-SecureBootUEFI))")
    printf '%s\n' "$staged" | sed 's/^/    /'
    case "$staged" in *qemu=True*sums=True*) ;; *) infra_fail "vm-native: runtime did not unpack"; exit 1 ;; esac
    case "$staged" in *sb=True*) ;; *) infra_fail "vm-native: the Windows guest does not run with Secure Boot on"; exit 1 ;; esac
    vmn_guest 'cmd.exe /d /c "bcdedit /enum {fwbootmgr}"' > "$VMN_EVIDENCE/bcd-fwbootmgr-before.txt"
    vmn_guest '(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString("o")' > "$VMN_EVIDENCE/windows-boot-before.txt"
    product_pass vmn-staged "App and signed runtime staged; Windows runs with Secure Boot on"
}

vmn_prepare() {
    step "vm-native: wootc.exe vm prepare (helper VM installs $IMAGE_REF)"
    vmn_frame prepare-start
    vmn_ps1 prepare "vm prepare -image $IMAGE_REF -username $VMN_USER -password-stdin" "$VMN_PASSWORD"
    vmn_guest "Start-Process -WindowStyle Hidden -FilePath powershell.exe -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','C:\\wootc-e2e\\prepare.ps1'" >/dev/null
    local started deadline now out
    started=$(date +%s); deadline=$((started + VMN_PREPARE_BUDGET))
    while :; do
        sleep 60
        now=$(date +%s)
        out=$(vmn_guest 'if (Test-Path C:\wootc-e2e\prepare.exit) { "exit=" + (Get-Content C:\wootc-e2e\prepare.exit).Trim() }
Get-Content -Tail 1 C:\wootc-e2e\prepare.err -ErrorAction SilentlyContinue') || true
        info "  prepare $(( (now - started) / 60 )) min: $(printf '%s' "$out" | tail -1 | cut -c1-160)"
        case "$out" in *exit=*) break ;; esac
        [ "$now" -lt "$deadline" ] || vmn_fail "vm prepare did not finish in ${VMN_PREPARE_BUDGET}s"
        [ $(( (now - started) % 900 )) -lt 60 ] && vmn_frame "prepare-$(( (now - started) / 60 ))m"
    done
    echo "prepare_seconds=$(( $(date +%s) - started ))" >> "$VMN_EVIDENCE/timings.txt"
    vmn_guest 'Get-Content C:\wootc-e2e\prepare.out' > "$VMN_EVIDENCE/prepare-state.json"
    case "$out" in *exit=0*) ;; *) vmn_fail "vm prepare failed ($(printf '%s' "$out" | grep -o 'exit=[0-9]*'))" ;; esac
    grep -q '"phase":"ready"' "$VMN_EVIDENCE/prepare-state.json" ||
        vmn_fail "vm prepare ended outside ready: $(cat "$VMN_EVIDENCE/prepare-state.json")"
    product_pass vmn-prepared "The app prepared Linux in C:\\wootc\\disks\\root.disk ($(grep -o 'prepare_seconds=[0-9]*' "$VMN_EVIDENCE/timings.txt"))"
}

vmn_promote() {
    step "vm-native: wootc.exe vm promote (export, ESP, one-shot BCD)"
    local out
    vmn_ps1 promote "vm promote"
    out=$(vmn_guest_long 2400 '& C:\wootc-e2e\promote.ps1
Get-Content C:\wootc-e2e\promote.out
Get-Content -Tail 5 C:\wootc-e2e\promote.err')
    printf '%s\n' "$out" | sed 's/^/    /'
    case "$out" in *exit=0*) ;; *) vmn_fail "vm promote failed" ;; esac
    local armed
    armed=$(vmn_guest '$ErrorActionPreference = "SilentlyContinue"
$fw = cmd.exe /d /c "bcdedit /enum {fwbootmgr}" | Out-String
Write-Output ("bootsequence=" + [bool]($fw -match "bootsequence"))
$bm = cmd.exe /d /c "bcdedit /enum {bootmgr}" | Out-String
Write-Output ("default-windows=" + [bool]($bm -match "default\s+\{current\}|default\s+\{[0-9a-f-]+\}"))
$esp = Get-Partition -DiskNumber (Get-Partition -DriveLetter C).DiskNumber | Where-Object { $_.GptType -eq "{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}" } | Select-Object -First 1
$m = "C:\wootc-e2e\esp\"
New-Item -ItemType Directory -Force $m | Out-Null
$esp | Add-PartitionAccessPath -AccessPath $m
foreach ($p in @("EFI\fedora\shimx64.efi","EFI\fedora\grubx64.efi","EFI\fedora\grub.cfg","EFI\wootc\promotion\kernel","EFI\wootc\promotion\native-initramfs")) { Write-Output ("esp:" + $p + "=" + (Test-Path (Join-Path $m $p))) }
Get-Content (Join-Path $m "EFI\fedora\grub.cfg")
$esp | Remove-PartitionAccessPath -AccessPath $m
Write-Output ("dirty=" + (fsutil dirty query C:))')
    printf '%s\n' "$armed" > "$VMN_EVIDENCE/armed.txt"
    sed 's/^/    /' "$VMN_EVIDENCE/armed.txt"
    case "$armed" in *bootsequence=True*) ;; *) vmn_fail "no one-shot boot is armed after promote" ;; esac
    if printf '%s\n' "$armed" | grep -q '^esp:.*=False'; then vmn_fail "promote left the ESP incomplete"; fi
    grep -q 'wootc.host_uuid=' "$VMN_EVIDENCE/armed.txt" || vmn_fail "the native GRUB entry has no wootc.host_uuid"
    product_pass vmn-armed "One-shot native boot armed through the image's own chain; Windows stays the default"
}

vmn_native_boot() {
    step "vm-native: restart Windows into Linux"
    local before deadline
    before=$(wc -c < "$PTY" 2>/dev/null || echo 0)
    vmn_guest 'shutdown.exe /r /t 1 /f' >/dev/null || true
    qga_wait_down "windows-restart" 300 || vmn_fail "Windows did not restart"
    deadline=$(( $(date +%s) + 600 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        snapshot_serial || true
        if tail -c +"$((before + 1))" "$PTY" 2>/dev/null | grep -aq "Booting \`"; then break; fi
        sleep 5
    done
    tail -c +"$((before + 1))" "$PTY" | grep -aq "Booting \`" || vmn_fail "the image's GRUB never started a kernel"
    product_pass vmn-grub "Firmware started the image's GRUB from the ESP and it booted the native entry"
    # Linux has no guest agent and no serial console here. Wait for GNOME,
    # and keep Windows from answering meanwhile: a Windows identity now
    # would mean the firmware fell back.
    local n
    for n in 1 2 3 4 5 6 7 8 9 10; do
        sleep 30
        vmn_frame "native-$n"
        if qga_windows_probe 5 >/dev/null 2>&1; then vmn_fail "Windows came back instead of Linux"; fi
    done
    step "vm-native: press the power button; Linux must shut down and Windows return"
    local return_started
    return_started=$(date +%s)
    vmn_hmp system_powerdown >/dev/null || true
    sleep 20; vmn_frame power-dialog
    # GNOME powers off after its 60-second dialog. The container restarts
    # QEMU; the one-shot is used up, so Windows Boot Manager runs.
    qga_wait_windows 900 || vmn_fail "Windows did not come back after Linux shut down"
    echo "linux_to_windows_seconds=$(( $(date +%s) - return_started ))" >> "$VMN_EVIDENCE/timings.txt"
    vmn_frame windows-back
    local back
    back=$(vmn_guest '$fw = cmd.exe /d /c "bcdedit /enum {fwbootmgr}" | Out-String
Write-Output ("bootsequence=" + [bool]($fw -match "bootsequence"))
Write-Output ("dirty=" + (fsutil dirty query C:))
Write-Output ("boot=" + (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString("o"))
$d = Get-Item C:\wootc\disks\root.disk; Write-Output ("rootdisk-write=" + $d.LastWriteTimeUtc.ToString("o"))')
    printf '%s\n' "$back" > "$VMN_EVIDENCE/windows-back.txt"
    sed 's/^/    /' "$VMN_EVIDENCE/windows-back.txt"
    case "$back" in *bootsequence=False*) ;; *) vmn_fail "the one-shot boot is still armed after the return" ;; esac
    case "$back" in *"is NOT Dirty"*) ;; *) vmn_fail "C: is dirty after Linux used it" ;; esac
    product_pass vmn-windows-back "Windows came back by itself, C: clean, no boot entry left armed"
}

# Read the guest's own journal from root.disk with the guest stopped.
vmn_offline_proof() {
    step "vm-native: read the native boot from root.disk offline"
    "$DOCKER" stop -t 120 "$CONTAINER_NAME" >/dev/null 2>&1 || true
    local work="$STORAGE_DIR/vmn-offline" raw nbd=/dev/nbd0 part loop root journal
    mkdir -p "$work/ntfs" "$work/root"
    sudo modprobe nbd max_part=16 || { infra_fail "vm-native: no nbd module for the offline read"; return 1; }
    sudo qemu-nbd --read-only -c "$nbd" "$STORAGE_DIR/data.qcow2" || { infra_fail "vm-native: qemu-nbd failed"; return 1; }
    sleep 2; sudo partprobe "$nbd" 2>/dev/null || true
    for part in "$nbd"p*; do
        [ "$(sudo blkid -o value -s TYPE "$part" 2>/dev/null)" = ntfs ] || continue
        sudo mount -t ntfs3 -o ro "$part" "$work/ntfs" 2>/dev/null || sudo ntfs-3g -o ro "$part" "$work/ntfs" || continue
        [ -f "$work/ntfs/wootc/disks/root.disk" ] && break
        sudo umount "$work/ntfs"
    done
    raw="$work/ntfs/wootc/disks/root.disk"
    [ -f "$raw" ] || { sudo qemu-nbd -d "$nbd" >/dev/null; vmn_fail "offline: no root.disk on the Windows volume"; }
    loop=$(sudo losetup -f --show -r -P "$raw"); sleep 2
    for part in "$loop"p*; do
        case "$(sudo blkid -o value -s TYPE "$part" 2>/dev/null)" in
            xfs) sudo mount -o ro,norecovery "$part" "$work/root" 2>/dev/null ;;
            btrfs) sudo mount -o ro "$part" "$work/root" 2>/dev/null ;;
            ext4) sudo mount -o ro,noload "$part" "$work/root" 2>/dev/null ;;
            *) continue ;;
        esac || continue
        [ -d "$work/root/ostree/deploy" ] && { root=$work/root; break; }
        sudo umount "$work/root"
    done
    if [ -n "${root:-}" ]; then
        journal=$(sudo sh -c "ls -d '$root'/ostree/deploy/*/var/log/journal 2>/dev/null | head -1")
        # shellcheck disable=SC2024  # only journalctl needs root; evidence stays the runner's
        sudo journalctl -D "$journal" --no-pager -o short-monotonic -k -g '(?i)command line|locked down|lockdown|secure ?boot' \
            > "$VMN_EVIDENCE/guest-journal.txt" 2>&1 || true
        # shellcheck disable=SC2024  # as above
        sudo journalctl -D "$journal" --no-pager --list-boots > "$VMN_EVIDENCE/guest-boots.txt" 2>&1 || true
        sudo umount "$work/root"
    fi
    sudo losetup -d "$loop"; sudo umount "$work/ntfs"; sudo qemu-nbd -d "$nbd" >/dev/null
    sed 's/^/    journal: /' "$VMN_EVIDENCE/guest-journal.txt" | tail -20
    grep -q 'wootc.host_uuid=' "$VMN_EVIDENCE/guest-journal.txt" ||
        vmn_fail "offline: the guest journal has no boot with wootc.host_uuid; Linux never ran natively"
    grep -qiE 'locked down from EFI Secure Boot|secure ?boot enabled' "$VMN_EVIDENCE/guest-journal.txt" ||
        vmn_fail "offline: the native boot did not record Secure Boot"
    product_pass vmn-native-journal "The installed system's own journal records the native boot from C: with Secure Boot on"
}

vm_native_lane() {
    mkdir -p "$VMN_EVIDENCE"
    vmn_stage
    vmn_prepare
    vmn_promote
    vmn_native_boot
    vmn_offline_proof
    pass "vm-native lane PASSED: prepare, promote, native Linux from C: under Secure Boot, Windows back"
}
