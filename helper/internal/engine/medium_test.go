package engine

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/tuna-os/media-writer/helper/internal/protocol"
)

// fakeWriteMedium is the test stand-in for `tacklebox write-medium`: it
// writes deterministic bytes and prints the same stdout summary and stderr
// progress. Wired in engine_test.go's TestMain via FAKE_WRITE_MEDIUM.
func fakeWriteMedium() int {
	mode := os.Getenv("FAKE_WRITE_MEDIUM")
	args := os.Args[1:]
	if len(args) < 3 || args[0] != "write-medium" {
		fmt.Fprintln(os.Stderr, "usage: write-medium REF-OR-OCI-LAYOUT TARGET")
		return 2
	}
	out := args[2]
	if err := checkVerifyArgs(args[3:]); err != nil {
		fmt.Fprintln(os.Stderr, "Error:", err)
		return 4
	}
	if mode == "network" {
		fmt.Fprintln(os.Stderr, `fetch manifest: Get "https://ghcr.io/v2/": dial tcp: no such host`)
		return 1
	}
	if mode == "refuse" {
		fmt.Fprintf(os.Stderr, "Error: refusing to write target: %s is a non-empty file\n", out)
		return 1
	}
	if mode == "unsigned" {
		fmt.Fprintln(os.Stderr, "Error: receipt attestation bundle: no attestation bundle among 1 referrers of sha256:5d1e")
		return 1
	}
	payload := bytes.Repeat([]byte("CELL"), 1<<20) // 4 MiB
	sum := sha256.Sum256(payload)
	fmt.Fprintf(os.Stderr, "\r 50%% (%d / %d MiB)", 2, 4)
	fmt.Fprintln(os.Stderr)
	if err := os.WriteFile(out, payload, 0o644); err != nil {
		return 3
	}
	fmt.Printf("wrote %d bytes to %s\n", len(payload), out)
	fmt.Println("manifest sha256:5d1e1de95521dd31273571f66b92a8671755cb411d209c13bed4cab65db6f735")
	fmt.Printf("sha256 %s (read back and verified)\n", hex.EncodeToString(sum[:]))
	fmt.Println("chunks written 6, skipped 0")
	return 0
}

// checkVerifyArgs fails unless the helper asked for a verified write: a
// readable trust root that is the embedded one, a full signer policy, and
// no --insecure-skip-verify.
func checkVerifyArgs(flags []string) error {
	got := map[string]string{}
	for i := 0; i < len(flags); i++ {
		switch flags[i] {
		case "--insecure-skip-verify":
			return fmt.Errorf("verification was skipped")
		case "--trust-root", "--identity-regexp", "--source-repository", "--source-ref", "--layout-name":
			if i+1 >= len(flags) {
				return fmt.Errorf("%s has no value", flags[i])
			}
			got[flags[i]] = flags[i+1]
			i++
		}
	}
	for _, f := range []string{"--trust-root", "--identity-regexp", "--source-repository", "--source-ref"} {
		if got[f] == "" {
			return fmt.Errorf("missing %s", f)
		}
	}
	root, err := os.ReadFile(got["--trust-root"])
	if err != nil || !bytes.Equal(root, sigstoreTrustedRoot) {
		return fmt.Errorf("trust root %s is not the embedded one (%v)", got["--trust-root"], err)
	}
	return nil
}

const brusselsCell = "ghcr.io/tuna-os/brussels-installer:brussels-xfce-20261207"

func runFakeMedium(t *testing.T, mode string) (MediumResult, error, []map[string]any, string) {
	t.Helper()
	return runFakeMediumCell(t, mode, brusselsCell)
}

func runFakeMediumCell(t *testing.T, mode, cell string) (MediumResult, error, []map[string]any, string) {
	t.Helper()
	t.Setenv("FAKE_WRITE_MEDIUM", mode)
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	out := filepath.Join(dir, "cell.img")
	var ev capture
	res, err := FetchMedium(context.Background(), MediumOptions{
		Engine: exe, Cell: cell, Out: out, Resume: mode == "resume",
		Emitter: protocol.NewEmitter(&ev),
	})
	return res, err, ev.events(t), out
}

func TestFetchMediumSuccess(t *testing.T) {
	res, err, evs, out := runFakeMedium(t, "ok")
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(bytes.Repeat([]byte("CELL"), 1<<20))
	if res.Path != out || res.Bytes != 4<<20 || res.SHA256 != hex.EncodeToString(sum[:]) ||
		res.Manifest != "sha256:5d1e1de95521dd31273571f66b92a8671755cb411d209c13bed4cab65db6f735" ||
		!res.Verified {
		t.Fatalf("result %+v", res)
	}
	phases := map[string]bool{}
	for _, e := range evs {
		if e["event"] == "progress" {
			phases[e["phase"].(string)] = true
		}
	}
	if !phases["download"] {
		t.Errorf("no download progress in %v", evs)
	}
}

func TestFetchMediumNetworkFailure(t *testing.T) {
	_, err, _, _ := runFakeMedium(t, "network")
	var pe *protocol.Error
	if !errors.As(err, &pe) || pe.Kind != protocol.KindNetwork {
		t.Fatalf("got %v", err)
	}
}

func TestFetchMediumRefusal(t *testing.T) {
	_, err, _, _ := runFakeMedium(t, "refuse")
	var pe *protocol.Error
	if !errors.As(err, &pe) || pe.Kind != protocol.KindStorage {
		t.Fatalf("got %v", err)
	}
}

func TestParseMediumSummary(t *testing.T) {
	res, err := parseMediumSummary("wrote 6291456 bytes to /tmp/cell.img\nmanifest sha256:abc123\nsha256 def456 (read back and verified)\nchunks written 6, skipped 0\n")
	if err != nil || res.Bytes != 6291456 || res.Manifest != "sha256:abc123" || res.SHA256 != "def456" {
		t.Fatalf("%+v %v", res, err)
	}
	if _, err := parseMediumSummary("wrote it all, trust me\n"); err == nil {
		t.Fatal("garbage summary accepted")
	}
}

func TestClassifyMediumFailure(t *testing.T) {
	if got := classifyMediumFailure("digest mismatch", fmt.Errorf("x")); got.Kind != protocol.KindVerifyMismatch {
		t.Fatalf("mismatch: %v", got.Kind)
	}
	if got := classifyMediumFailure("", fmt.Errorf("x")); got.Kind != protocol.KindEngine {
		t.Fatalf("default: %v", got.Kind)
	}
}

func TestMediumProgressDedup(t *testing.T) {
	var ev capture
	tr := &mediumTracker{em: protocol.NewEmitter(&ev)}
	tr.line("\r 50% (2 / 4 MiB)")
	tr.line("\r 50% (2 / 4 MiB)")
	n := 0
	for _, l := range strings.Split(strings.TrimSpace(ev.String()), "\n") {
		if strings.Contains(l, `"event":"progress"`) {
			n++
		}
	}
	if n != 1 {
		t.Fatalf("duplicate progress emitted %d times", n)
	}
}

func TestClassifyMediumFailureIgnoresDigitsInPaths(t *testing.T) {
	e := classifyMediumFailure("Error: refusing to write target: /tmp/TestX4291/001/cell.img is a non-empty file", nil)
	if e.Kind != protocol.KindStorage {
		t.Fatalf("refusal misclassified: %v", e.Kind)
	}
	if e := classifyMediumFailure("write /tmp/a4291/cell.img: disk full", nil); e.Kind != protocol.KindEngine {
		t.Fatalf("path digits read as status: %v", e.Kind)
	}
	if e := classifyMediumFailure("fetch manifest: unexpected status 503 Service Unavailable", nil); e.Kind != protocol.KindNetwork {
		t.Fatalf("503 not network: %v", e.Kind)
	}
}

func TestFetchMediumLeavesNoTrustRootBehind(t *testing.T) {
	_, err, _, out := runFakeMedium(t, "ok")
	if err != nil {
		t.Fatal(err)
	}
	left, _ := filepath.Glob(filepath.Join(filepath.Dir(out), ".sigstore-trusted-root-*"))
	if len(left) != 0 {
		t.Fatalf("trust root files left: %v", left)
	}
}

func TestFetchMediumRefusesAnUnknownRepository(t *testing.T) {
	for _, cell := range []string{"ghcr.io/someone/brussels-installer:latest", "ghcr.io/tuna-os/brussels:latest", "/tmp/not-a-layout"} {
		t.Setenv("FAKE_WRITE_MEDIUM", "ok")
		exe, err := os.Executable()
		if err != nil {
			t.Fatal(err)
		}
		out := filepath.Join(t.TempDir(), "cell.img")
		_, err = FetchMedium(context.Background(), MediumOptions{Engine: exe, Cell: cell, Out: out, Emitter: protocol.NewEmitter(io.Discard)})
		var pe *protocol.Error
		if !errors.As(err, &pe) || pe.Kind != protocol.KindVerifyMismatch {
			t.Fatalf("%s: got %v", cell, err)
		}
		if _, statErr := os.Stat(out); statErr == nil {
			t.Fatalf("%s: the engine wrote %s", cell, out)
		}
	}
}

func TestFetchMediumUnsignedImageIsAVerifyFailure(t *testing.T) {
	_, err, _, _ := runFakeMedium(t, "unsigned")
	var pe *protocol.Error
	if !errors.As(err, &pe) || pe.Kind != protocol.KindVerifyMismatch {
		t.Fatalf("got %v", err)
	}
}

func TestSignerFor(t *testing.T) {
	layout := t.TempDir()
	cases := []struct {
		cell, repo string
	}{
		{brusselsCell, "https://github.com/tuna-os/brussels"},
		{"ghcr.io/tuna-os/brussels-installer@sha256:7283c41bc751cc385f0887e9efe9924470b3cd70707c164212698df369548507", "https://github.com/tuna-os/brussels"},
		{"GHCR.io/tuna-os/Tromso-Installer:tromso-kde-20261207", "https://github.com/tuna-os/tromso"},
		{"ghcr.io/tuna-os/installer:albacore-gnome-20261207", "https://github.com/tuna-os/tunaOS"},
		{layout, "https://github.com/tuna-os/tunaOS"},
	}
	for _, c := range cases {
		s, err := signerFor(c.cell)
		if err != nil || s.SourceRepository != c.repo || s.SourceRef != "refs/heads/main" {
			t.Errorf("%s: %+v %v", c.cell, s, err)
		}
	}
	for _, cell := range []string{"ghcr.io/tuna-os/brussels-installer-evil:x", "evil.io/tuna-os/brussels-installer:x", "ghcr.io/tuna-os:5000/brussels-installer"} {
		if _, err := signerFor(cell); err == nil {
			t.Errorf("%s accepted", cell)
		}
	}
}

func TestSiblingIdentityNeedsTheTunaOSWorkflowAtACommit(t *testing.T) {
	re := regexp.MustCompile(siblingSigner("brussels").IdentityRegexp)
	ok := "https://github.com/tuna-os/tunaOS/.github/workflows/image-installer.yml@2c2c2f1023a9132caa1ac49138e54e3fdbdf14d4"
	if !re.MatchString(ok) {
		t.Fatalf("%s refused", ok)
	}
	for _, bad := range []string{
		"https://github.com/tuna-os/tunaOS/.github/workflows/image-installer.yml@refs/heads/feature",
		"https://github.com/tuna-os/brussels/.github/workflows/image-installer.yml@2c2c2f1023a9132caa1ac49138e54e3fdbdf14d4",
		"https://github.com/tuna-os/tunaOS/.github/workflows/other.yml@2c2c2f1023a9132caa1ac49138e54e3fdbdf14d4",
	} {
		if re.MatchString(bad) {
			t.Errorf("%s accepted", bad)
		}
	}
}

func TestEmbeddedTrustRootIsSigstores(t *testing.T) {
	var root struct {
		MediaType string            `json:"mediaType"`
		CAs       []json.RawMessage `json:"certificateAuthorities"`
		Tlogs     []json.RawMessage `json:"tlogs"`
	}
	if err := json.Unmarshal(sigstoreTrustedRoot, &root); err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(root.MediaType, "application/vnd.dev.sigstore.trustedroot+json") || len(root.CAs) == 0 || len(root.Tlogs) == 0 {
		t.Fatalf("not a Sigstore trusted root: %s, %d CAs, %d logs", root.MediaType, len(root.CAs), len(root.Tlogs))
	}
}

func TestClassifySignatureFailures(t *testing.T) {
	if got := classifyMediumFailure(`Error: signature over sha256:5eda: no matching CertificateIdentity found`, fmt.Errorf("x")); got.Kind != protocol.KindVerifyMismatch {
		t.Fatalf("signature: %v", got.Kind)
	}
	if got := classifyMediumFailure(`Error: manifest has no org.tunaos.installer.receipt-sha256 annotation`, fmt.Errorf("x")); got.Kind != protocol.KindVerifyMismatch {
		t.Fatalf("receipt: %v", got.Kind)
	}
	if got := classifyMediumFailure(`Error: signature bundle: Get "https://ghcr.io/v2/": dial tcp: no such host`, fmt.Errorf("x")); got.Kind != protocol.KindNetwork {
		t.Fatalf("network while fetching a bundle: %v", got.Kind)
	}
}
