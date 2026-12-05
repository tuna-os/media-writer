package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf16"

	"github.com/tuna-os/wootc/slurp"
)

// Minimal images: only the leading bytes matter to the sniffer, the rest
// makes each one's content (and so its hash) distinct.
func jpegBytes(tag string) []byte { return append([]byte{0xFF, 0xD8, 0xFF, 0xE0}, tag...) }
func pngBytes(tag string) []byte {
	return append([]byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'}, tag...)
}
func heicBytes(tag string) []byte {
	return append([]byte{0, 0, 0, 0x18, 'f', 't', 'y', 'p', 'h', 'e', 'i', 'c'}, tag...)
}

func utf16LE(s string) []byte {
	out := []byte{0xFF, 0xFE}
	for _, u := range utf16.Encode([]rune(s)) {
		out = append(out, byte(u), byte(u>>8))
	}
	return out
}

func writeFixture(t *testing.T, path string, data []byte) string {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, data, 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

// fakeProfile is a Windows volume with one user profile, as the collector
// sees it on a running Windows.
type fakeProfile struct {
	root, windows, profile, roaming, local, dest string
}

func newFakeProfile(t *testing.T) fakeProfile {
	t.Helper()
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	f := fakeProfile{
		root:    root,
		windows: filepath.Join(root, "Windows"),
		profile: filepath.Join(root, "Users", "Alice"),
		dest:    filepath.Join(root, "wootc", "install", "slurp", slurp.WallpapersDir),
	}
	f.roaming = filepath.Join(f.profile, "AppData", "Roaming")
	f.local = filepath.Join(f.profile, "AppData", "Local")
	if err := os.MkdirAll(f.dest, 0o755); err != nil {
		t.Fatal(err)
	}
	return f
}

func (f fakeProfile) inputs() wallpaperInputs {
	return wallpaperInputs{Profile: f.profile, RoamingAppData: f.roaming, LocalAppData: f.local, WindowsDir: f.windows}
}

// collectedFiles maps each collected file's content to its entry, after
// checking the file exists in dest under the recorded name.
func collectedFiles(t *testing.T, f fakeProfile, report wallpaperReport) map[string]slurp.Wallpaper {
	t.Helper()
	out := map[string]slurp.Wallpaper{}
	for _, w := range report.Collected {
		if strings.ContainsAny(w.File, `/\`) || strings.HasPrefix(w.File, ".") {
			t.Errorf("unsafe bundle file name %q", w.File)
		}
		data, err := os.ReadFile(filepath.Join(f.dest, w.File))
		if err != nil {
			t.Fatalf("collected %q is not in the bundle: %v", w.File, err)
		}
		out[string(data)] = w
	}
	entries, _ := os.ReadDir(f.dest)
	if len(entries) != len(report.Collected) {
		t.Errorf("bundle holds %d files, report lists %d", len(entries), len(report.Collected))
	}
	return out
}

func TestCollectWallpapers_EverySourceOnceAndNoStockOrSpotlight(t *testing.T) {
	f := newFakeProfile(t)
	themes := filepath.Join(f.roaming, "Microsoft", "Windows", "Themes")
	localThemes := filepath.Join(f.local, "Microsoft", "Windows", "Themes")

	current := writeFixture(t, filepath.Join(themes, "TranscodedWallpaper"), jpegBytes("current"))
	history := writeFixture(t, filepath.Join(f.profile, "Pictures", "beach.png"), pngBytes("history"))
	// The history repeats the current image under another name: one copy.
	historyDup := writeFixture(t, filepath.Join(f.profile, "Pictures", "copy.jpg"), jpegBytes("current"))
	// Stock images: by path (C:\Windows\Web) and by content (a cached copy).
	stock := writeFixture(t, filepath.Join(f.windows, "Web", "Wallpaper", "Windows", "img0.jpg"), jpegBytes("stock"))
	writeFixture(t, filepath.Join(themes, "CachedFiles", "CachedImage_1920_1080_POS4.jpg"), jpegBytes("stock"))
	cached := writeFixture(t, filepath.Join(themes, "CachedFiles", "CachedImage_2560_1440_POS4.jpg"), jpegBytes("cached"))
	// A custom theme pack with its DesktopBackground folder, and a saved
	// .theme (UTF-16, as Windows writes it) whose Wallpaper= uses %USERPROFILE%.
	pack := writeFixture(t, filepath.Join(localThemes, "Mountains", "DesktopBackground", "peak.jpg"), jpegBytes("pack"))
	themeWallpaper := writeFixture(t, filepath.Join(f.profile, "Downloads", "theme-art.jpg"), jpegBytes("theme"))
	writeFixture(t, filepath.Join(localThemes, "Custom.theme"), utf16LE(
		"[Control Panel\\Desktop]\r\nWallpaper=%USERPROFILE%\\Downloads\\theme-art.jpg\r\n"+
			"[Slideshow]\r\nInterval=60000\r\n"))
	writeFixture(t, filepath.Join(localThemes, "Stock.theme"), []byte(
		"[Control Panel\\Desktop]\r\nWallpaper=%SystemRoot%\\web\\wallpaper\\Windows\\img0.jpg\r\n"))
	// The slideshow folder (slideshow.ini, ImagesRootPath) with a subfolder.
	slideA := writeFixture(t, filepath.Join(f.profile, "Pictures", "Slides", "a.jpg"), jpegBytes("slide-a"))
	slideB := writeFixture(t, filepath.Join(f.profile, "Pictures", "Slides", "2024", "b.png"), pngBytes("slide-b"))
	writeFixture(t, filepath.Join(f.profile, "Pictures", "Slides", "notes.txt"), []byte("not an image"))
	writeFixture(t, filepath.Join(themes, "slideshow.ini"), utf16LE(
		"[Slideshow]\r\nImagesRootPIDL=AAAA\r\nImagesRootPath="+filepath.Join(f.profile, "Pictures", "Slides")+"\r\n"))
	// Spotlight assets are never bulk-copied.
	writeFixture(t, filepath.Join(f.local, "Packages", "Microsoft.Windows.ContentDeliveryManager_cw5n1h2txyewy",
		"LocalState", "Assets", "spot"), jpegBytes("spotlight"))

	in := f.inputs()
	in.Current = []string{current, "", stock}
	in.History = []string{history, historyDup, filepath.Join(f.profile, "Pictures", "gone.jpg")}
	report := collectWallpapers(in, f.dest)
	got := collectedFiles(t, f, report)

	want := map[string]string{
		string(jpegBytes("current")): wallpaperSourceCurrent,
		string(pngBytes("history")):  wallpaperSourceHistory,
		string(jpegBytes("theme")):   wallpaperSourceTheme,
		string(jpegBytes("pack")):    wallpaperSourceTheme,
		string(jpegBytes("slide-a")): wallpaperSourceSlideshow,
		string(pngBytes("slide-b")):  wallpaperSourceSlideshow,
		string(jpegBytes("cached")):  wallpaperSourceCached,
	}
	for content, source := range want {
		w, ok := got[content]
		if !ok {
			t.Errorf("%s wallpaper %q not collected", source, content)
			continue
		}
		if w.Source != source {
			t.Errorf("%q source = %q, want %q", w.File, w.Source, source)
		}
	}
	if len(got) != len(want) {
		t.Errorf("collected %d wallpapers, want %d: %+v", len(got), len(want), report.Collected)
	}
	for _, unwanted := range []string{string(jpegBytes("stock")), string(jpegBytes("spotlight"))} {
		if _, ok := got[unwanted]; ok {
			t.Errorf("collected %q, which Windows ships or rotates", unwanted)
		}
	}
	if report.Duplicates != 1 || report.Stock != 1 {
		t.Errorf("duplicates=%d stock=%d, want 1 and 1", report.Duplicates, report.Stock)
	}
	if got[string(pngBytes("history"))].Name != "beach" || !strings.HasSuffix(got[string(pngBytes("history"))].File, ".png") {
		t.Errorf("history entry = %+v", got[string(pngBytes("history"))])
	}
	if !strings.HasSuffix(got[string(jpegBytes("current"))].File, ".jpg") {
		t.Errorf("TranscodedWallpaper (no extension) got %q", got[string(jpegBytes("current"))].File)
	}
	skipped := map[string]bool{}
	for _, s := range report.Skipped {
		skipped[s.Path] = true
	}
	if !skipped[filepath.Join(f.profile, "Pictures", "gone.jpg")] {
		t.Error("a missing history file was not reported")
	}
	for _, p := range []string{pack, themeWallpaper, slideA, slideB, cached} {
		if skipped[p] {
			t.Errorf("%s was skipped", p)
		}
	}
}

func TestCollectWallpapers_SkipsFormatsLinuxPickersCannotShow(t *testing.T) {
	f := newFakeProfile(t)
	heic := writeFixture(t, filepath.Join(f.profile, "Pictures", "phone.heic"), heicBytes("x"))
	text := writeFixture(t, filepath.Join(f.profile, "Pictures", "fake.jpg"), []byte("plain text"))
	in := f.inputs()
	in.History = []string{heic, text}
	report := collectWallpapers(in, f.dest)
	if len(report.Collected) != 0 {
		t.Fatalf("collected %+v", report.Collected)
	}
	if len(report.Skipped) != 2 {
		t.Fatalf("skipped %+v, want both files reported", report.Skipped)
	}
}

func TestCollectWallpapers_NeverThroughALink(t *testing.T) {
	f := newFakeProfile(t)
	outside := filepath.Join(f.root, "outside")
	writeFixture(t, filepath.Join(outside, "secret.jpg"), jpegBytes("outside"))
	// A linked slideshow folder, a linked file in it, and a registry path
	// through a linked folder: none may be followed.
	slides := filepath.Join(f.profile, "Pictures", "Slides")
	writeFixture(t, filepath.Join(slides, "real.jpg"), jpegBytes("real"))
	if err := os.Symlink(outside, filepath.Join(slides, "linked-dir")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(outside, "secret.jpg"), filepath.Join(slides, "linked.jpg")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(f.profile, "Linked")); err != nil {
		t.Fatal(err)
	}
	themes := filepath.Join(f.roaming, "Microsoft", "Windows", "Themes")
	writeFixture(t, filepath.Join(themes, "slideshow.ini"), []byte("ImagesRootPath="+slides+"\n"))
	in := f.inputs()
	in.History = []string{filepath.Join(f.profile, "Linked", "secret.jpg")}
	in.Current = []string{filepath.Join(f.profile, "Linked")}
	report := collectWallpapers(in, f.dest)
	got := collectedFiles(t, f, report)
	if _, ok := got[string(jpegBytes("outside"))]; ok {
		t.Fatal("collected a file through a link")
	}
	if _, ok := got[string(jpegBytes("real"))]; !ok || len(got) != 1 {
		t.Fatalf("collected %+v, want only the real slideshow image", report.Collected)
	}
}

func TestCollectWallpapers_Caps(t *testing.T) {
	f := newFakeProfile(t)
	slides := filepath.Join(f.profile, "Pictures", "Slides")
	for i := 0; i < maxWallpaperFiles+5; i++ {
		writeFixture(t, filepath.Join(slides, strings.Repeat("a", 1+i/26)+string(rune('a'+i%26))+".jpg"),
			jpegBytes(strings.Repeat("x", i+1)))
	}
	big := writeFixture(t, filepath.Join(f.profile, "big.jpg"),
		append(jpegBytes("big"), bytes.Repeat([]byte{0}, maxWallpaperFileBytes)...))
	writeFixture(t, filepath.Join(f.roaming, "Microsoft", "Windows", "Themes", "slideshow.ini"),
		[]byte("ImagesRootPath="+slides+"\n"))
	in := f.inputs()
	in.History = []string{big}
	report := collectWallpapers(in, f.dest)
	collectedFiles(t, f, report)
	if len(report.Collected) != maxWallpaperFiles {
		t.Errorf("collected %d, want the cap %d", len(report.Collected), maxWallpaperFiles)
	}
	if len(report.Skipped) != 6 {
		t.Errorf("skipped %d, want the over-size file and 5 over the count cap: %+v", len(report.Skipped), report.Skipped)
	}
	if report.Skipped[0].Path != big {
		t.Errorf("first skip = %+v, want the over-size file", report.Skipped[0])
	}
}

func TestCollectWallpapers_ByteCap(t *testing.T) {
	f := newFakeProfile(t)
	// Each image is a bit over a third of the byte cap: two fit, the third
	// does not.
	third := maxWallpaperBytes/3 + 1
	if third > maxWallpaperFileBytes {
		third = maxWallpaperFileBytes
	}
	n := maxWallpaperBytes/third + 1
	if n > 40 {
		t.Skip("byte cap too large for a fast fixture")
	}
	var paths []string
	for i := 0; i < n; i++ {
		paths = append(paths, writeFixture(t, filepath.Join(f.profile, "Pictures", string(rune('a'+i))+".jpg"),
			append(jpegBytes(string(rune('a'+i))), bytes.Repeat([]byte{0}, third-5)...)))
	}
	in := f.inputs()
	in.History = paths
	report := collectWallpapers(in, f.dest)
	if report.Bytes > maxWallpaperBytes {
		t.Fatalf("collected %d bytes, over the cap %d", report.Bytes, maxWallpaperBytes)
	}
	if len(report.Skipped) == 0 {
		t.Fatal("nothing was skipped at the byte cap")
	}
}

func TestExpandWindowsEnv(t *testing.T) {
	env := map[string]string{"USERPROFILE": `C:\Users\Alice`}
	for in, want := range map[string]string{
		`%UserProfile%\Pictures\a.jpg`: `C:\Users\Alice\Pictures\a.jpg`,
		`%NOPE%\a.jpg`:                 `%NOPE%\a.jpg`,
		`100% done`:                    `100% done`,
	} {
		if got := expandWindowsEnv(in, env); got != want {
			t.Errorf("expandWindowsEnv(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestWallpaperNames(t *testing.T) {
	sum := strings.Repeat("ab", 32)
	for _, path := range []string{"TranscodedWallpaper", "../../etc/x.jpg", "日本の海.png", "...", "a/b:c*.jpg"} {
		display := wallpaperDisplayName(path)
		if display == "" || strings.ContainsAny(display, `/\:*`) {
			t.Errorf("display name for %q = %q", path, display)
		}
		file := wallpaperFileName(display, sum, ".jpg")
		if strings.ContainsAny(file, `/\:* `) || strings.HasPrefix(file, ".") || !strings.HasSuffix(file, ".jpg") {
			t.Errorf("file name for %q = %q", path, file)
		}
	}
}
