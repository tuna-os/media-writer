//go:build windows

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/tuna-os/wootc/slurp"
)

// collectWifi exports the user's saved Wi-Fi profiles (with cleartext keys) to
// C:\wootc\install\wifi\ so the deployed Linux system can recreate them as
// NetworkManager connections on first boot (SPEC §4.6). Requires admin; the
// transient export is shredded on the Linux side right after import. Best-
// effort — a machine with no Wi-Fi, or an export failure, never fails install.
func collectWifi() error {
	wifiDir := filepath.Join(wootcDir(), "install", "wifi")
	if err := os.MkdirAll(wifiDir, 0o700); err != nil {
		return err
	}
	// netsh writes one <profile>.xml per saved network; key=clear embeds the
	// PSK so NetworkManager can reuse it. Enterprise profiles export too but
	// the Linux bridge detects and skips them.
	_, err := runPowerShellOutput(fmt.Sprintf(
		`netsh wlan export profile key=clear folder="%s" | Out-Null`, wifiDir))
	return err
}

// collectPrinters records every Windows printer and how it is connected in
// <storage root>\wootc\install\printers.json (SPEC §4.6). The Linux importer
// sets the network ones up as driverless IPP queues and reports the rest; no
// driver is ever copied. Best-effort — a stopped print spooler or a PC with no
// printers never fails the install.
func collectPrinters() error {
	out, err := runPowerShellOutput(printerInventoryScript)
	if err != nil {
		return fmt.Errorf("printer inventory: %w: %s", err, strings.TrimSpace(out))
	}
	m, err := printersFromInventory([]byte(out))
	if err != nil {
		return err
	}
	dir := filepath.Join(wootcDir(), "install")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	data, err := marshalJSON(m)
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(dir, "printers.json"), data, 0o644)
}

// collectLook gathers the user's Windows look (wallpaper, dark mode,
// accent color, timezone) into C:\wootc\install\slurp\slurp.json (a
// slurp.Look, the type the shared slurp module owns) for the target
// system's wootc-apply-look (SPEC §4.4, Windows-Style Mode). Best-effort:
// a machine with a slideshow wallpaper or odd registry state must never
// fail the install.
func collectLook() error {
	slurpDir := filepath.Join(wootcDir(), "install", "slurp")
	if err := os.MkdirAll(slurpDir, 0o755); err != nil {
		return err
	}

	var look slurp.Look

	// Wallpaper: TranscodedWallpaper is the currently-rendered image even
	// when the source was a slideshow; fall back to the WallPaper value.
	wp, _ := runPowerShellOutput(`(Get-ItemProperty 'HKCU:\Control Panel\Desktop' -ErrorAction SilentlyContinue).WallPaper`)
	wp = strings.TrimSpace(wp)
	transcoded := filepath.Join(os.Getenv("APPDATA"), filepath.FromSlash(slurp.RoamingTranscodedWallpaper))
	src := ""
	if st, err := os.Stat(transcoded); err == nil && st.Size() > 0 {
		src = transcoded
	} else if wp != "" {
		if _, err := os.Stat(wp); err == nil {
			src = wp
		}
	}
	if src != "" {
		ext := strings.ToLower(filepath.Ext(src))
		if ext == "" || ext == ".transcodedwallpaper" || src == transcoded {
			ext = ".jpg" // TranscodedWallpaper is JPEG-encoded
		}
		if err := copyFile(src, filepath.Join(slurpDir, "wallpaper"+ext)); err == nil {
			look.Wallpaper = "wallpaper" + ext
		}
	}

	// Every wallpaper the user added (history, custom themes, slideshow,
	// cached copies) for the Linux wallpaper picker. The current one above
	// stays the one wootc-apply-look makes active.
	look.Wallpapers = collectUserWallpapers(slurpDir, []string{transcoded, wp})

	// Dark mode: AppsUseLightTheme 0 = dark.
	if v, err := runPowerShellOutput(`(Get-ItemProperty 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Themes\Personalize' -ErrorAction SilentlyContinue).AppsUseLightTheme`); err == nil {
		switch strings.TrimSpace(v) {
		case "0":
			look.DarkMode = "true"
		case "1":
			look.DarkMode = "false"
		}
	}

	// Accent: DWM ColorizationColor is ARGB.
	if v, err := runPowerShellOutput(`(Get-ItemProperty 'HKCU:\SOFTWARE\Microsoft\Windows\DWM' -ErrorAction SilentlyContinue).ColorizationColor`); err == nil {
		if accent, ok := accentFromColorization(v); ok {
			look.AccentColor = accent
		}
	}

	// Timezone: record the Windows ID and map the common cases to IANA.
	if v, err := runPowerShellOutput(`(Get-TimeZone).Id`); err == nil {
		winID := strings.TrimSpace(v)
		look.WindowsTimeZoneID = winID
		if iana, ok := slurp.IANAFromWindowsZone(winID); ok {
			look.Timezone = iana
		}
	}

	// Language + keyboard layout (SPEC §4.4/§4.6 tier-1 auto-apply). The
	// primary UI language is a BCP-47 tag; derive a coarse XKB layout from it.
	if v, err := runPowerShellOutput(`(Get-WinUserLanguageList)[0].LanguageTag`); err == nil {
		tag := strings.TrimSpace(v)
		if tag != "" {
			look.Language = tag
			look.KeyboardLayout = slurp.XKBFromLanguageTag(tag)
		}
	}

	// Taskbar pins + desktop shortcuts (SPEC §4.4 Windows-Style Mode): bring
	// the user's own quick-access set over so the Linux dock/desktop feels
	// familiar. We record the resolved app name + target exe; the target maps
	// to a Linux .desktop id on first login (wootc-apply-look), only for apps
	// that actually exist on the deployed system.
	look.TaskbarApps, look.DesktopApps = collectPinnedApps()

	return marshalJSONToFile(filepath.Join(slurpDir, slurp.LookFile), look)
}

// collectPinnedApps resolves the .lnk shortcuts the user pinned to the
// taskbar and placed on the desktop, in on-screen order, to (name, exe).
// Best-effort: any COM/registry failure yields empty lists, never an error.
func collectPinnedApps() (taskbar, desktop []slurp.PinnedApp) {
	// One PowerShell pass resolves every shortcut's TargetPath via WScript.Shell
	// and prints `bucket|name|exe` lines. Taskbar order follows the shell's
	// FavoritesResolve ordering registry value when present, else file order.
	const ps = `
$ErrorActionPreference='SilentlyContinue'
$sh = New-Object -ComObject WScript.Shell
function emit($bucket,$dir){
  if(!(Test-Path $dir)){return}
  Get-ChildItem -Path $dir -Filter *.lnk -File | Sort-Object Name | ForEach-Object {
    $t = $sh.CreateShortcut($_.FullName).TargetPath
    $exe = if($t){Split-Path $t -Leaf}else{''}
    $name = $_.BaseName
    "$bucket|$name|$exe"
  }
}
emit taskbar "$env:APPDATA\Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar"
emit desktop "$env:USERPROFILE\Desktop"
emit desktop "$env:PUBLIC\Desktop"
`
	out, err := runPowerShellOutput(ps)
	if err != nil {
		return nil, nil
	}
	seen := map[string]bool{}
	for _, line := range strings.Split(out, "\n") {
		parts := strings.SplitN(strings.TrimSpace(line), "|", 3)
		if len(parts) != 3 || parts[1] == "" {
			continue
		}
		app := slurp.PinnedApp{Name: parts[1], Exe: strings.ToLower(parts[2])}
		key := parts[0] + "|" + strings.ToLower(app.Name)
		if seen[key] {
			continue
		}
		seen[key] = true
		switch parts[0] {
		case "taskbar":
			taskbar = append(taskbar, app)
		case "desktop":
			desktop = append(desktop, app)
		}
	}
	return taskbar, desktop
}

// collectUserWallpapers gathers the user-added wallpapers into
// <slurpDir>\wallpapers (collectWallpapers does the file work) and logs
// what it skipped. Best-effort: any failure gives fewer wallpapers, never
// an error.
func collectUserWallpapers(slurpDir string, current []string) []slurp.Wallpaper {
	dest := filepath.Join(slurpDir, slurp.WallpapersDir)
	// A bundle left by an earlier attempt is wootc's own; start it again.
	if err := os.RemoveAll(dest); err != nil {
		fmt.Fprintf(os.Stderr, "[wootc] wallpapers skipped: %v\n", err)
		return nil
	}
	if err := os.MkdirAll(dest, 0o755); err != nil {
		fmt.Fprintf(os.Stderr, "[wootc] wallpapers skipped: %v\n", err)
		return nil
	}
	// BackgroundHistoryPath0..4 is the recent-wallpaper list Settings shows.
	history, _ := runPowerShellOutput(`$p = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Wallpapers' -ErrorAction SilentlyContinue
if ($p) { 0..4 | ForEach-Object { $p."BackgroundHistoryPath$_" } }`)
	in := wallpaperInputs{
		Profile:        os.Getenv("USERPROFILE"),
		RoamingAppData: os.Getenv("APPDATA"),
		LocalAppData:   os.Getenv("LOCALAPPDATA"),
		WindowsDir:     os.Getenv("SystemRoot"),
		Current:        current,
	}
	for _, line := range strings.Split(history, "\n") {
		if line = strings.TrimSpace(line); line != "" {
			in.History = append(in.History, line)
		}
	}
	report := collectWallpapers(in, dest)
	fmt.Fprintf(os.Stderr, "[wootc] %s\n", report.summary())
	for i, s := range report.Skipped {
		if i == 20 {
			fmt.Fprintf(os.Stderr, "[wootc]   ... and %d more\n", len(report.Skipped)-i)
			break
		}
		fmt.Fprintf(os.Stderr, "[wootc]   wallpaper skipped: %s (%s)\n", s.Path, s.Reason)
	}
	if len(report.Collected) == 0 {
		os.Remove(dest)
	}
	return report.Collected
}
