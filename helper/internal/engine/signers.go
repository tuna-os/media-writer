package engine

import (
	_ "embed"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// sigstoreTrustedRoot is Sigstore's public-good trusted root (Fulcio CAs,
// Rekor logs, timestamp authority), copied from
// github.com/sigstore/root-signing targets/trusted_root.json at commit
// e49f0191bb84f143d8ef42d217ffc413664a6f19 (2026-12-07). write-medium needs
// it to check a keyless signature offline. It changes only when Sigstore
// rotates a key; refresh it from that file then.
//
//go:embed sigstore-trusted-root.json
var sigstoreTrustedRoot []byte

// Signer is the CI run that must have signed an installer image: the
// certificate identity (the workflow file that holds the signing job), and
// the repository and ref the run belonged to. write-medium checks all three
// (tuna-os/tacklebox#556).
type Signer struct {
	IdentityRegexp   string
	SourceRepository string
	SourceRef        string
}

// tunaOSSigner signs the installer images tunaOS publishes itself:
// image-installer.yml on tunaOS main.
var tunaOSSigner = Signer{
	IdentityRegexp:   `^https://github\.com/tuna-os/tunaOS/\.github/workflows/image-installer\.yml@refs/heads/main$`,
	SourceRepository: "https://github.com/tuna-os/tunaOS",
	SourceRef:        "refs/heads/main",
}

// siblingSigner signs the installer image of a BuildStream sibling. The
// sibling's main branch calls tunaOS's image-installer.yml at a full commit
// SHA, so the identity names that file at a SHA and the run belongs to the
// sibling, not to tunaOS.
func siblingSigner(repo string) Signer {
	return Signer{
		IdentityRegexp:   `^https://github\.com/tuna-os/tunaOS/\.github/workflows/image-installer\.yml@[0-9a-f]{40}$`,
		SourceRepository: "https://github.com/tuna-os/" + repo,
		SourceRef:        "refs/heads/main",
	}
}

// installerSigners maps each registry repository that holds installer
// images to its signer. A cell from any other repository is refused: an
// image is only as trustworthy as the run that is allowed to sign it.
var installerSigners = map[string]Signer{
	"ghcr.io/tuna-os/installer":          tunaOSSigner,
	"ghcr.io/tuna-os/brussels-installer": siblingSigner("brussels"),
	"ghcr.io/tuna-os/tromso-installer":   siblingSigner("tromso"),
	"ghcr.io/tuna-os/ohio-installer":     siblingSigner("ohio"),
}

// signerFor returns the signer a cell must carry. A local OCI layout
// directory (a test fixture or a developer's build) has no registry
// repository; it must carry tunaOS's own signature in its sidecar bundles.
func signerFor(cell string) (Signer, error) {
	if st, err := os.Stat(cell); err == nil && st.IsDir() {
		return tunaOSSigner, nil
	}
	repo := cell
	if i := strings.Index(repo, "@"); i >= 0 {
		repo = repo[:i]
	}
	// A tag follows the last colon after the last slash (a port does not).
	if slash := strings.LastIndex(repo, "/"); slash >= 0 {
		if colon := strings.LastIndex(repo[slash:], ":"); colon >= 0 {
			repo = repo[:slash+colon]
		}
	}
	if s, ok := installerSigners[strings.ToLower(repo)]; ok {
		return s, nil
	}
	return Signer{}, fmt.Errorf("%s is not a TunaOS installer image repository", repo)
}

// writeTrustRoot writes the embedded trusted root beside the staged image
// for write-medium's --trust-root and returns its path and a cleanup.
func writeTrustRoot(dir string) (string, func(), error) {
	f, err := os.CreateTemp(dir, ".sigstore-trusted-root-*.json")
	if err != nil {
		return "", nil, err
	}
	name := f.Name()
	cleanup := func() { _ = os.Remove(name) }
	if _, err := f.Write(sigstoreTrustedRoot); err != nil {
		_ = f.Close()
		cleanup()
		return "", nil, err
	}
	if err := f.Close(); err != nil {
		cleanup()
		return "", nil, err
	}
	return filepath.Clean(name), cleanup, nil
}

// verifyArgs is the part of the write-medium command line that sets the
// signature policy.
func verifyArgs(s Signer, trustRoot string) []string {
	return []string{
		"--trust-root", trustRoot,
		"--identity-regexp", s.IdentityRegexp,
		"--source-repository", s.SourceRepository,
		"--source-ref", s.SourceRef,
	}
}
