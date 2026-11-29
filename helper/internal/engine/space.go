package engine

import (
	"fmt"
	"math"
	"path/filepath"

	"github.com/tuna-os/media-writer/helper/internal/protocol"
)

// Disk model of one build, from the engine's layout (cmd/purebuild) and a
// measured run. The peak is while the ISO is written: the work dir still
// holds the EROFS live root (S) and the compressed layers (C) that become
// the ISO's offline install source, and the ISO itself is S + C. So
//
//	ISO       ≈ compressed × IsoRatio
//	work peak ≈ ISO + slackWork   (efi.img, initrd, trimmed tree leftovers)
//	out       ≈ ISO + slackOut
//
// and both add up when the work dir and the ISO share a disk (the usual
// case): need ≈ 2 × compressed × IsoRatio + 1.25 GiB.
//
// Measured 2026-11-29, flounder:xfce:linux/amd64 (compressed 1,123,773,934
// bytes): live root 5.94 GB, ISO 7.234 GB (6.4 × compressed), peak work dir +
// ISO 14.52 GB (12.9 × compressed). A UX test saw an XFCE image of 1.12 GB
// make an 8.8 GB ISO (7.9 ×). IsoRatio 8 covers both; for flounder:xfce the
// model asks for 19.3 GB where the peak was 14.5 GB.
//
// Downloads kept from a failed try (the regcache directory) already sit on
// the disk and become part of the work dir, so they are subtracted.
const (
	// IsoRatio is ISO size / compressed image size.
	IsoRatio = 8.0
	// UnknownCompressed is assumed when a request's size is not in the catalog.
	UnknownCompressed = int64(2500) << 20
	slackWork         = int64(1) << 30
	slackOut          = int64(256) << 20
)

// Requirement returns the bytes needed in the work dir and for the ISO.
func Requirement(compressed int64) (work, out int64) {
	if compressed <= 0 {
		compressed = UnknownCompressed
	}
	iso := int64(float64(compressed) * IsoRatio)
	return iso + slackWork, iso + slackOut
}

// SpaceCheck is the free-space preflight Build runs; tests of callers that
// use a fake engine replace it so they do not depend on the host's disk.
var SpaceCheck = CheckSpace

// CheckSpace fails with a `storage` error when the work and output
// locations cannot hold the build. cached is the bytes of downloads kept in
// the work dir from an earlier try.
func CheckSpace(workDir, outDir string, compressed, cached int64) error {
	work, out := Requirement(compressed)
	work = max(work-cached, 0)
	check := func(dir string, need int64) error {
		free, err := freeBytes(dir)
		if err != nil {
			return nil // unknown: let the build try rather than refuse
		}
		if free >= uint64(need) {
			return nil
		}
		if abs, err := filepath.Abs(dir); err == nil {
			dir = abs
		}
		return &protocol.Error{
			Kind: protocol.KindStorage,
			Message: fmt.Sprintf("This needs about %d GB free in %s; there is %d GB. Free up some space and try again.",
				int64(math.Ceil(float64(need)/1e9)), dir, int64(math.Floor(float64(free)/1e9))),
			Extra: map[string]any{"requiredBytes": need, "availableBytes": free, "path": dir},
		}
	}
	if sameVolume(workDir, outDir) {
		return check(workDir, work+out)
	}
	if err := check(workDir, work); err != nil {
		return err
	}
	return check(outDir, out)
}
