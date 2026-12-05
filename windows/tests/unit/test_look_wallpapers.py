#!/usr/bin/env python3
"""Windows wallpapers -> Linux wallpaper picker (wootc_import_safety.py wallpapers).

Run with: python3 tests/unit/test_look_wallpapers.py
Real files in a temporary home and slurp bundle; only the account lookup is
replaced. No desktop session runs, so this proves the files and the GNOME
picker list, not what a picker draws.
"""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location(
    'wootc_import_safety', ROOT / 'payload/migration/lib/wootc_import_safety.py')
safety = importlib.util.module_from_spec(spec)
spec.loader.exec_module(safety)

JPEG = b'\xff\xd8\xff\xe0'
PNG = b'\x89PNG\r\n\x1a\n'


class LookWallpapers(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.base = Path(temporary.name).resolve()
        self.home_path = self.base / 'home'
        self.home_path.mkdir()
        self.slurp = self.base / 'slurp'
        (self.slurp / 'wallpapers').mkdir(parents=True)
        self.account = SimpleNamespace(pw_dir=str(self.home_path), pw_uid=os.geteuid(),
                                       pw_gid=os.getegid(), pw_name='fixture')
        self.home = safety.Home(self.account)
        self.addCleanup(self.home.close)

    def bundle(self, images, extra=()):
        entries = []
        for name, content, display in images:
            (self.slurp / 'wallpapers' / name).write_bytes(content)
            entries.append({'file': name, 'name': display, 'source': 'history'})
        entries.extend(extra)
        (self.slurp / 'slurp.json').write_text(json.dumps({'wallpaper': 'wallpaper.jpg', 'wallpapers': entries}))

    def listed(self):
        tree = ET.parse(self.home_path / safety.GNOME_WALLPAPER_LIST)
        return {w.findtext('filename'): w.findtext('name') for w in tree.getroot().iter('wallpaper')}

    def test_gnome_copies_each_image_and_lists_it_for_the_picker(self):
        self.bundle([('beach-0123456789ab.jpg', JPEG + b'beach', 'Beach & Sun'),
                     ('peak-ba9876543210.png', PNG + b'peak', 'Peak')])
        result = safety.wallpapers(self.home, self.slurp, 'gnome')
        self.assertEqual(result['status'], 'success', result)
        listed = self.listed()
        self.assertEqual(len(listed), 2)
        for filename, name in listed.items():
            path = Path(filename)
            self.assertTrue(path.is_absolute())
            self.assertEqual(path.parent, self.home_path / safety.GNOME_WALLPAPER_DIR)
            self.assertEqual(path.read_bytes(), (self.slurp / 'wallpapers' / path.name).read_bytes())
            self.assertEqual(path.stat().st_uid, os.geteuid())
        self.assertIn('Beach & Sun', listed.values())
        for directory in ('.local', '.local/share', safety.GNOME_WALLPAPER_DIR,
                          '.local/share/gnome-background-properties'):
            self.assertEqual((self.home_path / directory).stat().st_uid, os.geteuid(), directory)
        # A second run (a re-login before the marker) changes nothing.
        again = safety.wallpapers(self.home, self.slurp, 'gnome')
        self.assertEqual(again['migrated'], [])
        self.assertEqual(len(again['alreadyPresent']), 3)

    def test_kde_uses_the_plasma_wallpaper_folder_and_no_gnome_list(self):
        self.bundle([('beach-0123456789ab.jpg', JPEG + b'beach', 'Beach')])
        result = safety.wallpapers(self.home, self.slurp, 'kde')
        self.assertEqual(result['status'], 'success', result)
        self.assertEqual((self.home_path / safety.KDE_WALLPAPER_DIR / 'beach-0123456789ab.jpg').read_bytes(),
                         JPEG + b'beach')
        self.assertFalse((self.home_path / safety.GNOME_WALLPAPER_LIST).exists())

    def test_unsafe_names_and_mismatched_content_are_not_copied(self):
        (self.base / 'secret.jpg').write_bytes(JPEG + b'secret')
        (self.slurp / 'wallpapers' / 'link-0123456789ab.jpg').symlink_to(self.base / 'secret.jpg')
        self.bundle([('fake-0123456789ab.png', b'MZ not an image', 'Fake'),
                     ('ok-0123456789ab.jpg', JPEG + b'ok', 'Ok')],
                    extra=[{'file': '../secret.jpg', 'name': 'x'}, {'file': '.hidden.jpg', 'name': 'x'},
                           {'file': 'run.sh', 'name': 'x'}, {'file': 'link-0123456789ab.jpg', 'name': 'x'},
                           {'file': 42}, 'not-an-object'])
        result = safety.wallpapers(self.home, self.slurp, 'gnome')
        placed = sorted(p.name for p in (self.home_path / safety.GNOME_WALLPAPER_DIR).iterdir())
        self.assertEqual(placed, ['ok-0123456789ab.jpg'])
        self.assertEqual(len(self.listed()), 1)
        self.assertEqual(len(result['skipped']), 4, result)
        self.assertEqual(len(result['failed']), 1, result)  # the symlinked source

    def test_a_linked_destination_folder_is_refused(self):
        outside = self.base / 'outside'
        outside.mkdir()
        (self.home_path / '.local/share').mkdir(parents=True)
        (self.home_path / '.local/share/backgrounds').symlink_to(outside)
        self.bundle([('beach-0123456789ab.jpg', JPEG + b'beach', 'Beach')])
        result = safety.wallpapers(self.home, self.slurp, 'gnome')
        self.assertEqual(result['status'], 'failed', result)
        self.assertEqual(list(outside.iterdir()), [])
        self.assertFalse((self.home_path / safety.GNOME_WALLPAPER_LIST).exists())

    def test_a_users_own_file_is_never_replaced(self):
        mine = self.home_path / safety.GNOME_WALLPAPER_DIR / 'beach-0123456789ab.jpg'
        mine.parent.mkdir(parents=True)
        mine.write_bytes(b'my own')
        self.bundle([('beach-0123456789ab.jpg', JPEG + b'beach', 'Beach')])
        result = safety.wallpapers(self.home, self.slurp, 'gnome')
        self.assertEqual(mine.read_bytes(), b'my own')
        self.assertEqual(result['preserved'], [safety.GNOME_WALLPAPER_DIR + '/beach-0123456789ab.jpg'])
        self.assertFalse((self.home_path / safety.GNOME_WALLPAPER_LIST).exists())

    def test_caps_hold_on_the_linux_side(self):
        self.bundle([(f'w{i}-0123456789ab.jpg', JPEG + bytes([i]), f'W{i}') for i in range(5)])
        with patch.object(safety, 'WALLPAPER_MAX_FILES', 2):
            result = safety.wallpapers(self.home, self.slurp, 'gnome')
        self.assertEqual(len(self.listed()), 2)
        self.assertEqual(len(result['skipped']), 3)
        with patch.object(safety, 'WALLPAPER_MAX_BYTES', 1):
            other = safety.wallpapers(safety.Home(self.account), self.slurp, 'kde')
        self.assertEqual(other['migrated'], [])

    def test_no_wallpapers_key_changes_nothing(self):
        (self.slurp / 'slurp.json').write_text(json.dumps({'darkMode': 'true'}))
        result = safety.wallpapers(self.home, self.slurp, 'gnome')
        self.assertEqual(result['status'], 'unchanged')
        self.assertFalse((self.home_path / '.local').exists())

    def test_cli_runs_as_the_current_user(self):
        self.bundle([('beach-0123456789ab.jpg', JPEG + b'beach', 'Beach')])
        out = io.StringIO()
        with patch.object(safety.pwd, 'getpwuid', lambda uid: self.account), \
                patch.object(sys, 'argv', ['wootc_import_safety.py', 'wallpapers', '--slurp', str(self.slurp),
                                           '--desktop', 'GNOME']), \
                contextlib.redirect_stdout(out):
            rc = safety.main()
        self.assertEqual(rc, 0, out.getvalue())
        self.assertEqual(json.loads(out.getvalue())['status'], 'success')
        self.assertEqual(len(self.listed()), 1)


if __name__ == '__main__':
    unittest.main()
