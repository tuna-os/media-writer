package engine

import (
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"

	"github.com/tuna-os/media-writer/helper/internal/protocol"
)

// The engine's console contract (tacklebox cmd/purebuild main.go):
//
//	2026/11/10 12:00:00 >>> resolving tuna-os/x:y (platform linux/amd64)
//	2026/11/10 12:00:01 >>> unpacking 65 layers
//	\r    layer 3/65                      (stdout, redrawn)
//	\r    overlay layer 1/2               (stdout, redrawn)
//	... >>> authoring EROFS live root x.rootfs.sfs
//	... >>> authoring ESP
//	... >>> authoring ISO
//	... >>> done: /path (4.2 GB)
//	2026/11/10 12:09:00 <error>           (log.Fatal, exit 1)
var (
	logPrefixRE = regexp.MustCompile(`^\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2} `)
	layerRE     = regexp.MustCompile(`^\s*layer (\d+)/(\d+)$`)
	overlayRE   = regexp.MustCompile(`^\s*overlay layer (\d+)/(\d+)$`)
)

const (
	stageStart    = ""
	stageDownload = "download"
	stageOverlay  = "overlay"
	stageErofs    = "erofs"
	stageEsp      = "esp"
	stageIso      = "iso"
)

// tracker maps engine console lines and workdir sizes to progress events.
type tracker struct {
	mu         sync.Mutex
	em         *protocol.Emitter
	work       string // engine --workdir
	partial    string // engine --out
	compressed int64

	stage         string
	layer, layers int
	unpacking     bool // every layer byte is in; the engine is applying layers
	overlayFirst  int64
	erofsTotal    int64
	isoTotal      int64
	lastErr       string
	lastSent      protocol.ProgressEvent

	fileSize func(string) int64
	dirSize  func(string) int64
	// served and layerTotal come from the download cache (regcache): bytes
	// handed to the engine for the image and the image's layer total. nil
	// without a cache: the size of the engine's layerblobs/ is used instead.
	served     func() int64
	layerTotal func() int64
	// onErofs runs when the engine starts the EROFS pass (its unpack and
	// layer retention are complete).
	onErofs func()
}

func newTracker(em *protocol.Emitter, work, partial string, compressed int64) *tracker {
	return &tracker{em: em, work: work, partial: partial, compressed: compressed, fileSize: fileSize, dirSize: dirSize}
}

func fileSize(p string) int64 {
	if st, err := os.Stat(p); err == nil {
		return st.Size()
	}
	return 0
}

func dirSize(dir string) int64 {
	var n int64
	_ = filepath.WalkDir(dir, func(_ string, d os.DirEntry, err error) error {
		if err == nil && d.Type().IsRegular() {
			if info, err := d.Info(); err == nil {
				n += info.Size()
			}
		}
		return nil
	})
	return n
}

func (t *tracker) sfsSize() int64 {
	matches, _ := filepath.Glob(filepath.Join(t.work, "*.rootfs.sfs"))
	var n int64
	for _, m := range matches {
		n += t.fileSize(m)
	}
	return n
}

// progress emits unless identical to the previous event.
func (t *tracker) progress(phase, unit string, cur, total int64, msg string) {
	ev := protocol.ProgressEvent{Event: "progress", Phase: phase, Current: cur, Total: total, Unit: unit, Message: msg}
	if ev == t.lastSent {
		return
	}
	t.lastSent = ev
	t.em.Emit(ev)
}

func (t *tracker) lastError() string {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.lastErr
}

// downloaded returns the image bytes received and the total (0 = unknown).
func (t *tracker) downloaded() (cur, total int64) {
	total = t.compressed
	if t.layerTotal != nil {
		if n := t.layerTotal(); n > 0 {
			total = n
		}
	}
	if t.served != nil {
		cur = t.served()
	} else {
		cur = t.dirSize(filepath.Join(t.work, "layerblobs"))
	}
	return min(cur, total), total
}

// downloadProgress reports `download` in bytes while image bytes are still
// arriving, then `unpack` in layers: the engine applies layers in order
// while later ones download, so the last layers unpack after the download
// is complete.
func (t *tracker) downloadProgress() {
	part := ""
	if t.layers > 0 && t.layer > 0 {
		part = " (part " + strconv.Itoa(t.layer) + " of " + strconv.Itoa(t.layers) + ")"
	}
	if !t.unpacking {
		cur, total := t.downloaded()
		// Without the cache the byte count comes from layerblobs/, which can
		// end short of the catalog size: the last layer starting to unpack
		// ends the download phase then.
		lastLayer := t.served == nil && t.layers > 0 && t.layer >= t.layers
		if total > 0 && cur < total && !lastLayer {
			t.progress(protocol.PhaseDownload, protocol.UnitBytes, cur, total, "Downloading"+part)
			return
		}
		if total > 0 {
			t.progress(protocol.PhaseDownload, protocol.UnitBytes, total, total, "Downloading"+part)
		}
		t.unpacking = true
	}
	t.progress(protocol.PhaseUnpack, protocol.UnitLayers, int64(t.layer), int64(t.layers), "Unpacking"+part)
}

// line consumes one engine console line.
func (t *tracker) line(raw string) {
	t.mu.Lock()
	defer t.mu.Unlock()
	timestamped := logPrefixRE.MatchString(raw)
	msg := logPrefixRE.ReplaceAllString(raw, "")
	// Counter lines come on stdout and step lines on stderr, read
	// concurrently, so either kind can arrive late: a late line never moves
	// the phase back.
	if m := layerRE.FindStringSubmatch(msg); m != nil {
		if t.stage != stageStart && t.stage != stageDownload {
			return
		}
		t.stage = stageDownload
		t.layer, _ = strconv.Atoi(m[1])
		t.layers, _ = strconv.Atoi(m[2])
		t.downloadProgress()
		return
	}
	if m := overlayRE.FindStringSubmatch(msg); m != nil {
		if t.stage != stageStart && t.stage != stageDownload && t.stage != stageOverlay {
			return
		}
		t.endUnpack()
		t.stage = stageOverlay
		i, _ := strconv.ParseInt(m[1], 10, 64)
		n, _ := strconv.ParseInt(m[2], 10, 64)
		// The engine numbers overlay layers in the overlay's whole manifest,
		// whose first layers are the base's and are skipped: count from the
		// first delta layer it reports.
		if t.overlayFirst == 0 || i < t.overlayFirst {
			t.overlayFirst = i
		}
		t.progress(protocol.PhaseOverlay, protocol.UnitLayers, i-t.overlayFirst+1, n-t.overlayFirst+1, "Adding the live session settings")
		return
	}
	if strings.HasPrefix(msg, "tbox: layer") {
		t.em.Warn("The download stalled and is being resumed.")
		return
	}
	body, ok := strings.CutPrefix(msg, ">>> ")
	if !ok {
		if timestamped {
			t.lastErr = msg // log.Fatal's text is the last timestamped non->>> line
		}
		return
	}
	switch {
	case strings.HasPrefix(body, "resolving"):
		if t.stage == stageStart {
			t.stage = stageDownload
			t.progress(protocol.PhaseDownload, protocol.UnitSteps, 0, 0, "Contacting the image server")
		}
	case strings.HasPrefix(body, "unpacking "):
		if t.stage != stageStart && t.stage != stageDownload {
			return
		}
		t.stage = stageDownload
		if f := strings.Fields(body); len(f) >= 2 && t.layers == 0 {
			t.layers, _ = strconv.Atoi(f[1])
		}
		t.downloadProgress()
	case strings.HasPrefix(body, "WARNING: "):
		t.em.Warn("%s", strings.TrimPrefix(body, "WARNING: "))
	case strings.HasPrefix(body, "authoring EROFS"):
		t.endUnpack()
		if t.onErofs != nil {
			t.onErofs()
		}
		t.stage = stageErofs
		t.erofsTotal = t.dirSize(filepath.Join(t.work, "blobs"))
		t.progress(protocol.PhaseErofs, protocol.UnitBytes, 0, t.erofsTotal, "Building the system image")
	case strings.HasPrefix(body, "authoring ESP"):
		t.stage = stageEsp
		t.progress(protocol.PhaseEsp, protocol.UnitSteps, 0, 0, "Preparing the boot files")
	case strings.HasPrefix(body, "authoring ISO"):
		t.stage = stageIso
		t.isoTotal = t.sfsSize() + t.dirSize(filepath.Join(t.work, "layerblobs")) +
			t.fileSize(filepath.Join(t.work, "efi.img")) + 2*t.fileSize(filepath.Join(t.work, "initrd-tbox.img"))
		t.progress(protocol.PhaseIso, protocol.UnitBytes, 0, t.isoTotal, "Writing the ISO file")
	case strings.HasPrefix(body, "done:"):
	default:
		if t.stage == stageDownload || t.stage == stageOverlay {
			t.endUnpack()
			t.stage = stageOverlay
			t.progress(protocol.PhaseOverlay, protocol.UnitSteps, 0, 0, "Preparing the live system")
		}
	}
}

// endUnpack closes the download and unpack phases when the engine has moved
// past them, so every build reports download, unpack, overlay, erofs, esp
// and iso in that order.
func (t *tracker) endUnpack() {
	if t.stage != stageDownload && t.stage != stageStart {
		return
	}
	if !t.unpacking {
		if _, total := t.downloaded(); total > 0 {
			t.progress(protocol.PhaseDownload, protocol.UnitBytes, total, total, "Downloading")
		}
		t.unpacking = true
	}
	t.progress(protocol.PhaseUnpack, protocol.UnitLayers, int64(t.layers), int64(t.layers), "Unpacking")
}

// tick refreshes byte counters from the engine's workdir (once a second).
func (t *tracker) tick() {
	t.mu.Lock()
	defer t.mu.Unlock()
	switch t.stage {
	case stageDownload:
		if t.layers > 0 && (t.compressed > 0 || t.served != nil) {
			t.downloadProgress()
		}
	case stageErofs:
		cur := t.sfsSize()
		if cur > t.erofsTotal {
			t.erofsTotal = cur
		}
		t.progress(protocol.PhaseErofs, protocol.UnitBytes, cur, t.erofsTotal, "Building the system image")
	case stageIso:
		cur := t.fileSize(t.partial)
		if cur > t.isoTotal {
			t.isoTotal = cur
		}
		t.progress(protocol.PhaseIso, protocol.UnitBytes, cur, t.isoTotal, "Writing the ISO file")
	}
}
