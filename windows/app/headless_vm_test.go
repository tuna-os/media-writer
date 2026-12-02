package main

import (
	"strings"
	"testing"
)

func TestVMPrepareRefusesAPasswordOutsideStandardInput(t *testing.T) {
	app := NewApp()
	for _, args := range [][]string{
		{"-image", "ghcr.io/tuna-os/bonito:gnome", "-username", "tuna"},
		{"-image", "ghcr.io/tuna-os/bonito:gnome", "-username", "tuna", "-password", "secret"},
	} {
		if code := headlessVMPrepare(app, args, strings.NewReader("secret\n")); code != 2 {
			t.Fatalf("vm prepare %v = %d, want usage error 2", args, code)
		}
	}
}

func TestVMIsAHeadlessVerb(t *testing.T) {
	if !isHeadlessInvocation([]string{"wootc.exe", "vm", "status"}) {
		t.Fatal("vm must not start the webview")
	}
}

func TestVMInstallRuntimeNeedsArchiveAndDigest(t *testing.T) {
	for _, args := range [][]string{{"install-runtime"}, {"install-runtime", "-archive", "x.zip"}, {"install-runtime", "-sha256", "ab"}} {
		if code := headlessVM(args); code != 2 {
			t.Fatalf("vm %v = %d, want usage error 2", args, code)
		}
	}
}
