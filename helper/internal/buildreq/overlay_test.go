package buildreq

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/tuna-os/media-writer/helper/internal/protocol"
	"github.com/tuna-os/media-writer/helper/internal/registry"
)

const (
	oldBase  = "sha256:5c8017aedd6e2336566f30000a67c61ce32a0085f46748c87995f518820440a7"
	cfgOld   = "sha256:1598aa2696328a0c6dc464778b26b7468a2cee39da2eb90b0b386d56f1860dec"
	indexOld = "sha256:63b84b323a96cac84a55425c6540e088c7fd0c8be4f4e1ed5642f456c04f09db"
)

// fakeRegistry serves manifests by "repo/ref" and counts requests.
type fakeRegistry struct {
	manifests map[string]string
	hits      int
}

func (f *fakeRegistry) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path == "/token" {
		_, _ = w.Write([]byte(`{"token":"t"}`))
		return
	}
	f.hits++
	key := strings.Replace(strings.TrimPrefix(r.URL.Path, "/v2/"), "/manifests/", "/", 1)
	body, ok := f.manifests[key]
	if !ok {
		http.Error(w, `{"errors":[{"code":"MANIFEST_UNKNOWN"}]}`, http.StatusNotFound)
		return
	}
	_, _ = w.Write([]byte(body))
}

// overlayFixture publishes yellowfin-xfce's overlay built on base, with the
// given annotations, and the base manifests in baseManifests.
func overlayFixture(t *testing.T, annotations map[string]string, baseManifests map[string]string) (*fakeRegistry, *registry.Client, string) {
	t.Helper()
	om, _ := json.Marshal(map[string]any{"config": map[string]any{"digest": "sha256:oc"}, "layers": []any{}, "annotations": annotations})
	omDigest := registry.Digest(om)
	idx, _ := json.Marshal(map[string]any{"manifests": []any{
		map[string]any{"digest": "sha256:" + strings.Repeat("a", 64), "platform": map[string]any{"architecture": "arm64"}},
		map[string]any{"digest": omDigest, "platform": map[string]any{"architecture": "amd64"}},
	}})
	f := &fakeRegistry{manifests: map[string]string{
		"tuna-os/live-overlay/yellowfin-xfce": string(idx),
		"tuna-os/live-overlay/" + omDigest:    string(om),
	}}
	for k, v := range baseManifests {
		f.manifests["tuna-os/yellowfin/"+k] = v
	}
	srv := httptest.NewServer(f)
	t.Cleanup(srv.Close)
	return f, registry.New(srv.URL), omDigest
}

func xfceRequest(t *testing.T, overlay string) []byte {
	t.Helper()
	r := Request{
		SchemaVersion: 1, Kind: "build-request", Image: "ghcr.io/tuna-os/yellowfin:xfce", Registry: DirectRegistry,
		Target:          &Target{Variant: "yellowfin", Flavor: "xfce", Platform: "linux/amd64"},
		ResolvedInputs:  &ResolvedInputs{PlatformManifestDigest: oldBase, IndexDigest: indexOld, ConfigDigest: cfgOld, LiveOverlayDigest: overlay},
		QualificationID: "sha256:" + strings.Repeat("9", 64),
		Options:         Options{Packages: []string{}, Flatpaks: []string{}, ExtraRun: []string{}},
	}
	b, err := json.Marshal(r)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func inputs(t *testing.T, doc []byte) (ResolvedInputs, string) {
	t.Helper()
	var r Request
	if err := json.Unmarshal(doc, &r); err != nil {
		t.Fatal(err)
	}
	return *r.ResolvedInputs, r.QualificationID
}

func TestPinLiveOverlayRepinsToTheOverlayBase(t *testing.T) {
	newBase := `{"config":{"digest":"sha256:newconfig","size":2},"layers":[{"digest":"sha256:l","size":1}]}`
	newDigest := registry.Digest([]byte(newBase))
	_, c, om := overlayFixture(t, map[string]string{OverlayBaseAnnotation: newDigest}, map[string]string{newDigest: newBase})
	doc, pin, err := PinLiveOverlay(context.Background(), c, xfceRequest(t, ""))
	if err != nil {
		t.Fatal(err)
	}
	if pin.From != oldBase || pin.Base != newDigest || pin.Overlay != om {
		t.Fatalf("pin %+v", pin)
	}
	ri, q := inputs(t, doc)
	want := ResolvedInputs{PlatformManifestDigest: newDigest, ConfigDigest: "sha256:newconfig", LiveOverlayDigest: om, LiveOverlayBaseDigest: newDigest}
	if ri != want || q != "" {
		t.Fatalf("resolvedInputs %+v qualificationId %q", ri, q)
	}
}

func TestPinLiveOverlayPinsAMatchingOverlay(t *testing.T) {
	_, c, om := overlayFixture(t, map[string]string{OverlayActualBaseAnnotation: oldBase, OverlayBaseAnnotation: oldBase}, nil)
	doc, pin, err := PinLiveOverlay(context.Background(), c, xfceRequest(t, ""))
	if err != nil || pin.From != "" || pin.Overlay != om {
		t.Fatalf("%+v %v", pin, err)
	}
	ri, q := inputs(t, doc)
	want := ResolvedInputs{PlatformManifestDigest: oldBase, IndexDigest: indexOld, ConfigDigest: cfgOld, LiveOverlayDigest: om, LiveOverlayBaseDigest: oldBase}
	if ri != want || q == "" {
		t.Fatalf("resolvedInputs %+v qualificationId %q", ri, q)
	}
}

func TestPinLiveOverlayRefusesAMissingBase(t *testing.T) {
	gone := "sha256:" + strings.Repeat("6", 64)
	_, c, _ := overlayFixture(t, map[string]string{OverlayBaseAnnotation: gone}, nil)
	_, _, err := PinLiveOverlay(context.Background(), c, xfceRequest(t, ""))
	var pe *protocol.Error
	if !errors.As(err, &pe) || pe.Kind != protocol.KindImageMismatch || !strings.Contains(pe.Error(), gone) {
		t.Fatalf("got %v", err)
	}
}

func TestPinLiveOverlayRefusesConflictingBindings(t *testing.T) {
	_, c, _ := overlayFixture(t, map[string]string{OverlayActualBaseAnnotation: oldBase, OverlayBaseAnnotation: "sha256:" + strings.Repeat("1", 64)}, nil)
	_, _, err := PinLiveOverlay(context.Background(), c, xfceRequest(t, ""))
	var pe *protocol.Error
	if !errors.As(err, &pe) || pe.Kind != protocol.KindImageMismatch {
		t.Fatalf("got %v", err)
	}
}

func TestPinLiveOverlayLeavesOtherRequestsAlone(t *testing.T) {
	f, c, _ := overlayFixture(t, map[string]string{OverlayBaseAnnotation: oldBase}, nil)
	pinned := xfceRequest(t, "sha256:"+strings.Repeat("2", 64))
	if doc, _, err := PinLiveOverlay(context.Background(), c, pinned); err != nil || string(doc) != string(pinned) || f.hits != 0 {
		t.Fatalf("pinned overlay: %v, %d registry hits", err, f.hits)
	}
	custom := []byte(`{"schemaVersion":1,"customImage":true,"image":"ghcr.io/someone/os:latest"}`)
	if doc, _, err := PinLiveOverlay(context.Background(), c, custom); err != nil || string(doc) != string(custom) {
		t.Fatalf("custom image: %v", err)
	}
	// No overlay published for this variant: build the plain base.
	var r Request
	_ = json.Unmarshal(xfceRequest(t, ""), &r)
	r.Image, r.Target.Variant = "ghcr.io/tuna-os/bonito:xfce", "bonito"
	doc, _ := json.Marshal(r)
	if got, pin, err := PinLiveOverlay(context.Background(), c, doc); err != nil || string(got) != string(doc) || pin.Overlay != "" {
		t.Fatalf("no overlay: %v %+v", err, pin)
	}
}
