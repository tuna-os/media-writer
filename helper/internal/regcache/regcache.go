// Package regcache is the engine's download cache: a registry front on
// 127.0.0.1 that the engine (tacklebox purebuild) is pointed at with
// --registry. It keeps every blob it fetches in a directory, verified by
// digest, so a build that fails or is cancelled resumes on the next try
// instead of downloading the whole image again.
//
// The engine re-verifies every byte it reads (its client checks each blob's
// digest), so the cache is a transport and never a trust anchor.
//
//	GET /token                          → a placeholder token (the engine asks)
//	GET /v2/<repo>/manifests/<ref>      → upstream, never cached (tags move)
//	GET /v2/<repo>/blobs/sha256:<hex>   → <dir>/sha256_<hex> when complete;
//	                                      else upstream, resumed from
//	                                      <dir>/sha256_<hex>.partial and
//	                                      written there as it streams
package regcache

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/tuna-os/media-writer/helper/internal/registry"
)

// PartialSuffix marks a blob that is not complete yet.
const PartialSuffix = ".partial"

var digestRE = regexp.MustCompile(`^sha256:([0-9a-f]{64})$`)

// Cache serves the engine from Dir and Upstream.
type Cache struct {
	Dir      string
	Upstream *registry.Client
	// Logf receives one line per notable event (resume, cache hit summary).
	Logf func(format string, a ...any)

	mu          sync.Mutex
	busy        map[string]bool
	served      map[string]*atomic.Int64
	layerTotals map[string]int64
	hits        atomic.Int64
}

// New returns a cache in dir that fetches from upstream.
func New(dir string, upstream *registry.Client) *Cache {
	return &Cache{Dir: dir, Upstream: upstream, Logf: func(string, ...any) {}}
}

// Start serves on a random 127.0.0.1 port. The returned URL is the engine's
// --registry; stop shuts the server down.
func (c *Cache) Start() (url string, stop func(), err error) {
	if err := os.MkdirAll(c.Dir, 0o755); err != nil {
		return "", nil, err
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return "", nil, err
	}
	srv := &http.Server{Handler: c, ReadHeaderTimeout: 30 * time.Second}
	go func() { _ = srv.Serve(ln) }()
	return "http://" + ln.Addr().String(), func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = srv.Shutdown(ctx)
		_ = srv.Close()
	}, nil
}

// Served is the number of blob bytes handed to the engine for repo so far
// (cache hits included).
func (c *Cache) Served(repo string) int64 {
	return c.counter(repo).Load()
}

// HitBytes is the number of blob bytes served from the cache.
func (c *Cache) HitBytes() int64 { return c.hits.Load() }

// LayerTotal is the summed layer size of the last platform manifest the
// engine fetched for repo (0 = none yet).
func (c *Cache) LayerTotal(repo string) int64 {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.layerTotals[repo]
}

func (c *Cache) counter(repo string) *atomic.Int64 {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.served == nil {
		c.served = map[string]*atomic.Int64{}
	}
	n := c.served[repo]
	if n == nil {
		n = &atomic.Int64{}
		c.served[repo] = n
	}
	return n
}

// Size is the disk space the cache directory holds (complete and partial).
func Size(dir string) int64 {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return 0
	}
	var n int64
	for _, e := range entries {
		if info, err := e.Info(); err == nil && info.Mode().IsRegular() {
			n += info.Size()
		}
	}
	return n
}

// Dedupe replaces each complete cached blob that has a same-named,
// same-sized file in dir (the engine's layerblobs/, its own verified copy)
// with a hard link to that file, so the two copies share their disk space.
// The engine never rewrites a layerblobs file after its unpack, and the
// link outlives the engine's copy when the engine workdir is removed.
// It returns the bytes freed.
func Dedupe(cacheDir, dir string) int64 {
	entries, err := os.ReadDir(cacheDir)
	if err != nil {
		return 0
	}
	var freed int64
	for _, e := range entries {
		name := e.Name()
		if strings.HasSuffix(name, PartialSuffix) || !strings.HasPrefix(name, "sha256_") {
			continue
		}
		cached := filepath.Join(cacheDir, name)
		other := filepath.Join(dir, name)
		ci, err1 := os.Stat(cached)
		oi, err2 := os.Stat(other)
		if err1 != nil || err2 != nil || !oi.Mode().IsRegular() || ci.Size() != oi.Size() || os.SameFile(ci, oi) {
			continue
		}
		tmp := cached + ".link"
		_ = os.Remove(tmp)
		if os.Link(other, tmp) != nil {
			continue
		}
		if os.Rename(tmp, cached) != nil {
			_ = os.Remove(tmp)
			continue
		}
		freed += ci.Size()
	}
	return freed
}

func (c *Cache) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.Error(w, "read-only", http.StatusMethodNotAllowed)
		return
	}
	switch {
	case r.URL.Path == "/token":
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"token":"local"}`))
		return
	case r.URL.Path == "/v2/" || r.URL.Path == "/v2":
		_, _ = w.Write([]byte("{}"))
		return
	}
	rest, ok := strings.CutPrefix(r.URL.Path, "/v2/")
	if !ok {
		http.NotFound(w, r)
		return
	}
	if i := strings.LastIndex(rest, "/manifests/"); i > 0 {
		c.manifest(w, r, rest[:i], rest[i+len("/manifests/"):])
		return
	}
	if i := strings.LastIndex(rest, "/blobs/"); i > 0 {
		c.blob(w, r, rest[:i], rest[i+len("/blobs/"):])
		return
	}
	http.NotFound(w, r)
}

func upstreamStatus(w http.ResponseWriter, err error) {
	var se *registry.StatusError
	if errors.As(err, &se) {
		http.Error(w, err.Error(), se.Status)
		return
	}
	http.Error(w, err.Error(), http.StatusBadGateway)
}

func (c *Cache) manifest(w http.ResponseWriter, r *http.Request, repo, ref string) {
	h := http.Header{"Accept": {registry.AcceptManifest}}
	if a := r.Header.Get("Accept"); a != "" {
		h.Set("Accept", a)
	}
	resp, err := c.Upstream.Get(r.Context(), repo, "manifests/"+ref, h)
	if err != nil {
		upstreamStatus(w, err)
		return
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	var m registry.Manifest
	if json.Unmarshal(body, &m) == nil && len(m.Layers) > 0 {
		var total int64
		for _, l := range m.Layers {
			total += l.Size
		}
		c.mu.Lock()
		if c.layerTotals == nil {
			c.layerTotals = map[string]int64{}
		}
		c.layerTotals[repo] = total
		c.mu.Unlock()
	}
	for _, k := range []string{"Content-Type", "Docker-Content-Digest"} {
		if v := resp.Header.Get(k); v != "" {
			w.Header().Set(k, v)
		}
	}
	w.Header().Set("Content-Length", strconv.Itoa(len(body)))
	_, _ = w.Write(body)
}

// rangeStart parses the engine's resume header "bytes=N-".
func rangeStart(h string) (int64, bool) {
	if h == "" {
		return 0, true
	}
	s, ok := strings.CutPrefix(h, "bytes=")
	if !ok || !strings.HasSuffix(s, "-") {
		return 0, false
	}
	n, err := strconv.ParseInt(strings.TrimSuffix(s, "-"), 10, 64)
	return n, err == nil && n >= 0
}

// countingWriter counts bytes delivered to the engine.
type countingWriter struct {
	http.ResponseWriter
	n *atomic.Int64
}

func (cw countingWriter) Write(p []byte) (int, error) {
	n, err := cw.ResponseWriter.Write(p)
	cw.n.Add(int64(n))
	return n, err
}

func (c *Cache) blob(w http.ResponseWriter, r *http.Request, repo, digest string) {
	m := digestRE.FindStringSubmatch(digest)
	if m == nil {
		http.Error(w, "unsupported digest", http.StatusBadRequest)
		return
	}
	offset, ok := rangeStart(r.Header.Get("Range"))
	if !ok {
		http.Error(w, "unsupported range", http.StatusRequestedRangeNotSatisfiable)
		return
	}
	out := countingWriter{w, c.counter(repo)}
	complete := filepath.Join(c.Dir, "sha256_"+m[1])
	if f, err := os.Open(complete); err == nil {
		defer f.Close()
		hit := countingWriter{out, &c.hits}
		hit.Header().Set("Content-Type", "application/octet-stream")
		http.ServeContent(hit, r, "", time.Time{}, f)
		return
	}
	if !c.claim(digest) {
		// Another request is filling this blob (the engine reopened a
		// stalled stream): pass this one straight through.
		c.passthrough(out, r, repo, digest)
		return
	}
	defer c.release(digest)
	c.fill(out, r, repo, digest, complete, offset)
}

func (c *Cache) claim(digest string) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.busy == nil {
		c.busy = map[string]bool{}
	}
	if c.busy[digest] {
		return false
	}
	c.busy[digest] = true
	return true
}

func (c *Cache) release(digest string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	delete(c.busy, digest)
}

func (c *Cache) passthrough(w http.ResponseWriter, r *http.Request, repo, digest string) {
	h := http.Header{}
	if rg := r.Header.Get("Range"); rg != "" {
		h.Set("Range", rg)
	}
	resp, err := c.Upstream.Get(r.Context(), repo, "blobs/"+digest, h)
	if err != nil {
		upstreamStatus(w, err)
		return
	}
	defer resp.Body.Close()
	for _, k := range []string{"Content-Type", "Content-Length", "Content-Range"} {
		if v := resp.Header.Get(k); v != "" {
			w.Header().Set(k, v)
		}
	}
	w.WriteHeader(resp.StatusCode)
	_, _ = io.Copy(w, resp.Body)
}

// totalSize is the blob size an upstream answer states (-1 = unknown).
func totalSize(resp *http.Response) int64 {
	if resp.StatusCode == http.StatusPartialContent {
		cr := resp.Header.Get("Content-Range")
		if i := strings.LastIndex(cr, "/"); i >= 0 {
			if n, err := strconv.ParseInt(cr[i+1:], 10, 64); err == nil {
				return n
			}
		}
		return -1
	}
	return resp.ContentLength
}

// fill streams the blob to the engine from offset, resuming the upstream
// download from what <complete>.partial already holds and appending to it.
// The finished file is renamed to <complete> only when its digest matches.
func (c *Cache) fill(w http.ResponseWriter, r *http.Request, repo, digest, complete string, offset int64) {
	partial := complete + PartialSuffix
	have := int64(0)
	if st, err := os.Stat(partial); err == nil {
		have = st.Size()
	}
	if offset > have {
		c.passthrough(w, r, repo, digest)
		return
	}
	h := http.Header{}
	if have > 0 {
		h.Set("Range", fmt.Sprintf("bytes=%d-", have))
	}
	resp, err := c.Upstream.Get(r.Context(), repo, "blobs/"+digest, h)
	var se *registry.StatusError
	if err != nil && have > 0 && errors.As(err, &se) && se.Status == http.StatusRequestedRangeNotSatisfiable {
		// The partial file already holds every byte (the try ended before
		// it was checked) or more: fetch the blob again from the start.
		have = 0
		if offset > 0 {
			c.passthrough(w, r, repo, digest)
			return
		}
		resp, err = c.Upstream.Get(r.Context(), repo, "blobs/"+digest, http.Header{})
	}
	if err != nil {
		upstreamStatus(w, err)
		return
	}
	defer resp.Body.Close()
	if have > 0 && resp.StatusCode != http.StatusPartialContent {
		have = 0 // the registry ignored Range: start over
		if offset > 0 {
			c.passthrough(w, r, repo, digest)
			return
		}
	}
	size := totalSize(resp)
	f, err := os.OpenFile(partial, os.O_RDWR|os.O_CREATE, 0o644)
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	defer f.Close()
	if err := f.Truncate(have); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	if have > 0 {
		c.Logf("resuming %s from byte %d", digest, have)
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	if size >= 0 {
		w.Header().Set("Content-Length", strconv.FormatInt(size-offset, 10))
	}
	if offset > 0 {
		end := "*"
		if size >= 0 {
			end = strconv.FormatInt(size, 10)
		}
		w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%s", offset, max(size-1, offset), end))
		w.WriteHeader(http.StatusPartialContent)
	} else {
		w.WriteHeader(http.StatusOK)
	}
	sum := sha256.New()
	// The bytes already on disk: hash all of them, send those past offset.
	if have > 0 {
		if _, err := f.Seek(0, io.SeekStart); err != nil {
			return
		}
		if _, err := io.Copy(sum, io.LimitReader(f, offset)); err != nil {
			return
		}
		if _, err := io.Copy(io.MultiWriter(sum, w), io.LimitReader(f, have-offset)); err != nil {
			return
		}
	}
	if _, err := f.Seek(have, io.SeekStart); err != nil {
		return
	}
	n, tail, err := copyThrough(f, sum, w, resp.Body)
	if err != nil {
		return // keep the partial for the next try
	}
	if got := have + n; size >= 0 && got != size {
		_, _ = w.Write(tail)
		return
	}
	if "sha256:"+hex.EncodeToString(sum.Sum(nil)) != digest {
		// The engine never gets the last bytes, so it sees a short read
		// rather than a complete wrong blob.
		_ = f.Close()
		_ = os.Remove(partial)
		c.Logf("discarded %s: content does not match its digest", digest)
		return
	}
	if err := f.Close(); err == nil {
		_ = os.Rename(partial, complete)
	}
	_, _ = w.Write(tail)
}

// copyThrough writes each upstream chunk to the cache file first, then to
// the engine, so the file always holds at least what the engine received.
// The last chunk is not sent: it is returned, so the caller can check and
// keep the complete file before the engine sees the end of the blob (and
// before a request that follows it can find the blob missing).
func copyThrough(f *os.File, sum hash.Hash, w io.Writer, body io.Reader) (n int64, tail []byte, err error) {
	bufs := [2][]byte{make([]byte, 1<<20), make([]byte, 1<<20)}
	var pending []byte
	for i := 0; ; {
		k, rerr := body.Read(bufs[i])
		if k > 0 {
			if _, err := f.Write(bufs[i][:k]); err != nil {
				return n, nil, err
			}
			sum.Write(bufs[i][:k])
			n += int64(k)
			if _, err := w.Write(pending); err != nil {
				return n, nil, err
			}
			pending = bufs[i][:k]
			i ^= 1
		}
		if rerr == io.EOF {
			return n, pending, nil
		}
		if rerr != nil {
			return n, nil, rerr
		}
	}
}
