package main

// User-added wallpaper collection for Windows-Style Mode (SPEC §4.4).
//
// collectLook keeps copying the current wallpaper as wallpaper.<ext>. This
// file gathers every wallpaper the user added on Windows into
// <bundle>\wallpapers\ so the Linux wallpaper picker lists them too. It is
// plain file logic with no Windows API, so the cross-platform tests run it
// against a fake profile; slurp_windows.go feeds it the registry values.

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"unicode"
	"unicode/utf16"

	"github.com/tuna-os/wootc/slurp"
)

// Bounds. The bundle is copied twice after the reboot (the Windows volume
// to /var/lib/wootc/slurp, then into the user's home), so the byte cap is
// kept well below the free space the install already asks for.
const (
	maxWallpaperFiles     = 200
	maxWallpaperBytes     = 512 << 20 // all wallpapers together
	maxWallpaperFileBytes = 64 << 20  // one wallpaper
	maxWallpaperDirDepth  = 3         // slideshow folders may have subfolders
	maxWallpaperVisits    = 20000     // directory entries looked at, in total
	maxWallpaperTextBytes = 1 << 20   // a .theme or slideshow.ini file
)

// Wallpaper sources, in the order the caps prefer them.
const (
	wallpaperSourceCurrent   = "current"
	wallpaperSourceHistory   = "history"
	wallpaperSourceTheme     = "theme"
	wallpaperSourceSlideshow = "slideshow"
	wallpaperSourceCached    = "cached"
)

// wallpaperInputs is what a running Windows knows about one user's
// wallpapers. Paths are as Windows reports them.
type wallpaperInputs struct {
	Profile        string // %USERPROFILE%
	RoamingAppData string // %APPDATA%
	LocalAppData   string // %LOCALAPPDATA%
	WindowsDir     string // %SystemRoot%; images below it ship with Windows
	// Current are the current wallpaper files: TranscodedWallpaper and the
	// HKCU\Control Panel\Desktop WallPaper value.
	Current []string
	// History are the Explorer\Wallpapers BackgroundHistoryPath0..4 values.
	History []string
}

// wallpaperCandidate is one file or folder that may hold a wallpaper.
type wallpaperCandidate struct {
	Path   string
	Source string
	Dir    bool
}

// wallpaperSkip is one wallpaper that was not collected, and why.
type wallpaperSkip struct {
	Path   string
	Reason string
}

// wallpaperReport is the result of one collection.
type wallpaperReport struct {
	Collected  []slurp.Wallpaper
	Skipped    []wallpaperSkip
	Duplicates int
	Stock      int // byte-identical to an image that ships with Windows
	Bytes      int64
}

// nativePath turns a path Windows reported (backslashes, maybe quoted)
// into a path for this OS. On Windows it only cleans the path.
func nativePath(p string) string {
	p = strings.TrimSpace(strings.Trim(strings.TrimSpace(p), `"`))
	if p == "" {
		return ""
	}
	return filepath.Clean(filepath.FromSlash(strings.ReplaceAll(p, `\`, "/")))
}

// expandWindowsEnv expands %NAME% references (case-insensitive) from env.
// An unknown reference stays as it is, so the path then fails to exist.
func expandWindowsEnv(s string, env map[string]string) string {
	var out strings.Builder
	for {
		start := strings.IndexByte(s, '%')
		if start < 0 {
			break
		}
		end := strings.IndexByte(s[start+1:], '%')
		if end < 0 {
			break
		}
		name := s[start+1 : start+1+end]
		value, ok := env[strings.ToUpper(name)]
		out.WriteString(s[:start])
		if ok {
			out.WriteString(value)
		} else {
			out.WriteString(s[start : start+2+end])
		}
		s = s[start+2+end:]
	}
	out.WriteString(s)
	return out.String()
}

// decodeWindowsText decodes a small Windows text file: UTF-16 (with a byte
// order mark) or UTF-8/ANSI.
func decodeWindowsText(data []byte) string {
	switch {
	case len(data) >= 2 && data[0] == 0xFF && data[1] == 0xFE:
		return decodeUTF16(data[2:], false)
	case len(data) >= 2 && data[0] == 0xFE && data[1] == 0xFF:
		return decodeUTF16(data[2:], true)
	case len(data) >= 3 && data[0] == 0xEF && data[1] == 0xBB && data[2] == 0xBF:
		return string(data[3:])
	}
	return string(data)
}

func decodeUTF16(data []byte, bigEndian bool) string {
	units := make([]uint16, 0, len(data)/2)
	for i := 0; i+1 < len(data); i += 2 {
		if bigEndian {
			units = append(units, uint16(data[i])<<8|uint16(data[i+1]))
		} else {
			units = append(units, uint16(data[i+1])<<8|uint16(data[i]))
		}
	}
	return string(utf16.Decode(units))
}

// iniValues returns every value of key (case-insensitive) in an INI-style
// text, in file order, whatever the section.
func iniValues(text, key string) []string {
	var out []string
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(strings.TrimSuffix(line, "\r"))
		name, value, ok := strings.Cut(line, "=")
		if !ok || !strings.EqualFold(strings.TrimSpace(name), key) {
			continue
		}
		if value = strings.TrimSpace(value); value != "" {
			out = append(out, value)
		}
	}
	return out
}

// readSmallText reads a small text file without following a link at its
// final component. Errors and oversized files give "".
func readSmallText(path string) string {
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() > maxWallpaperTextBytes {
		return ""
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	return decodeWindowsText(data)
}

// listDir lists a directory's entries by name; errors give none.
func listDir(dir string) []fs.DirEntry {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	return entries
}

// wallpaperCandidates lists every place in.Profile's Windows keeps a
// wallpaper the user added, most relevant first: the current wallpaper,
// the recent-wallpaper history, custom themes, the slideshow folder and
// Windows' cached copies. Spotlight's rotating images are not listed; the
// current one arrives through TranscodedWallpaper when it is the wallpaper.
func wallpaperCandidates(in wallpaperInputs) []wallpaperCandidate {
	env := map[string]string{
		"USERPROFILE":  in.Profile,
		"APPDATA":      in.RoamingAppData,
		"LOCALAPPDATA": in.LocalAppData,
		"SYSTEMROOT":   in.WindowsDir,
		"WINDIR":       in.WindowsDir,
	}
	var out []wallpaperCandidate
	add := func(path, source string, dir bool) {
		if path = nativePath(expandWindowsEnv(path, env)); path != "" {
			out = append(out, wallpaperCandidate{Path: path, Source: source, Dir: dir})
		}
	}
	for _, p := range in.Current {
		add(p, wallpaperSourceCurrent, false)
	}
	for _, p := range in.History {
		add(p, wallpaperSourceHistory, false)
	}

	// Installed and saved themes: %LOCALAPPDATA%\Microsoft\Windows\Themes
	// holds Custom.theme and the saved .theme files; each installed theme
	// pack has a folder with its own .theme and DesktopBackground\.
	var slideshowRoots []string
	if in.LocalAppData != "" {
		themes := filepath.Join(nativePath(in.LocalAppData), "Microsoft", "Windows", "Themes")
		var themeFiles, backgroundDirs []string
		for _, entry := range listDir(themes) {
			path := filepath.Join(themes, entry.Name())
			switch {
			case entry.Type().IsRegular() && strings.EqualFold(filepath.Ext(entry.Name()), ".theme"):
				themeFiles = append(themeFiles, path)
			case entry.IsDir():
				for _, inner := range listDir(path) {
					if inner.Type().IsRegular() && strings.EqualFold(filepath.Ext(inner.Name()), ".theme") {
						themeFiles = append(themeFiles, filepath.Join(path, inner.Name()))
					}
				}
				backgroundDirs = append(backgroundDirs, filepath.Join(path, "DesktopBackground"))
			}
		}
		for _, file := range themeFiles {
			text := readSmallText(file)
			for _, p := range iniValues(text, "Wallpaper") {
				add(p, wallpaperSourceTheme, false)
			}
			slideshowRoots = append(slideshowRoots, iniValues(text, "ImagesRootPath")...)
		}
		for _, dir := range backgroundDirs {
			add(dir, wallpaperSourceTheme, true)
		}
	}

	if in.RoamingAppData != "" {
		themes := filepath.Join(nativePath(in.RoamingAppData), "Microsoft", "Windows", "Themes")
		// slideshow.ini also has ImagesRootPIDL, a binary shell item list;
		// only the plain ImagesRootPath is read.
		ini := readSmallText(filepath.Join(themes, "slideshow.ini"))
		for _, p := range append(iniValues(ini, "ImagesRootPath"), slideshowRoots...) {
			add(p, wallpaperSourceSlideshow, true)
		}
		add(filepath.Join(themes, "CachedFiles"), wallpaperSourceCached, true)
	}
	return out
}

// imageKind sniffs an image's format from its first bytes. ext is the
// file extension to use when Linux pickers can show the format, else "".
// name is a short format name for the log.
func imageKind(head []byte) (ext, name string) {
	switch {
	case bytes.HasPrefix(head, []byte{0xFF, 0xD8, 0xFF}):
		return ".jpg", "jpeg"
	case bytes.HasPrefix(head, []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'}):
		return ".png", "png"
	case bytes.HasPrefix(head, []byte("BM")):
		return ".bmp", "bmp"
	case len(head) >= 12 && bytes.Equal(head[0:4], []byte("RIFF")) && bytes.Equal(head[8:12], []byte("WEBP")):
		return ".webp", "webp"
	case bytes.HasPrefix(head, []byte("GIF8")):
		return "", "gif"
	case bytes.HasPrefix(head, []byte("II*\x00")), bytes.HasPrefix(head, []byte("MM\x00*")):
		return "", "tiff"
	case bytes.HasPrefix(head, []byte{'I', 'I', 0xBC}):
		return "", "jpeg-xr"
	case bytes.HasPrefix(head, []byte{0xFF, 0x0A}), bytes.HasPrefix(head, []byte{0, 0, 0, 0x0C, 'J', 'X', 'L', ' '}):
		return "", "jpeg-xl"
	case len(head) >= 12 && bytes.Equal(head[4:8], []byte("ftyp")):
		switch string(head[8:12]) {
		case "avif", "avis":
			return "", "avif"
		default:
			return "", "heif"
		}
	}
	return "", ""
}

// underDir reports whether path is dir or below it (case-insensitive, as
// Windows paths are).
func underDir(path, dir string) bool {
	if dir == "" {
		return false
	}
	path, dir = strings.ToLower(filepath.Clean(path)), strings.ToLower(filepath.Clean(dir))
	return path == dir || strings.HasPrefix(path, strings.TrimSuffix(dir, string(filepath.Separator))+string(filepath.Separator))
}

// linkFree reports whether no component of path (below its volume) is a
// symlink, a junction or another reparse point. Go reports a symlink as
// ModeSymlink and a junction or other reparse point as ModeIrregular, so a
// component is accepted only as a plain directory (or, for the last one,
// a regular file). Cloud placeholder files fail too, so nothing is
// downloaded.
func linkFree(path string) bool {
	path = filepath.Clean(path)
	volume := filepath.VolumeName(path)
	rest := strings.TrimPrefix(path[len(volume):], string(filepath.Separator))
	if rest == "" {
		return true
	}
	current := volume + string(filepath.Separator)
	parts := strings.Split(rest, string(filepath.Separator))
	for i, part := range parts {
		current = filepath.Join(current, part)
		info, err := os.Lstat(current)
		if err != nil {
			return false
		}
		mode := info.Mode()
		if i == len(parts)-1 {
			return mode.IsDir() || mode.IsRegular()
		}
		if !mode.IsDir() {
			return false
		}
	}
	return true
}

// wallpaperDisplayName makes the picker name from a file's base name.
func wallpaperDisplayName(path string) string {
	base := filepath.Base(path)
	if ext := filepath.Ext(base); ext != "" && len(ext) < len(base) {
		base = strings.TrimSuffix(base, ext)
	}
	if strings.EqualFold(base, "TranscodedWallpaper") {
		return "Windows wallpaper"
	}
	var b strings.Builder
	n := 0
	for _, r := range base {
		if n >= 60 {
			break
		}
		if unicode.IsLetter(r) || unicode.IsDigit(r) || r == ' ' || r == '-' || r == '_' || r == '.' || r == '(' || r == ')' {
			b.WriteRune(r)
		} else {
			b.WriteRune('_')
		}
		n++
	}
	name := strings.TrimSpace(b.String())
	if name == "" || strings.Trim(name, "._") == "" {
		return "Windows wallpaper"
	}
	return name
}

// wallpaperFileName is the bundle file name: an ASCII-safe stem, the start
// of the content hash (unique, as the content is deduplicated) and the
// extension of the sniffed format.
func wallpaperFileName(display, sum, ext string) string {
	var b strings.Builder
	for _, r := range display {
		if b.Len() >= 40 {
			break
		}
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '-', r == '_':
			b.WriteRune(r)
		case r == ' ' || r == '.':
			b.WriteRune('-')
		}
	}
	stem := strings.Trim(b.String(), "-_")
	if stem == "" {
		stem = "wallpaper"
	}
	return stem + "-" + sum[:12] + ext
}

// wallpaperCollector copies wallpapers into one destination folder.
type wallpaperCollector struct {
	in      wallpaperInputs
	dest    string
	seen    map[string]bool // content sha256 → collected
	stock   map[string]bool // content sha256 → ships with Windows
	visited map[string]bool // cleaned, lower-case path → looked at
	visits  int
	report  wallpaperReport
}

func (c *wallpaperCollector) skip(path, reason string) {
	c.report.Skipped = append(c.report.Skipped, wallpaperSkip{Path: path, Reason: reason})
}

// file looks at one candidate file and copies it when it is a new,
// supported image within the caps. Explicit says the path came from a
// registry value or a .theme file, so a missing file is worth a log line.
func (c *wallpaperCollector) file(path, source string, explicit bool) {
	key := strings.ToLower(filepath.Clean(path))
	if c.visited[key] {
		return
	}
	c.visited[key] = true
	if strings.HasPrefix(path, `\\`) || strings.HasPrefix(path, "//") {
		c.skip(path, "network path")
		return
	}
	if underDir(path, c.in.WindowsDir) {
		return // ships with Windows
	}
	info, err := os.Lstat(path)
	if err != nil {
		if explicit {
			c.skip(path, "not found")
		}
		return
	}
	// A walked file's folders were checked on the way down; a path from the
	// registry or a .theme file is checked from the volume root.
	if !info.Mode().IsRegular() || (explicit && !linkFree(path)) {
		c.skip(path, "link, junction or not a regular file")
		return
	}
	if info.Size() == 0 {
		return
	}
	if info.Size() > maxWallpaperFileBytes {
		c.skip(path, "larger than the per-file cap")
		return
	}
	in, err := os.Open(path)
	if err != nil {
		c.skip(path, "unreadable")
		return
	}
	defer in.Close()
	head := make([]byte, 16)
	n, _ := io.ReadFull(in, head)
	ext, kind := imageKind(head[:n])
	if ext == "" {
		if kind != "" {
			c.skip(path, "format not shown by Linux pickers: "+kind)
		} else if explicit {
			c.skip(path, "not an image")
		}
		return
	}
	if len(c.report.Collected) >= maxWallpaperFiles {
		c.skip(path, "over the file-count cap")
		return
	}
	if c.report.Bytes+info.Size() > maxWallpaperBytes {
		c.skip(path, "over the byte cap")
		return
	}
	if _, err := in.Seek(0, io.SeekStart); err != nil {
		c.skip(path, "unreadable")
		return
	}

	// Copy to a temporary name while hashing, then keep it under its final
	// name or drop it as a duplicate.
	tmp, err := os.CreateTemp(c.dest, ".partial-*")
	if err != nil {
		c.skip(path, "cannot write the bundle")
		return
	}
	hash := sha256.New()
	written, err := io.Copy(io.MultiWriter(tmp, hash), io.LimitReader(in, maxWallpaperFileBytes+1))
	closeErr := tmp.Close()
	if err != nil || closeErr != nil || written > maxWallpaperFileBytes || written == 0 {
		os.Remove(tmp.Name())
		c.skip(path, "copy failed")
		return
	}
	sum := hex.EncodeToString(hash.Sum(nil))
	if c.stock[sum] {
		os.Remove(tmp.Name())
		c.report.Stock++
		return
	}
	if c.seen[sum] {
		os.Remove(tmp.Name())
		c.report.Duplicates++
		return
	}
	display := wallpaperDisplayName(path)
	name := wallpaperFileName(display, sum, ext)
	if err := os.Rename(tmp.Name(), filepath.Join(c.dest, name)); err != nil {
		os.Remove(tmp.Name())
		c.skip(path, "cannot write the bundle")
		return
	}
	c.seen[sum] = true
	c.report.Bytes += written
	c.report.Collected = append(c.report.Collected, slurp.Wallpaper{File: name, Name: display, Source: source})
}

// dir walks one candidate folder, in name order, no deeper than
// maxWallpaperDirDepth, never through a link or junction.
func (c *wallpaperCollector) dir(path, source string, depth int) {
	if underDir(path, c.in.WindowsDir) {
		return
	}
	if strings.HasPrefix(path, `\\`) || strings.HasPrefix(path, "//") {
		c.skip(path, "network path")
		return
	}
	if depth == 0 {
		info, err := os.Lstat(path)
		if err != nil || !info.IsDir() {
			return
		}
		if !linkFree(path) {
			c.skip(path, "link, junction or not a regular file")
			return
		}
	}
	entries := listDir(path)
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
	for _, entry := range entries {
		if c.visits >= maxWallpaperVisits {
			return
		}
		c.visits++
		child := filepath.Join(path, entry.Name())
		switch {
		case entry.Type().IsRegular():
			c.file(child, source, false)
		case entry.IsDir() && entry.Type()&fs.ModeType == fs.ModeDir:
			if depth+1 < maxWallpaperDirDepth {
				c.dir(child, source, depth+1)
			}
		}
	}
}

// collectWallpapers copies every user-added wallpaper in.Profile's Windows
// knows about into dest, deduplicated by content and bounded by the caps.
// It never fails: what it cannot take is in the report's Skipped list.
func collectWallpapers(in wallpaperInputs, dest string) wallpaperReport {
	c := &wallpaperCollector{in: in, dest: dest, seen: map[string]bool{}, visited: map[string]bool{},
		stock: stockWallpaperHashes(in.WindowsDir)}
	for _, candidate := range wallpaperCandidates(in) {
		if candidate.Dir {
			c.dir(candidate.Path, candidate.Source, 0)
		} else {
			c.file(candidate.Path, candidate.Source, true)
		}
	}
	return c.report
}

// stockWallpaperHashes hashes the images Windows ships in
// <WindowsDir>\Web (desktop, 4K and lock-screen wallpapers), so a cached or
// copied stock image is not taken for one the user added. Bounded like a
// collection; errors give fewer hashes.
func stockWallpaperHashes(windowsDir string) map[string]bool {
	out := map[string]bool{}
	if windowsDir == "" {
		return out
	}
	root := filepath.Join(nativePath(windowsDir), slurp.SystemWebDir)
	files := 0
	_ = filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || files >= maxWallpaperFiles {
			return fs.SkipDir
		}
		if !entry.Type().IsRegular() {
			return nil
		}
		info, err := entry.Info()
		if err != nil || info.Size() == 0 || info.Size() > maxWallpaperFileBytes {
			return nil
		}
		f, err := os.Open(path)
		if err != nil {
			return nil
		}
		defer f.Close()
		hash := sha256.New()
		if _, err := io.Copy(hash, f); err == nil {
			out[hex.EncodeToString(hash.Sum(nil))] = true
			files++
		}
		return nil
	})
	return out
}

// summary is the one-line log of a collection.
func (r wallpaperReport) summary() string {
	return fmt.Sprintf("%d wallpapers (%d bytes) collected, %d duplicates, %d stock Windows images, %d skipped",
		len(r.Collected), r.Bytes, r.Duplicates, r.Stock, len(r.Skipped))
}
