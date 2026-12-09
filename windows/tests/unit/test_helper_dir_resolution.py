#!/usr/bin/env python3
"""Python callers find wootc helpers where /usr/local is a real directory.

Run 47467283463 (yellowfin:gnome): the deployer installs every helper in
/var/usrlocal/bin, but that image ships a real /usr/local directory, so a
lookup by bare name found nothing. Each test builds a fake root: a real, empty
usr/local/bin on PATH and the helpers only in var/usrlocal/bin
(WOOTC_HELPER_DIR).
"""
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
MIG = ROOT / "payload" / "migration"


def load(path, name):
    loader = importlib.machinery.SourceFileLoader(name, str(path))
    spec = importlib.util.spec_from_loader(name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


class FakeRoot(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        base = Path(self.temp.name)
        self.path_dir = base / "usr/local/bin"
        self.helper_dir = base / "var/usrlocal/bin"
        self.path_dir.mkdir(parents=True)
        self.helper_dir.mkdir(parents=True)
        self.base = base
        self.env = mock.patch.dict(os.environ, {
            "PATH": f"{self.path_dir}{os.pathsep}/usr/bin{os.pathsep}/bin",
            "WOOTC_HELPER_DIR": str(self.helper_dir)})
        self.env.start()

    def tearDown(self):
        self.env.stop()
        self.temp.cleanup()

    def helper(self, name, body="#!/bin/sh\nexit 0\n", where=None):
        path = (where or self.helper_dir) / name
        path.write_text(body)
        path.chmod(0o755)
        return path


class ImportSafety(FakeRoot):
    def test_helper_found_only_in_the_install_directory(self):
        safety = load(MIG / "lib/wootc_import_safety.py", "wootc_import_safety_t")
        installed = self.helper("wootc-detect-apps")
        self.assertEqual(safety.helper_path("wootc-detect-apps"), str(installed))

    def test_helper_on_path_keeps_precedence(self):
        safety = load(MIG / "lib/wootc_import_safety.py", "wootc_import_safety_t2")
        self.helper("wootc-detect-apps")
        on_path = self.helper("wootc-detect-apps", where=self.path_dir)
        self.assertEqual(safety.helper_path("wootc-detect-apps"), str(on_path))

    def test_external_import_runs_helpers_by_resolved_path(self):
        source = (MIG / "lib/wootc_import_safety.py").read_text()
        self.assertIn("subprocess.run([helper_path(helpers[category])", source)


class PluginImportResult(FakeRoot):
    def test_plugin_runs_a_helper_found_only_in_the_install_directory(self):
        marker = self.base / "invoked"
        self.helper("wootc-wifi-bridge", f"#!/bin/sh\n: > '{marker}'\nexit 0\n")
        state = self.base / "state"
        state.mkdir()
        env = {**os.environ, "WOOTC_STATE_DIR": str(state)}
        subprocess.run([sys.executable, str(MIG / "plugins.d/import-result.py"),
                        "--state-dir", str(state), "wootc-wifi-bridge"],
                       env=env, check=False, capture_output=True)
        self.assertTrue(marker.exists(), "the plugin reported the helper unavailable")


class BrowserDetect(FakeRoot):
    def test_detector_found_only_in_the_install_directory(self):
        # Installed layout: plugins under var/usrlocal/lib/wootc, the detector
        # in var/usrlocal/bin, so the bundled sibling lookup misses.
        plugin = self.base / "var/usrlocal/lib/wootc/plugins.d/browsers/bin"
        plugin.mkdir(parents=True)
        (plugin / "detect").write_text((MIG / "plugins.d/browsers/bin/detect").read_text())
        self.helper("wootc-detect-apps", "#!/bin/sh\necho DETECTED \"$@\"\n")
        out = subprocess.run([sys.executable, str(plugin / "detect")],
                             capture_output=True, text=True, check=False)
        self.assertIn("DETECTED --detect-browsers", out.stdout, out.stderr)


class PrinterChooser(FakeRoot):
    def setUp(self):
        super().setUp()
        self.importer = load(MIG / "wootc-printer-import", "wootc_printer_import_t")
        self.selection = self.base / "migration-selection.json"
        self.sel_env = mock.patch.dict(os.environ, {"WOOTC_SELECTION": str(self.selection)})
        self.sel_env.start()

    def tearDown(self):
        self.sel_env.stop()
        super().tearDown()

    def select_off(self, category):
        self.selection.write_text(json.dumps(
            {"version": 1, "selection": {"Docker": {category: {"on": False, "items": {}}}}}))

    def test_opt_out_from_a_chooser_found_only_in_the_install_directory(self):
        (self.helper_dir / "wootc-selection").symlink_to(MIG / "wootc-selection")
        self.select_off("printers")
        self.assertFalse(self.importer.chooser_allows("alice"))

    def test_missing_chooser_with_recorded_choices_fails_closed(self):
        self.select_off("office")
        self.assertFalse(self.importer.chooser_allows("alice"))

    def test_missing_chooser_without_recorded_choices_migrates(self):
        self.assertTrue(self.importer.chooser_allows("alice"))


class GuiEngines(unittest.TestCase):
    def test_every_gui_resolves_its_engine_through_the_helper_directory(self):
        for gui, helper in (("wootc-import-gui", "wootc-import"),
                            ("wootc-manifest-gui", "wootc-manifest"),
                            ("wootc-user-gui", "wootc-identity"),
                            ("wootc-go-native-gui", "wootc-go-native")):
            with self.subTest(gui=gui):
                source = (MIG / gui).read_text()
                self.assertRegex(source, r'os\.environ\.get\("WOOTC_[A-Z_]+_BIN", helper_path\("%s"\)\)'
                                 % re.escape(helper))
                self.assertIn('"WOOTC_HELPER_DIR", "/var/usrlocal/bin"', source)


if __name__ == "__main__":
    unittest.main()
