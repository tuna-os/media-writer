#!/usr/bin/env python3
"""Stage 4 of "Replace Windows" (#35) in the Linux app (wootc-go-native-gui).

The dialog follows #35 decision 2: one AdwAlertDialog that lists what goes
and what stays, with the destructive button off until the person ticks the
acknowledgement. These tests run the app's engine wrapper against a fake
`wootc-graduate` and check the dialog wiring without a display.

Run: python3 tests/unit/test_go_native_remove_windows.py
"""
import importlib.machinery
import importlib.util
import json
from pathlib import Path
import re
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
GUI = ROOT / 'payload/migration/wootc-go-native-gui'
loader = importlib.machinery.SourceFileLoader('gonative', str(GUI))
spec = importlib.util.spec_from_loader('gonative', loader)
gui = importlib.util.module_from_spec(spec)
loader.exec_module(gui)


class FakeEngine:
    def __init__(self, test):
        self.dir = Path(tempfile.mkdtemp())
        test.addCleanup(lambda: __import__('shutil').rmtree(self.dir, ignore_errors=True))
        self.bin = self.dir / 'wootc-graduate'
        self.log = self.dir / 'calls'

    def script(self, status_json='{}', run_exit=0, stderr=''):
        self.bin.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "' + str(self.log) + '"\n'
                            'case "$2" in\n'
                            '  status) printf \'%s\\n\' \'' + status_json + '\' ;;\n'
                            '  run) echo "' + stderr + '" >&2; exit ' + str(run_exit) + ' ;;\n'
                            'esac\n')
        self.bin.chmod(0o755)
        return str(self.bin)


class RemoveWindowsTests(unittest.TestCase):
    def test_status_is_read_from_the_engine(self):
        fake = FakeEngine(self)
        eng = gui.GoNativeEngine(pkexec=False)
        status = {'offered': True, 'stage': '', 'reasons': [], 'bridged': ['/var/home/alice/Documents']}
        self.assertEqual(eng.remove_windows_status(fake.script(json.dumps(status))), status)
        self.assertIsNone(eng.remove_windows_status(str(fake.dir / 'absent')))
        self.assertIsNone(eng.remove_windows_status(fake.script('not json')))

    def test_run_confirms_and_asks_for_restarts(self):
        fake = FakeEngine(self)
        eng = gui.GoNativeEngine(pkexec=False)
        self.assertTrue(eng.remove_windows(fake.script(run_exit=10)))
        self.assertIn('remove-windows run --confirm --reboot', fake.log.read_text())
        self.assertFalse(eng.remove_windows(fake.script(run_exit=0)))
        with self.assertRaises(RuntimeError) as refused:
            eng.remove_windows(fake.script(run_exit=3, stderr='remove-windows: refused: C: is in use'))
        self.assertIn('C: is in use', str(refused.exception))
        # A busy folder reaches the person as the plain sentence alone.
        busy = 'the refusal for the person'
        with self.assertRaises(RuntimeError) as held:
            eng.remove_windows(fake.script(run_exit=3, stderr='remove-windows: refused: ' + busy))
        self.assertEqual(str(held.exception), busy)
        with self.assertRaises(RuntimeError) as failed:
            eng.remove_windows(fake.script(run_exit=1, stderr='remove-windows: copy Music of alice: boom'))
        self.assertIn('copy Music of alice', str(failed.exception))

    def test_the_dialog_lists_what_goes_and_what_stays(self):
        text = gui.remove_windows_text({'bridged': ['/var/home/alice/Documents', '/var/home/alice/Pictures']})
        for key in ('heading', 'body', 'acknowledge', 'remove'):
            self.assertTrue(text[key])
        self.assertIn('Documents, Pictures', text['body'])
        self.assertNotIn('Documents, Pictures', gui.remove_windows_text({})['body'])

    def test_progress_line_only_for_a_started_removal(self):
        self.assertIsNone(gui.remove_windows_progress(None))
        self.assertIsNone(gui.remove_windows_progress({'stage': ''}))
        self.assertTrue(gui.remove_windows_progress({'stage': 'var-armed'}))
        self.assertNotEqual(gui.remove_windows_progress({'stage': 'done'}),
                            gui.remove_windows_progress({'stage': 'var-armed'}))

    def test_the_destructive_button_waits_for_the_acknowledgement(self):
        src = GUI.read_text()
        body = src[src.index('def confirm_remove_windows'):src.index('def run_remove_windows')]
        self.assertIn('Adw.AlertDialog(', body)
        self.assertIn('set_response_appearance("remove", Adw.ResponseAppearance.DESTRUCTIVE)', body)
        self.assertIn('set_response_enabled("remove", False)', body)
        self.assertRegex(body, r'toggled.*set_response_enabled\("remove", c\.get_active\(\)\)')
        self.assertIn('set_close_response("cancel")', body)
        self.assertIsNone(re.search(r'Entry\(|hold', body), 'no typed word and no hold-to-confirm')

    def test_polkit_runs_only_the_installed_engine(self):
        policy = (ROOT / 'payload/migration/org.tunaos.wootc.policy').read_text()
        action = policy[policy.index('org.tunaos.wootc.remove-windows'):]
        action = action[:action.index('</action>')]
        self.assertIn('/var/usrlocal/bin/wootc-graduate', action)
        self.assertIn('<allow_active>auth_admin</allow_active>', action)


if __name__ == '__main__':
    unittest.main()
