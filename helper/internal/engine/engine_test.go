package engine

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tuna-os/media-writer/helper/internal/protocol"
)

// TestMain doubles as a fake engine: with FAKE_ENGINE set, the test binary
// behaves like cmd/purebuild — same flags, same console output, same
// workdir files — so Build is exercised end to end without a registry.
func TestMain(m *testing.M) {
	if os.Getenv("FAKE_WRITE_MEDIUM") != "" {
		os.Exit(fakeWriteMedium())
	}
	if mode := os.Getenv("FAKE_ENGINE"); mode != "" {
		os.Exit(fakeEngine(mode))
	}
	os.Exit(m.Run())
}

func fakeEngine(mode string) int {
	fs := flag.NewFlagSet("purebuild", flag.ContinueOnError)
	req := fs.String("request", "", "")
	out := fs.String("out", "", "")
	work := fs.String("workdir", "", "")
	reg := fs.String("registry", "", "")
	if err := fs.Parse(os.Args[1:]); err != nil {
		return 2
	}
	if _, err := os.ReadFile(*req); err != nil {
		return 3
	}
	logf := func(format string, a ...any) {
		fmt.Fprintf(os.Stderr, time.Now().Format("2006/01/02 15:04:05 ")+format+"\n", a...)
	}
	_ = os.MkdirAll(filepath.Join(*work, "layerblobs"), 0o755)
	_ = os.MkdirAll(filepath.Join(*work, "blobs"), 0o755)
	logf(">>> resolving tuna-os/flounder:xfce (platform linux/amd64)")
	if mode == "network" {
		logf(`fetch manifest: Get "https://ghcr.io/v2/": dial tcp: lookup ghcr.io: no such host`)
		return 1
	}
	// fetch-*: pull the FAKE_BLOBS digests through --registry like the
	// engine (manifest, then each layer, retained under layerblobs/).
	if strings.HasPrefix(mode, "fetch") {
		if *reg == "" {
			return 5
		}
		get := func(path string) ([]byte, error) {
			resp, err := http.Get(*reg + "/v2/tuna-os/flounder/" + path)
			if err != nil {
				return nil, err
			}
			defer resp.Body.Close()
			if resp.StatusCode != 200 {
				return nil, fmt.Errorf("GET %s: HTTP %d", path, resp.StatusCode)
			}
			return io.ReadAll(resp.Body)
		}
		if _, err := get("manifests/xfce"); err != nil {
			logf("%v", err)
			return 1
		}
		logf(">>> unpacking 3 layers")
		for _, d := range strings.Split(os.Getenv("FAKE_BLOBS"), ",") {
			b, err := get("blobs/" + d)
			if err != nil {
				logf("%v", err)
				return 1
			}
			_ = os.WriteFile(filepath.Join(*work, "layerblobs", strings.Replace(d, ":", "_", 1)), b, 0o644)
		}
		if mode == "fetch-fail" {
			logf("write /w/blobs/x: no space left on device")
			return 1
		}
	} else {
		logf(">>> unpacking 3 layers")
	}
	for i := range 3 {
		_ = os.WriteFile(filepath.Join(*work, "layerblobs", fmt.Sprint("sha256_", i)), make([]byte, 1000), 0o644)
		_ = os.WriteFile(filepath.Join(*work, "blobs", fmt.Sprint(i)), make([]byte, 3000), 0o644)
		fmt.Printf("\r    layer %d/3", i+1)
		if mode == "hang" {
			time.Sleep(time.Hour)
		}
	}
	fmt.Println()
	fmt.Printf("\r    overlay layer 1/1")
	fmt.Println()
	logf(">>> live overlay grafted")
	logf(">>> WARNING: image preinstall.d asks for 1 flatpak(s) the live rootfs lacks: app/x//stable")
	logf(">>> authoring EROFS live root flounder-xfce.rootfs.sfs")
	_ = os.WriteFile(filepath.Join(*work, "flounder-xfce.rootfs.sfs"), make([]byte, 9000), 0o644)
	logf(">>> authoring ESP")
	_ = os.WriteFile(filepath.Join(*work, "efi.img"), make([]byte, 100), 0o644)
	logf(">>> authoring ISO")
	if err := os.WriteFile(*out, []byte("CD001 fake iso"), 0o644); err != nil {
		return 4
	}
	logf(">>> done: %s (0.0 GB)", *out)
	return 0
}

type capture struct{ bytes.Buffer }

func (c *capture) events(t *testing.T) []map[string]any {
	var out []map[string]any
	for _, l := range strings.Split(strings.TrimSpace(c.String()), "\n") {
		var m map[string]any
		if err := json.Unmarshal([]byte(l), &m); err != nil {
			t.Fatalf("event %q: %v", l, err)
		}
		out = append(out, m)
	}
	return out
}

func runFake(t *testing.T, mode string, ctx context.Context) (Result, error, []map[string]any, string, string) {
	t.Helper()
	t.Setenv("FAKE_ENGINE", mode)
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	parent := filepath.Join(dir, "work")
	out := filepath.Join(dir, "out", "tunaos.iso")
	_ = os.MkdirAll(filepath.Dir(out), 0o755)
	var ev capture
	var stderr bytes.Buffer
	res, err := Build(ctx, Options{Engine: exe, Request: []byte(`{"schemaVersion":1}`), Out: out, WorkParent: parent,
		CompressedSize: 3000, Emitter: protocol.NewEmitter(&ev), Stderr: &stderr})
	return res, err, ev.events(t), parent, out
}

func TestBuildSuccess(t *testing.T) {
	res, err, evs, parent, out := runFake(t, "ok", context.Background())
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256([]byte("CD001 fake iso"))
	if res.Path != out || res.Bytes != 14 || res.SHA256 != hex.EncodeToString(sum[:]) {
		t.Fatalf("result %+v", res)
	}
	if _, err := os.Stat(out + ".partial"); !os.IsNotExist(err) {
		t.Fatal("partial file left behind")
	}
	if left, _ := os.ReadDir(parent); len(left) != 0 {
		t.Fatalf("workdir not cleaned: %v", left)
	}
	var order []string
	warned := false
	for _, e := range evs {
		if e["event"] == "progress" {
			if p := e["phase"].(string); len(order) == 0 || order[len(order)-1] != p {
				order = append(order, p)
			}
			if e["phase"] == "download" && e["unit"] == "bytes" && e["total"].(float64) != 3000 {
				t.Fatalf("download total %v", e)
			}
		}
		warned = warned || (e["event"] == "log" && e["level"] == "warn" && strings.Contains(e["message"].(string), "preinstall.d"))
	}
	if got := strings.Join(order, ","); got != "download,unpack,overlay,erofs,esp,iso" {
		t.Errorf("phases %s, want each once in protocol order", got)
	}
	if !warned {
		t.Error("engine WARNING not forwarded as a warn log")
	}
}

func TestBuildNetworkFailure(t *testing.T) {
	_, err, _, parent, out := runFake(t, "network", context.Background())
	var pe *protocol.Error
	if !errors.As(err, &pe) || pe.Kind != protocol.KindNetwork || !strings.Contains(pe.Error(), "no such host") {
		t.Fatalf("got %v", err)
	}
	if _, err := os.Stat(out); !os.IsNotExist(err) {
		t.Fatal("output exists after failure")
	}
	if left, _ := os.ReadDir(parent); len(left) != 0 {
		t.Fatalf("workdir not cleaned: %v", left)
	}
}

func TestBuildCancel(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	time.AfterFunc(1500*time.Millisecond, cancel)
	start := time.Now()
	_, err, _, parent, out := runFake(t, "hang", ctx)
	if protocol.ExitCode(err) != protocol.ExitCancelled {
		t.Fatalf("got %v", err)
	}
	if time.Since(start) > 20*time.Second {
		t.Fatal("cancel did not stop the engine promptly")
	}
	if _, err := os.Stat(out + ".partial"); !os.IsNotExist(err) {
		t.Fatal("partial file left behind")
	}
	if left, _ := os.ReadDir(parent); len(left) != 0 {
		t.Fatalf("workdir not cleaned: %v", left)
	}
}

func TestBuildRefusesWithoutSpace(t *testing.T) {
	dir := t.TempDir()
	_, err := Build(context.Background(), Options{Engine: "unused", Request: []byte("{}"), Out: filepath.Join(dir, "x.iso"),
		WorkParent: dir, CompressedSize: 1 << 55, Emitter: protocol.NewEmitter(&bytes.Buffer{})})
	var pe *protocol.Error
	if !errors.As(err, &pe) || pe.Kind != protocol.KindStorage || pe.Extra["requiredBytes"] == nil || pe.Extra["availableBytes"] == nil ||
		pe.Extra["path"] != dir || !strings.Contains(pe.Message, "GB free in "+dir+"; there is ") {
		t.Fatalf("got %v (extra %v)", err, pe.Extra)
	}
}

// registryFake serves one manifest and its blobs, counting blob requests.
type registryFake struct {
	mu    sync.Mutex
	blobs map[string][]byte
	hits  int
}

func (f *registryFake) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	switch {
	case r.URL.Path == "/token":
		_, _ = w.Write([]byte(`{"token":"t"}`))
	case strings.HasSuffix(r.URL.Path, "/manifests/xfce"):
		_, _ = w.Write([]byte(`{"config":{"digest":"sha256:c","size":1},"layers":[{"digest":"sha256:a","size":3000}]}`))
	default:
		f.mu.Lock()
		f.hits++
		b, ok := f.blobs[r.URL.Path[strings.LastIndex(r.URL.Path, "/")+1:]]
		f.mu.Unlock()
		if !ok {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write(b)
	}
}

func (f *registryFake) blobHits() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.hits
}

func TestBuildKeepsDownloadsAcrossAFailedTry(t *testing.T) {
	reg := &registryFake{blobs: map[string][]byte{}}
	var digests []string
	for _, s := range []string{"first layer", "second layer"} {
		b := bytes.Repeat([]byte(s), 100)
		sum := sha256.Sum256(b)
		d := "sha256:" + hex.EncodeToString(sum[:])
		reg.blobs[d] = b
		digests = append(digests, d)
	}
	srv := httptest.NewServer(reg)
	defer srv.Close()
	t.Setenv("FAKE_BLOBS", strings.Join(digests, ","))
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	parent := filepath.Join(dir, "work")
	out := filepath.Join(dir, "tunaos.iso")
	request := []byte(`{"schemaVersion":1,"image":"ghcr.io/tuna-os/flounder:xfce","registry":"` + srv.URL + `","target":{"platform":"linux/amd64"}}`)
	try := func(mode string, clean bool) ([]map[string]any, error) {
		t.Setenv("FAKE_ENGINE", mode)
		var ev capture
		_, err := Build(context.Background(), Options{Engine: exe, Request: request, Out: out, WorkParent: parent, Clean: clean,
			CompressedSize: 3000, Emitter: protocol.NewEmitter(&ev), Stderr: io.Discard})
		return ev.events(t), err
	}
	key, _, _ := identity(request)
	cache := filepath.Join(parent, "build-"+key, "cache")

	evs, err := try("fetch-fail", false)
	if protocol.ExitCode(err) != protocol.ExitFailure || reg.blobHits() != 2 {
		t.Fatalf("first try: %v, %d blob requests", err, reg.blobHits())
	}
	if entries, _ := os.ReadDir(cache); len(entries) != 2 {
		t.Fatalf("cache after a failed try: %v", entries)
	}
	if _, err := os.Stat(filepath.Join(parent, "build-"+key, "engine")); !os.IsNotExist(err) {
		t.Fatal("engine scratch kept after a failed try")
	}
	if !hasLog(evs, "Kept ") {
		t.Fatalf("no kept-files log: %v", evs)
	}
	// A stale directory of another target is removed.
	stale := filepath.Join(parent, "build-0123abcd")
	_ = os.MkdirAll(stale, 0o755)

	evs, err = try("fetch-ok", false)
	if err != nil || reg.blobHits() != 2 {
		t.Fatalf("retry: %v, %d blob requests (want the 2 of the first try)", err, reg.blobHits())
	}
	if !hasLog(evs, "earlier try") {
		t.Fatalf("no resume log: %v", evs)
	}
	if left, _ := os.ReadDir(parent); len(left) != 0 {
		t.Fatalf("work dir not cleaned after success: %v", left)
	}

	// --clean throws kept downloads away.
	if _, err := try("fetch-fail", false); err == nil || reg.blobHits() != 4 {
		t.Fatalf("third try: %v, %d", err, reg.blobHits())
	}
	if _, err := try("fetch-fail", true); err == nil || reg.blobHits() != 6 {
		t.Fatalf("clean try: %v, %d blob requests (want 6)", err, reg.blobHits())
	}
}

func hasLog(evs []map[string]any, sub string) bool {
	for _, e := range evs {
		if e["event"] == "log" && strings.Contains(e["message"].(string), sub) {
			return true
		}
	}
	return false
}

func TestTrackerLines(t *testing.T) {
	var ev capture
	tr := newTracker(protocol.NewEmitter(&ev), "/w", "/o.partial", 0)
	tr.dirSize = func(string) int64 { return 0 }
	tr.fileSize = func(string) int64 { return 0 }
	for _, l := range []string{
		"2026/11/10 10:00:00 >>> resolving tuna-os/a:b (platform linux/amd64)",
		"2026/11/10 10:00:00 >>> unpacking 12 layers",
		"    layer 3/12",
		"    layer 3/12",
		"tbox: layer stalled at byte 5 (timeout); resuming, 3 attempt(s) left",
		"2026/11/10 10:09:00 fetch blob: unexpected EOF",
	} {
		tr.line(l)
	}
	evs := ev.events(t)
	want := []string{
		`{"current":0,"event":"progress","message":"Contacting the image server","phase":"download","total":0,"unit":"steps"}`,
		`{"current":0,"event":"progress","message":"Unpacking","phase":"unpack","total":12,"unit":"layers"}`,
		`{"current":3,"event":"progress","message":"Unpacking (part 3 of 12)","phase":"unpack","total":12,"unit":"layers"}`,
		`{"event":"log","level":"warn","message":"The download stalled and is being resumed."}`,
	}
	if len(evs) != len(want) {
		t.Fatalf("events %v", evs)
	}
	for i, e := range evs {
		b, _ := json.Marshal(e)
		if string(b) != want[i] {
			t.Errorf("event %d = %s, want %s", i, b, want[i])
		}
	}
	if tr.lastError() != "fetch blob: unexpected EOF" {
		t.Fatalf("lastError %q", tr.lastError())
	}
}

// With the download cache, bytes drive `download` until the image is in,
// then layers drive `unpack`; overlay layers count from the first delta.
func TestTrackerPhasesWithCache(t *testing.T) {
	var ev capture
	tr := newTracker(protocol.NewEmitter(&ev), "/w", "/o.partial", 999)
	tr.dirSize = func(string) int64 { return 50 }
	tr.fileSize = func(string) int64 { return 0 }
	var served int64
	tr.served = func() int64 { return served }
	tr.layerTotal = func() int64 { return 1000 }
	erofsHook := false
	tr.onErofs = func() { erofsHook = true }
	step := func(s int64, lines ...string) {
		served = s
		for _, l := range lines {
			tr.line(l)
		}
		if len(lines) == 0 {
			tr.tick()
		}
	}
	step(0, "2026/11/10 10:00:00 >>> unpacking 3 layers")
	step(500, "    layer 1/3")
	step(1000)
	step(1000, "    layer 2/3")
	step(1000, "    overlay layer 66/68", "    overlay layer 67/68")
	step(1000, "2026/11/10 10:00:00 >>> live overlay grafted", "2026/11/10 10:00:00 >>> kernel 6.1")
	step(1000, "2026/11/10 10:00:00 >>> authoring EROFS live root x.rootfs.sfs")
	var got []string
	for _, e := range ev.events(t) {
		got = append(got, fmt.Sprintf("%s %v/%v %s", e["phase"], e["current"], e["total"], e["message"]))
	}
	want := []string{
		"download 0/1000 Downloading",
		"download 500/1000 Downloading (part 1 of 3)",
		"download 1000/1000 Downloading (part 1 of 3)",
		"unpack 1/3 Unpacking (part 1 of 3)",
		"unpack 2/3 Unpacking (part 2 of 3)",
		"unpack 3/3 Unpacking",
		"overlay 1/3 Adding the live session settings",
		"overlay 2/3 Adding the live session settings",
		"overlay 0/0 Preparing the live system",
		"erofs 0/50 Building the system image",
	}
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("got\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
	if !erofsHook {
		t.Fatal("onErofs not called")
	}
}

// The engine's counters (stdout) and steps (stderr) are read concurrently,
// so either stream can be consumed first; the phases stay in order.
func TestTrackerOrderSurvivesStreamInterleaving(t *testing.T) {
	stdout := []string{"    layer 1/2", "    layer 2/2", "    overlay layer 3/3"}
	stderr := []string{
		"2026/11/10 10:00:00 >>> resolving tuna-os/a:b (platform linux/amd64)",
		"2026/11/10 10:00:00 >>> unpacking 2 layers",
		"2026/11/10 10:00:00 >>> live overlay grafted",
		"2026/11/10 10:00:00 >>> authoring EROFS live root x.rootfs.sfs",
		"2026/11/10 10:00:00 >>> authoring ESP",
		"2026/11/10 10:00:00 >>> authoring ISO",
	}
	for name, lines := range map[string][]string{
		"stdout first": append(append([]string{}, stdout...), stderr...),
		"stderr first": append(append([]string{}, stderr...), stdout...),
	} {
		var ev capture
		tr := newTracker(protocol.NewEmitter(&ev), "/w", "/o.partial", 0)
		tr.dirSize = func(string) int64 { return 0 }
		tr.fileSize = func(string) int64 { return 0 }
		for _, l := range lines {
			tr.line(l)
		}
		var order []string
		for _, e := range ev.events(t) {
			if p, _ := e["phase"].(string); p != "" && (len(order) == 0 || order[len(order)-1] != p) {
				order = append(order, p)
			}
		}
		got := strings.Join(order, ",")
		if got != "download,unpack,overlay,erofs,esp,iso" && got != "unpack,overlay,erofs,esp,iso" {
			t.Errorf("%s: phases %s", name, got)
		}
	}
}

func TestClassifyFailure(t *testing.T) {
	for text, want := range map[string]protocol.Kind{
		"write /w/blobs/x: no space left on device":                    protocol.KindStorage,
		`Get "https://ghcr.io/v2/": dial tcp 1.2.3.4:443: i/o timeout`: protocol.KindNetwork,
		"open /out.iso: permission denied":                             protocol.KindPermission,
		"build request configDigest mismatch: got a, want b":           protocol.KindEngine,
		"apply live overlay: live overlay base digest mismatch: overlay built against sha256:6751, selected base is sha256:5c80": protocol.KindImageMismatch,
		"no kernel found under /usr/lib/modules": protocol.KindEngine,
	} {
		if got, msg := ClassifyFailure(text); got != want || msg == "" {
			t.Errorf("%q -> %s", text, got)
		}
	}
}

func TestScanLinesSplitsCarriageReturns(t *testing.T) {
	var got []string
	scanLines(strings.NewReader("a\r    layer 1/2\r    layer 2/2\nb\n\n"), func(s string) { got = append(got, s) })
	if strings.Join(got, "|") != "a|    layer 1/2|    layer 2/2|b" {
		t.Fatalf("%q", got)
	}
}

func TestRequirement(t *testing.T) {
	w, o := Requirement(1 << 30)
	if w != 8<<30+1<<30 || o != 8<<30+256<<20 {
		t.Fatalf("work %d out %d", w, o)
	}
	if w2, _ := Requirement(0); w2 <= 0 {
		t.Fatal("unknown size must still require space")
	}
	// The website shows the same number: ceil((16 × compressed + 1.25 GiB) / 1e9).
	w, o = Requirement(1123773934) // flounder:xfce, measured peak 14.52 GB
	if gb := math.Ceil(float64(w+o) / 1e9); gb != 20 {
		t.Fatalf("flounder:xfce needs %v GB, want 20", gb)
	}
}
