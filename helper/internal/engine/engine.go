// Package engine runs the tacklebox ISO engine — tacklebox's own
// cmd/purebuild, built from the module version pinned in helper/go.mod
// and shipped beside the helper as tunaos-media-engine — on a BuildRequest v1,
// and turns its console output into protocol progress events.
//
// The engine's packages live under tacklebox/internal and cannot be imported
// from this module, so the helper drives the same entry point the website's
// documented fallback (`purebuild --request build-request.json`) uses.
package engine

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/tuna-os/media-writer/helper/internal/protocol"
	"github.com/tuna-os/media-writer/helper/internal/regcache"
	"github.com/tuna-os/media-writer/helper/internal/registry"
)

// BinaryName is the engine executable's name beside the helper.
const BinaryName = "tunaos-media-engine"

// EnvEngine overrides the engine location (tests, development).
const EnvEngine = "TUNAOS_MEDIA_ENGINE"

// Locate finds the engine: $TUNAOS_MEDIA_ENGINE, then next to the helper
// executable, then PATH.
func Locate() (string, error) {
	return locate(BinaryName, EnvEngine, "The image builder that comes with this app is missing. Please reinstall TunaOS Media Writer.")
}

// locate finds a shipped binary by env override, then beside the helper
// executable, then on PATH.
func locate(name, env, missing string) (string, error) {
	if p := os.Getenv(env); p != "" {
		return p, nil
	}
	if runtime.GOOS == "windows" {
		name += ".exe"
	}
	if exe, err := os.Executable(); err == nil {
		if resolved, err := filepath.EvalSymlinks(exe); err == nil {
			exe = resolved
		}
		p := filepath.Join(filepath.Dir(exe), name)
		if _, err := os.Stat(p); err == nil {
			return p, nil
		}
	}
	if p, err := exec.LookPath(name); err == nil {
		return p, nil
	}
	return "", &protocol.Error{Kind: protocol.KindEngine, Message: missing}
}

// Options configures one build.
type Options struct {
	Engine  string // engine executable
	Request []byte // BuildRequest v1 JSON handed to the engine
	Out     string // final ISO path
	// WorkParent is the directory the per-target work directory
	// (build-<key>) is made in ("" = the OS cache dir). See Build.
	WorkParent string
	// Clean removes downloads kept from an earlier failed try first.
	Clean bool
	// CompressedSize is the catalog's compressed image size (0 = unknown);
	// it sizes the free-space check and the download progress total.
	CompressedSize int64
	Emitter        *protocol.Emitter
	Stderr         io.Writer // engine console output is mirrored here
}

// Result is the `done` event payload.
type Result struct {
	Path   string `json:"path"`
	Bytes  int64  `json:"bytes"`
	SHA256 string `json:"sha256"`
}

// DefaultWorkParent is the per-user cache location for build scratch space.
func DefaultWorkParent() (string, error) {
	dir, err := os.UserCacheDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, "org.tunaos.MediaWriter"), nil
}

// workDirRE matches the work directories Build makes (build-<key>; older
// helpers made build-<random digits>), and nothing a user keeps there.
var workDirRE = regexp.MustCompile(`^build-[0-9a-f]+$`)

// identity reads what Build needs from the request: the work directory key
// (image, platform and pinned digest: one target), the registry and the
// image repository.
func identity(request []byte) (key, registryURL, repo string) {
	var r struct {
		Image    string `json:"image"`
		Registry string `json:"registry"`
		Target   *struct {
			Platform string `json:"platform"`
		} `json:"target"`
		ResolvedInputs *struct {
			PlatformManifestDigest string `json:"platformManifestDigest"`
		} `json:"resolvedInputs"`
	}
	_ = json.Unmarshal(request, &r)
	platform, pinned := "", ""
	if r.Target != nil {
		platform = r.Target.Platform
	}
	if r.ResolvedInputs != nil {
		pinned = r.ResolvedInputs.PlatformManifestDigest
	}
	sum := sha256.Sum256([]byte(r.Image + "\n" + platform + "\n" + pinned))
	img := strings.TrimSpace(r.Image)
	if first, rest, ok := strings.Cut(img, "/"); ok && strings.ContainsAny(first, ".:") {
		img = rest
	}
	if i := strings.LastIndex(img, ":"); i > strings.LastIndex(img, "/") {
		img = img[:i]
	}
	return hex.EncodeToString(sum[:8]), strings.TrimRight(r.Registry, "/"), img
}

// Build runs the engine and returns the finished ISO.
//
// Work happens in <parent>/build-<key>, one directory per target. Its cache/
// holds every blob the engine downloaded (through regcache), and survives a
// failed or cancelled try, so the next try of the same target resumes. The
// engine's own scratch (engine/) is rebuilt on each try. The directory is
// removed after a success, with Clean, and when another target is built.
func Build(ctx context.Context, o Options) (Result, error) {
	out, err := filepath.Abs(o.Out)
	if err != nil {
		return Result{}, protocol.Wrap(protocol.KindUsage, err, "The ISO file location is not valid.")
	}
	if st, err := os.Stat(filepath.Dir(out)); err != nil || !st.IsDir() {
		return Result{}, protocol.Errorf(protocol.KindStorage, "The folder %s does not exist.", filepath.Dir(out))
	}
	parent := o.WorkParent
	if parent == "" {
		if parent, err = DefaultWorkParent(); err != nil {
			return Result{}, protocol.Wrap(protocol.KindStorage, err, "Could not find a folder for temporary files.")
		}
	}
	if parent, err = filepath.Abs(parent); err != nil {
		return Result{}, protocol.Wrap(protocol.KindUsage, err, "The folder for temporary files is not valid.")
	}
	if err := os.MkdirAll(parent, 0o755); err != nil {
		return Result{}, protocol.Wrap(protocol.KindStorage, err, "Could not create a folder for temporary files.")
	}
	mirror := o.Stderr
	if mirror == nil {
		mirror = io.Discard
	}
	key, registryURL, repo := identity(o.Request)
	work := filepath.Join(parent, "build-"+key)
	// Downloads of any other target are stale: free their space first.
	if entries, err := os.ReadDir(parent); err == nil {
		for _, e := range entries {
			d := filepath.Join(parent, e.Name())
			if e.IsDir() && workDirRE.MatchString(e.Name()) && (d != work || o.Clean) {
				fmt.Fprintf(mirror, "removing %s\n", d)
				_ = os.RemoveAll(d)
			}
		}
	}
	cacheDir := filepath.Join(work, "cache")
	engineWork := filepath.Join(work, "engine")
	_ = os.RemoveAll(engineWork) // a failed try's unpacked tree is not reusable
	cached := regcache.Size(cacheDir)
	if err := SpaceCheck(parent, filepath.Dir(out), o.CompressedSize, cached); err != nil {
		return Result{}, err
	}
	if err := os.MkdirAll(work, 0o755); err != nil {
		return Result{}, protocol.Wrap(protocol.KindStorage, err, "Could not create a folder for temporary files.")
	}
	succeeded := false
	defer func() {
		if succeeded {
			_ = os.RemoveAll(work)
			return
		}
		_ = os.RemoveAll(engineWork)
		_ = os.Remove(filepath.Join(work, "build-request.json"))
		if kept := regcache.Size(cacheDir); kept > 0 {
			o.Emitter.Info("Kept %.1f GB of downloaded files in %s. The next try of this image starts from them.", float64(kept)/1e9, cacheDir)
		} else {
			_ = os.RemoveAll(work)
		}
	}()
	if cached > 0 {
		o.Emitter.Info("Using %.1f GB of files downloaded by an earlier try.", float64(cached)/1e9)
	}

	reqPath := filepath.Join(work, "build-request.json")
	if err := os.WriteFile(reqPath, o.Request, 0o644); err != nil {
		return Result{}, protocol.Wrap(protocol.KindStorage, err, "Could not write temporary files.")
	}
	partial := out + ".partial"
	_ = os.Remove(partial)

	args := []string{"--request", reqPath, "--out", partial, "--workdir", engineWork}
	t := newTracker(o.Emitter, engineWork, partial, o.CompressedSize)
	if strings.HasPrefix(registryURL, "https://") || strings.HasPrefix(registryURL, "http://") {
		cache := regcache.New(cacheDir, registry.New(registryURL))
		cache.Logf = func(format string, a ...any) { fmt.Fprintf(mirror, "cache: "+format+"\n", a...) }
		url, stop, err := cache.Start()
		if err != nil {
			return Result{}, protocol.Wrap(protocol.KindStorage, err, "Could not prepare the download folder.")
		}
		defer stop()
		args = append(args, "--registry", url)
		t.served = func() int64 { return cache.Served(repo) }
		t.layerTotal = func() int64 { return cache.LayerTotal(repo) }
		t.onErofs = func() {
			if n := regcache.Dedupe(cacheDir, filepath.Join(engineWork, "layerblobs")); n > 0 {
				fmt.Fprintf(mirror, "cache: shared %d bytes with the engine's layer copies\n", n)
			}
		}
	}
	cmd := exec.CommandContext(ctx, o.Engine, args...)
	cmd.WaitDelay = 10 * time.Second
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return Result{}, err
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		return Result{}, err
	}
	t.progress(protocol.PhaseDownload, protocol.UnitSteps, 0, 0, "Starting")
	if err := cmd.Start(); err != nil {
		return Result{}, protocol.Wrap(protocol.KindEngine, err, "The image builder that comes with this app could not be started. Please reinstall TunaOS Media Writer.")
	}
	var readers sync.WaitGroup
	var mirrorMu sync.Mutex
	for _, r := range []io.Reader{stdout, stderr} {
		readers.Go(func() {
			scanLines(r, func(line string) {
				mirrorMu.Lock()
				fmt.Fprintln(mirror, line)
				mirrorMu.Unlock()
				t.line(line)
			})
		})
	}
	tickDone := make(chan struct{})
	go func() {
		tk := time.NewTicker(time.Second)
		defer tk.Stop()
		for {
			select {
			case <-tickDone:
				return
			case <-tk.C:
				t.tick()
			}
		}
	}()
	readers.Wait()
	waitErr := cmd.Wait()
	close(tickDone)
	if waitErr != nil || ctx.Err() != nil {
		_ = os.Remove(partial)
		if ctx.Err() != nil {
			return Result{}, protocol.Cancelled
		}
		kind, msg := ClassifyFailure(t.lastError())
		return Result{}, &protocol.Error{Kind: kind, Message: msg, Err: fmt.Errorf("engine: %v: %s", waitErr, t.lastError())}
	}
	st, err := os.Stat(partial)
	if err != nil {
		return Result{}, protocol.Wrap(protocol.KindEngine, err, "The image builder finished without producing an ISO file.")
	}
	// The ISO is complete: the work directory is no longer needed, and the
	// check below must not hold the disk space twice.
	succeeded = true
	_ = os.RemoveAll(work)
	sum, err := hashFile(ctx, partial, st.Size(), o.Emitter)
	if err != nil {
		_ = os.Remove(partial)
		return Result{}, err
	}
	if err := os.Rename(partial, out); err != nil {
		_ = os.Remove(partial)
		return Result{}, protocol.Wrap(protocol.KindStorage, err, "Could not save the ISO file.")
	}
	return Result{Path: out, Bytes: st.Size(), SHA256: sum}, nil
}

// scanLines splits on both \n and \r: the engine redraws "layer i/n"
// counters with carriage returns.
func scanLines(r io.Reader, fn func(string)) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 64*1024), 1024*1024)
	sc.Split(func(data []byte, atEOF bool) (int, []byte, error) {
		for i, b := range data {
			if b == '\n' || b == '\r' {
				return i + 1, data[:i], nil
			}
		}
		if atEOF && len(data) > 0 {
			return len(data), data, nil
		}
		return 0, nil, nil
	})
	for sc.Scan() {
		if line := strings.TrimRight(sc.Text(), " \t"); strings.TrimSpace(line) != "" {
			fn(line)
		}
	}
	// A line longer than the buffer ends scanning; drain so the engine
	// never blocks on a full pipe.
	_, _ = io.Copy(io.Discard, r)
}

func hashFile(ctx context.Context, path string, size int64, em *protocol.Emitter) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", protocol.Wrap(protocol.KindStorage, err, "Could not read the finished ISO file.")
	}
	defer f.Close()
	h := sha256.New()
	buf := make([]byte, 4<<20)
	var done int64
	last := time.Time{}
	for {
		if ctx.Err() != nil {
			return "", protocol.Cancelled
		}
		n, rerr := f.Read(buf)
		h.Write(buf[:n])
		done += int64(n)
		if time.Since(last) >= time.Second || rerr == io.EOF {
			em.Progress(protocol.PhaseIso, protocol.UnitBytes, done, size, "Checking the finished image")
			last = time.Now()
		}
		if rerr == io.EOF {
			break
		}
		if rerr != nil {
			return "", protocol.Wrap(protocol.KindStorage, rerr, "Could not read the finished ISO file.")
		}
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// ClassifyFailure turns the engine's last error line into a protocol kind
// and a plain-language sentence.
func ClassifyFailure(text string) (protocol.Kind, string) {
	l := strings.ToLower(text)
	has := func(subs ...string) bool {
		for _, s := range subs {
			if strings.Contains(l, s) {
				return true
			}
		}
		return false
	}
	switch {
	case has("no space left", "not enough space", "disk full", "there is not enough space"):
		return protocol.KindStorage, "Your computer ran out of disk space while building. Free up some space and try again."
	case has("permission denied", "access is denied", "operation not permitted"):
		return protocol.KindPermission, "The app was not allowed to write its files. Choose another folder and try again."
	case has("dial tcp", "no such host", "i/o timeout", "connection reset", "connection refused", "tls handshake",
		"network is unreachable", "unexpected eof", "http 5", "status 5", "429", "too many requests", "stalled"):
		return protocol.KindNetwork, "The download failed. Check your internet connection and try again."
	case has("live overlay"):
		return protocol.KindImageMismatch, "The live session files for this image do not fit the image. Choose another image, or try again later."
	case has("mismatch", "digest"):
		return protocol.KindEngine, "The downloaded image did not match the published one. Try again later."
	}
	return protocol.KindEngine, "Building the image failed. Show details for more information."
}
