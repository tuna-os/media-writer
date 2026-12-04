package main

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"
)

func publishedExport(t *testing.T) (string, VMState) {
	t.Helper()
	data, state := vmExportFixture(t, withSignedChain)
	dir := t.TempDir()
	if _, err := unpackVMBootExport(bytes.NewReader(data), dir, state, "0123456789ABCDEF"); err != nil {
		t.Fatal(err)
	}
	return dir, state
}

func TestArmTimeVerificationAcceptsTheUnchangedExport(t *testing.T) {
	dir, state := publishedExport(t)
	manifest, native, err := readVerifiedVMBootExport(dir, state, "0123456789ABCDEF")
	if err != nil {
		t.Fatal(err)
	}
	if !manifest.SignedChain() {
		t.Fatal("signed chain lost")
	}
	if _, err := vmPromotionESPPlan(manifest, native, "Bonito"); err != nil {
		t.Fatalf("a verified export does not make a plan: %v", err)
	}
}

func TestArmTimeVerificationRefusesChangedInputs(t *testing.T) {
	cases := map[string]func(dir string, state *VMState) string{
		"kernel replaced": func(dir string, _ *VMState) string {
			os.WriteFile(filepath.Join(dir, "kernel"), []byte("other"), 0600)
			return "0123456789ABCDEF"
		},
		"shim replaced": func(dir string, _ *VMState) string {
			os.WriteFile(filepath.Join(dir, "shimx64.efi"), []byte("other"), 0600)
			return "0123456789ABCDEF"
		},
		"another run": func(_ string, state *VMState) string {
			state.RunID = "run-99999"
			return "0123456789ABCDEF"
		},
		"no host volume": func(string, *VMState) string { return "" },
	}
	for name, change := range cases {
		t.Run(name, func(t *testing.T) {
			dir, state := publishedExport(t)
			host := change(dir, &state)
			if _, _, err := readVerifiedVMBootExport(dir, state, host); err == nil {
				t.Fatal("accepted")
			}
		})
	}
}
