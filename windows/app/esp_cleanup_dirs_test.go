package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func espExists(t *testing.T, root, rel string) bool {
	t.Helper()
	_, err := os.Lstat(filepath.Join(root, filepath.FromSlash(rel)))
	if err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	return err == nil
}

func hexSHA256(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// writeSignedChainArchive builds the rollback archive the way
// payload/migration/lib/wootc_esp_transaction.py refresh() does and returns
// its ESP-relative directory.
func writeSignedChainArchive(t *testing.T, root, seed string) string {
	t.Helper()
	hashes := map[string]string{}
	for _, name := range []string{"shimx64.efi", "grubx64.efi", "mmx64.efi"} {
		hashes[name] = hexSHA256([]byte(seed + name))
	}
	// Python: json.dumps(old_hashes, sort_keys=True).
	canonical := `{"grubx64.efi": "` + hashes["grubx64.efi"] + `", "mmx64.efi": "` + hashes["mmx64.efi"] + `", "shimx64.efi": "` + hashes["shimx64.efi"] + `"}`
	rel := "EFI/wootc/archive/" + hexSHA256([]byte(canonical))
	dir := filepath.Join(root, filepath.FromSlash(rel))
	for name := range hashes {
		writeFile(t, filepath.Join(dir, name), seed+name)
	}
	record, err := json.Marshal(hashes)
	if err != nil {
		t.Fatal(err)
	}
	writeFile(t, filepath.Join(dir, "hashes.json"), string(record)+"\n")
	return rel
}

func installOwnedWootcFiles(t *testing.T, root string) {
	t.Helper()
	ours := []string{"EFI/wootc/phase2-vmlinuz", "EFI/wootc/phase2-initramfs.img", "EFI/wootc/grub.cfg", "EFI/almalinux/grub.cfg"}
	for _, rel := range ours {
		writeFile(t, filepath.Join(root, filepath.FromSlash(rel)), "# wootc owned")
	}
	if err := recordESPOwnership(root, ours); err != nil {
		t.Fatal(err)
	}
}

// Run 47456489028: every owned file was removed, yet EFI\wootc stayed.
func TestESPCleanupRemovesEmptiedWootcNamespace(t *testing.T) {
	root := t.TempDir()
	installOwnedWootcFiles(t, root)
	if err := os.MkdirAll(filepath.Join(root, "EFI", "wootc", "empty", "deeper"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := cleanupESPOwnedFiles(root); err != nil {
		t.Fatal(err)
	}
	if espExists(t, root, "EFI/wootc") {
		t.Fatal("EFI/wootc remains after every owned file was removed")
	}
	if !espExists(t, root, "EFI/almalinux") {
		t.Fatal("a directory outside EFI/wootc was removed")
	}
}

func TestESPCleanupRemovesSignedChainArchive(t *testing.T) {
	root := t.TempDir()
	installOwnedWootcFiles(t, root)
	writeSignedChainArchive(t, root, "old trio ")
	writeSignedChainArchive(t, root, "older trio ")
	if err := cleanupESPOwnedFiles(root); err != nil {
		t.Fatal(err)
	}
	if espExists(t, root, "EFI/wootc") {
		t.Fatal("EFI/wootc remains with the signed-chain rollback archive")
	}
}

func TestESPCleanupKeepsArchiveWithoutProvenShape(t *testing.T) {
	cases := map[string]func(t *testing.T, root, rel string){
		"extra file": func(t *testing.T, root, rel string) {
			writeFile(t, filepath.Join(root, filepath.FromSlash(rel), "notes.txt"), "foreign")
		},
		"content differs from record": func(t *testing.T, root, rel string) {
			writeFile(t, filepath.Join(root, filepath.FromSlash(rel), "shimx64.efi"), "other bytes")
		},
		"record missing": func(t *testing.T, root, rel string) {
			if err := os.Remove(filepath.Join(root, filepath.FromSlash(rel), "hashes.json")); err != nil {
				t.Fatal(err)
			}
		},
		"name is not the record hash": func(t *testing.T, root, rel string) {
			renamed := filepath.Join(root, "EFI", "wootc", "archive", hexSHA256([]byte("another id")))
			if err := os.Rename(filepath.Join(root, filepath.FromSlash(rel)), renamed); err != nil {
				t.Fatal(err)
			}
		},
		"name is not a hash": func(t *testing.T, root, rel string) {
			renamed := filepath.Join(root, "EFI", "wootc", "archive", "backup")
			if err := os.Rename(filepath.Join(root, filepath.FromSlash(rel)), renamed); err != nil {
				t.Fatal(err)
			}
		},
	}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			root := t.TempDir()
			installOwnedWootcFiles(t, root)
			rel := writeSignedChainArchive(t, root, "old trio ")
			mutate(t, root, rel)
			before := map[string]string{}
			walkFiles(t, filepath.Join(root, "EFI", "wootc", "archive"), before)
			if err := cleanupESPOwnedFiles(root); err != nil {
				t.Fatal(err)
			}
			after := map[string]string{}
			walkFiles(t, filepath.Join(root, "EFI", "wootc", "archive"), after)
			if len(before) == 0 || len(after) != len(before) {
				t.Fatalf("unproven archive files changed: %d before, %d after", len(before), len(after))
			}
			for path, data := range before {
				if after[path] != data {
					t.Fatalf("unproven archive file changed: %s", path)
				}
			}
		})
	}
}

func walkFiles(t *testing.T, dir string, into map[string]string) {
	t.Helper()
	err := filepath.WalkDir(dir, func(path string, entry os.DirEntry, err error) error {
		if err != nil || entry.IsDir() {
			return err
		}
		data, err := os.ReadFile(path)
		into[path] = string(data)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
}

// Only empty directories go: a foreign file keeps its directory and every
// parent up to EFI/wootc.
func TestESPCleanupKeepsDirectoriesThatHoldForeignFiles(t *testing.T) {
	root := t.TempDir()
	installOwnedWootcFiles(t, root)
	writeFile(t, filepath.Join(root, "EFI", "wootc", "kept", "deep", "foreign.efi"), "foreign")
	if err := os.MkdirAll(filepath.Join(root, "EFI", "wootc", "kept", "empty"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(root, "EFI", "other"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := cleanupESPOwnedFiles(root); err != nil {
		t.Fatal(err)
	}
	if data, err := os.ReadFile(filepath.Join(root, "EFI", "wootc", "kept", "deep", "foreign.efi")); err != nil || string(data) != "foreign" {
		t.Fatal("foreign file changed")
	}
	if espExists(t, root, "EFI/wootc/kept/empty") {
		t.Fatal("empty directory beside a foreign one remains")
	}
	if !espExists(t, root, "EFI/other") {
		t.Fatal("empty directory outside EFI/wootc was removed")
	}
}

// A directory link is never followed: its target keeps its contents even
// when the target directory is empty.
func TestESPCleanupDoesNotFollowDirectoryLinks(t *testing.T) {
	root := t.TempDir()
	installOwnedWootcFiles(t, root)
	outside := t.TempDir()
	if err := os.MkdirAll(filepath.Join(outside, "empty"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(root, "EFI", "wootc", "link")); err != nil {
		t.Skipf("symlinks unavailable: %v", err)
	}
	if err := cleanupESPOwnedFiles(root); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(outside, "empty")); err != nil {
		t.Fatal("cleanup followed a directory link out of the ESP")
	}
	if !espExists(t, root, "EFI/wootc/link") {
		t.Fatal("link was removed")
	}
}
