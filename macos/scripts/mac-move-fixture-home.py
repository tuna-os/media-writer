#!/usr/bin/env python3
"""Make a fixture macOS home folder and the export request for it.

usage: mac-move-fixture-home.py HOME REQUEST.json

The home has one or more files for each exporter category, in the places
macOS keeps them. The request selects every category, as the person would
in the category list. The Linux import job checks the same values, so they
are data, not sentences.
"""
import json
import os
import sys

home, request_path = sys.argv[1], sys.argv[2]


def write(path, data):
    full = os.path.join(home, path)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    with open(full, "wb") as stream:
        stream.write(data if isinstance(data, bytes) else data.encode())


write("Documents/taxes.txt", "tax-return\n")
write("Documents/Projects/plan.md", "# the plan\n")
write("Documents/big.bin", os.urandom(20 * 1024 * 1024))
write("Documents/Umlaut äöü.txt", "unicode name\n")
write("Documents/.DS_Store", "finder state")
write("Desktop/note.txt", "on the desktop\n")
write("Downloads/setup.dmg", os.urandom(4096))
write("Music/song.mp3", os.urandom(8192))
write("Movies/clip.mov", os.urandom(16384))
# A tiny valid JPEG header is enough: the importers never decode it.
write("Pictures/wallpaper.jpg", b"\xff\xd8\xff\xe0" + os.urandom(2048) + b"\xff\xd9")
write("Pictures/cat.jpg", b"\xff\xd8\xff\xe0" + os.urandom(1024) + b"\xff\xd9")
support = "Library/Application Support"
write(f"{support}/Firefox/profiles.ini",
      "[Install4F96D1932A9F858E]\nDefault=Profiles/abc123.default-release\nLocked=1\n\n"
      "[Profile0]\nName=default-release\nIsRelative=1\nPath=Profiles/abc123.default-release\nDefault=1\n\n"
      "[General]\nStartWithLastProfile=1\nVersion=2\n")
write(f"{support}/Firefox/installs.ini", "[4F96D1932A9F858E]\nDefault=Profiles/abc123.default-release\nLocked=1\n")
write(f"{support}/Firefox/Profiles/abc123.default-release/places.sqlite", os.urandom(65536))
write(f"{support}/Firefox/Profiles/abc123.default-release/logins.json", '{"logins":[]}\n')
write(f"{support}/Firefox/Profiles/abc123.default-release/prefs.js", 'user_pref("browser.startup.page", 3);\n')
bookmarks = {
    "checksum": "",
    "roots": {
        "bookmark_bar": {"children": [{"name": "TunaOS", "type": "url", "url": "https://tunaos.org/"}],
                         "name": "Bookmarks bar", "type": "folder"},
        "other": {"children": [], "name": "Other bookmarks", "type": "folder"},
        "synced": {"children": [], "name": "Mobile bookmarks", "type": "folder"},
    },
    "version": 1,
}
write(f"{support}/Google/Chrome/Default/Bookmarks", json.dumps(bookmarks, indent=2))
write(f"{support}/Google/Chrome/Default/History", os.urandom(32768))
write("Library/Fonts/FixtureSans.ttf", os.urandom(4096))
write("Applications/Firefox.app/Contents/Info.plist",
      '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict>'
      "<key>CFBundleIdentifier</key><string>org.mozilla.firefox</string>"
      "<key>CFBundleName</key><string>Firefox</string>"
      "<key>CFBundleShortVersionString</key><string>133.0</string></dict></plist>\n")

request = {
    "home": home,
    "userName": "mover",
    "categories": ["files", "firefox", "chrome", "fonts", "look", "wifi", "identity", "apps"],
    "look": {"wallpaper": os.path.join(home, "Pictures/wallpaper.jpg"), "darkMode": True, "accentColor": 3},
    "identity": {"fullName": "Mo Ver", "locale": "de_DE", "timezone": "Europe/Berlin", "keyboardLayout": "de"},
    # D8: on a real Mac this comes from the keychain after one prompt.
    "wifi": {"ssid": "TunaMove Test", "security": "wpa2-personal", "password": "fixture-pass-123"},
    "applicationFolders": [os.path.join(home, "Applications")],
    "mode": "copy-in",
}
with open(request_path, "w") as stream:
    json.dump(request, stream, indent=2)
