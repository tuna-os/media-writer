package main

import "strings"

// These values are stamped at build time. The process environment and distro
// runtime branding cannot redirect privileged boot inputs or replace the key.
var releasesBaseURL = "https://github.com/tuna-os/media-writer/releases/"
var artifactPublicKey string

// bootManifestName is the signed manifest of the boot artifacts on a
// media-writer release. That release's own SHA256SUMS lists the app
// downloads (DMG, MSI, Flatpaks) and has no signature, so the boot files
// have a manifest of their own. Releases of windows-release.yml sign
// SHA256SUMS itself; fetchArtifactChecksums falls back to it.
const bootManifestName = "boot-SHA256SUMS"

func deployerBaseURL() string {
	if tag := strings.TrimSpace(releaseTag); tag != "" {
		return releasesBaseURL + "download/" + tag + "/"
	}
	return releasesBaseURL + "latest/download/"
}
