package buildreq

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/tuna-os/media-writer/helper/internal/protocol"
	"github.com/tuna-os/media-writer/helper/internal/registry"
)

// Annotation keys a live-overlay publisher stamps on its platform manifest
// (tacklebox purefs.LiveOverlayActualBaseDigestAnnotation and the legacy
// LiveOverlayBaseDigestAnnotation).
const (
	OverlayActualBaseAnnotation = "org.tunaos.live-overlay.actual-base-digest"
	OverlayBaseAnnotation       = "org.tunaos.live-overlay.base-digest"
)

// OverlayRepo is where the per-variant live customize delta is published
// (tacklebox purefs.LiveOverlayRepo).
const OverlayRepo = "tuna-os/live-overlay"

// mismatchMessage is the image-mismatch text the GUIs show.
const mismatchMessage = "The live session files for this image do not fit any copy of the image on the server. Choose another image, or try again later."

// OverlayPin reports what PinLiveOverlay did.
type OverlayPin struct {
	// Overlay is the overlay platform manifest digest now pinned ("" = no
	// overlay is published for this target; the request is unchanged).
	Overlay string
	// Base is the base platform manifest digest the overlay was built on.
	Base string
	// From is the platformManifestDigest the request had before, when the
	// request was re-pinned to Base ("" = it already matched).
	From string
}

// overlayRef mirrors tacklebox purefs.LiveOverlayRef:
// tuna-os/yellowfin:kde -> tuna-os/live-overlay:yellowfin-kde.
func overlayRef(image string) (repo, tag, overlayTag string, ok bool) {
	img := strings.TrimPrefix(strings.TrimSpace(image), "ghcr.io/")
	if !strings.HasPrefix(img, "tuna-os/") {
		return "", "", "", false
	}
	i := strings.LastIndex(img, ":")
	if i < 0 || strings.Contains(img[i:], "/") {
		return "", "", "", false
	}
	repo, tag = img[:i], img[i+1:]
	name := strings.TrimPrefix(repo, "tuna-os/")
	if name == "" || tag == "" || strings.Contains(name, "/") {
		return "", "", "", false
	}
	return repo, tag, name + "-" + tag, true
}

// PinLiveOverlay checks, before anything is downloaded, that the live overlay
// the engine will graft fits the base the request builds, and pins the pair.
//
// It acts on curated requests whose platformManifestDigest is pinned and
// whose liveOverlayDigest is not. The engine would otherwise graft the
// overlay tag's current manifest, and refuse it after the whole download
// when that overlay was built on another base (`live overlay base digest
// mismatch`). Here the published overlay for the target platform is read
// first:
//
//   - no overlay published: the request is returned unchanged;
//   - built on the pinned base: liveOverlayDigest and liveOverlayBaseDigest
//     are pinned, so the engine fetches the overlay that was checked;
//   - built on another base: the request is re-pinned to the coherent pair
//     (platformManifestDigest = liveOverlayBaseDigest = the overlay's base,
//     configDigest = that base's config, liveOverlayDigest = the overlay).
//     indexDigest is cleared (the base may no longer be in any index) and so
//     is qualificationId (the qualified inputs are no longer the ones built).
//
// A base that cannot be fetched by digest, or an overlay without a usable
// base binding, is an `image-mismatch` error.
func PinLiveOverlay(ctx context.Context, c *registry.Client, doc []byte) ([]byte, OverlayPin, error) {
	var r Request
	if err := json.Unmarshal(doc, &r); err != nil {
		return nil, OverlayPin{}, err
	}
	ri := r.ResolvedInputs
	if r.CustomImage || r.Target == nil || ri == nil || ri.PlatformManifestDigest == "" || ri.LiveOverlayDigest != "" {
		return doc, OverlayPin{}, nil
	}
	repo, _, oTag, ok := overlayRef(r.Image)
	if !ok {
		return doc, OverlayPin{}, nil
	}
	netErr := func(err error) error {
		return protocol.Wrap(protocol.KindNetwork, err, "Could not check the image on the server. Check your internet connection and try again.")
	}
	mismatch := func(format string, a ...any) error {
		return protocol.Wrap(protocol.KindImageMismatch, fmt.Errorf(format, a...), mismatchMessage)
	}
	om, oDigest, err := c.ResolvePlatform(ctx, OverlayRepo, oTag, r.Target.Platform)
	if err != nil {
		if registry.IsNotFound(err) || errors.Is(err, registry.PlatformNotFound) {
			return doc, OverlayPin{}, nil // no overlay: the engine builds the plain base
		}
		return nil, OverlayPin{}, netErr(err)
	}
	actual := strings.TrimSpace(om.Annotations[OverlayActualBaseAnnotation])
	legacy := strings.TrimSpace(om.Annotations[OverlayBaseAnnotation])
	if actual != "" && legacy != "" && actual != legacy {
		return nil, OverlayPin{}, mismatch("live overlay %s:%s@%s names two bases: %s and %s", OverlayRepo, oTag, oDigest, actual, legacy)
	}
	base := actual
	if base == "" {
		base = legacy
	}
	if base == "" {
		return nil, OverlayPin{}, mismatch("live overlay %s:%s@%s has no base binding", OverlayRepo, oTag, oDigest)
	}
	pin := OverlayPin{Overlay: oDigest, Base: base}
	var m map[string]any
	if err := json.Unmarshal(doc, &m); err != nil {
		return nil, OverlayPin{}, err
	}
	rim, _ := m["resolvedInputs"].(map[string]any)
	if base != ri.PlatformManifestDigest {
		bm, _, err := c.Manifest(ctx, repo, base)
		if err != nil {
			if registry.IsNotFound(err) {
				return nil, OverlayPin{}, mismatch("live overlay %s:%s@%s was built on %s@%s, which the registry no longer has: %v", OverlayRepo, oTag, oDigest, repo, base, err)
			}
			if strings.Contains(err.Error(), "content digest") {
				return nil, OverlayPin{}, mismatch("%v", err)
			}
			return nil, OverlayPin{}, netErr(err)
		}
		if len(bm.Manifests) > 0 || bm.Config.Digest == "" {
			return nil, OverlayPin{}, mismatch("live overlay base %s@%s is not a platform manifest", repo, base)
		}
		pin.From = ri.PlatformManifestDigest
		rim["platformManifestDigest"] = base
		rim["configDigest"] = bm.Config.Digest
		rim["indexDigest"] = ""
		delete(m, "qualificationId")
	}
	rim["liveOverlayDigest"] = oDigest
	rim["liveOverlayBaseDigest"] = base
	out, err := json.Marshal(m)
	if err != nil {
		return nil, OverlayPin{}, err
	}
	return out, pin, nil
}
