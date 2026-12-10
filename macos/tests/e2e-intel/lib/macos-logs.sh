#!/usr/bin/env bash
# macos-logs.sh — read the logs of a stopped macOS guest from its disk image,
# for a prime or an E2E run that never reached SSH. Source it.
#
# The guest must be stopped. It attaches the largest disk image in
# MAC_STORAGE read-only, mounts each APFS volume with apfs-fuse (read-only),
# and copies the first-boot, harness and install logs plus a listing of the
# LaunchDaemons and Users folders into OUT_DIR/guest-logs.

# Ubuntu 24.04 has no apfs-fuse package (run 48488291684), so build the
# pinned source.
APFS_FUSE_COMMIT=66b86bd525e8cb90f9012543be89b1f092b75cf3
apfs_fuse_build() {
	local src
	src=$(mktemp -d)
	sudo apt-get update -qq &&
		sudo apt-get install -y -qq build-essential cmake git libfuse3-dev libbz2-dev zlib1g-dev libattr1-dev fuse3 &&
		git -C "$src" init -q &&
		git -C "$src" fetch -q --depth 1 https://github.com/sgan81/apfs-fuse "$APFS_FUSE_COMMIT" &&
		git -C "$src" checkout -q FETCH_HEAD &&
		git -C "$src" submodule update -q --init --depth 1 &&
		cmake -S "$src" -B "$src/build" -DCMAKE_BUILD_TYPE=Release -DUSE_FUSE3=ON >/dev/null &&
		make -C "$src/build" -j"$(nproc)" apfs-fuse >/dev/null &&
		sudo install -m 0755 "$src/build/apfs-fuse" /usr/local/bin/apfs-fuse
}

macos_guest_logs() { # OUT_DIR
	local out="$1/guest-logs" img loop part vol mnt
	mkdir -p "$out"
	if ! command -v apfs-fuse >/dev/null 2>&1; then
		apfs_fuse_build >"$out/apfs-fuse-build.log" 2>&1 ||
			{ echo "apfs-fuse build failed; guest logs not read" >"$out/README.txt"; return 0; }
	fi
	img=$(find "${MAC_STORAGE:?}" -maxdepth 2 -type f \( -name '*.img' -o -name '*.qcow2' \) \
		! -name boot.img -printf '%s %p\n' 2>/dev/null | sort -n | tail -1 | cut -d' ' -f2-)
	[ -n "$img" ] || { echo "no disk image in $MAC_STORAGE" >"$out/README.txt"; return 0; }
	loop=$(sudo losetup --find --show -P --read-only "$img") || return 0
	sudo partx -a "$loop" >/dev/null 2>&1 || true
	mnt=$(mktemp -d)
	for part in "$loop"p*; do
		for vol in 0 1 2 3 4 5; do
			sudo apfs-fuse -o ro,allow_other -v "$vol" "$part" "$mnt" >/dev/null 2>&1 || continue
			{
				echo "== $part volume $vol"
				sudo ls -la "$mnt/root" "$mnt/root/Users" "$mnt/root/Library/LaunchDaemons" \
					"$mnt/root/private/var/log" 2>&1 | head -80
			} >>"$out/listing.txt"
			for f in private/var/log/macos-unattended-firstboot.log private/var/log/tunaos-e2e-harness.log \
				private/var/log/install.log private/var/log/system.log; do
				if sudo test -f "$mnt/root/$f"; then
					# The copy belongs to the runner user, so the redirect is not under sudo.
					# shellcheck disable=SC2024
					sudo tail -c 400000 "$mnt/root/$f" >"$out/v$vol-$(basename "$f")" 2>/dev/null || true
				fi
			done
			# A second install stage that stalls leaves only "macOS Install Data"
			# (run 48546229353): keep its listing and its logs.
			if sudo test -d "$mnt/root/macOS Install Data"; then
				sudo find "$mnt/root/macOS Install Data" -maxdepth 3 -printf '%TY-%Tm-%Td %TH:%TM %s %p\n' 2>/dev/null |
					head -300 >"$out/v$vol-install-data-listing.txt" || true
				sudo find "$mnt/root/macOS Install Data" -maxdepth 4 -type f \( -name '*.log' -o -name '*.plist' \) -size -2M 2>/dev/null |
					head -40 | while IFS= read -r f; do
						# shellcheck disable=SC2024
						sudo cat "$f" >"$out/v$vol-installdata-$(basename "$f")" 2>/dev/null || true
					done
			fi
			sudo umount "$mnt" 2>/dev/null || sudo fusermount -u "$mnt" 2>/dev/null || true
		done
	done
	sudo losetup -d "$loop" 2>/dev/null || true
	rmdir "$mnt" 2>/dev/null || true
	ls -la "$out"
}
