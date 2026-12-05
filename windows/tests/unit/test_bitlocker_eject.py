"""Exercise the installer-ISO eject before the BitLocker fixture's TPM enrollment."""
import json
import os
import pathlib
import subprocess
import tempfile
import unittest

E2E = pathlib.Path(__file__).parents[1] / 'e2e'
SOURCE = (E2E / 'run-e2e.sh').read_text()
FUNCTION = (E2E / 'lib/fixture-bitlocker.sh').read_text()

FAKE_RUNTIME = r'''#!/bin/bash
# Fake container runtime: answer the listing, the copy and the helper call.
printf '%s\n' "$*" >> "$FAKE_DIR/calls"
case "$*" in
    cp\ *) exit 0 ;;
    *'/storage/*.iso'*) printf '%s' "$FAKE_LISTING"; exit 0 ;;
    *wootc-optical-media.py*) printf '%s\n' "$FAKE_RECEIPT"; exit "$FAKE_RC" ;;
esac
exit 99
'''

EMPTY = {'device': 'cd', 'qdev': '/machine/peripheral-anon/device[0]', 'type': 'ide-cd', 'bootIndex': 9, 'medium': None}
INSERTED = dict(EMPTY, medium='/storage/win11x64.iso')
GOOD = {'schema': 1, 'before': [INSERTED], 'removed': [INSERTED['qdev']], 'after': [EMPTY], 'empty': True}


class Eject(unittest.TestCase):
    def run_eject(self, listing, receipt=GOOD, rc=0):
        with tempfile.TemporaryDirectory() as tmp:
            runtime = pathlib.Path(tmp) / 'fake-runtime'
            runtime.write_text(FAKE_RUNTIME)
            runtime.chmod(0o755)
            env = dict(os.environ, FAKE_DIR=tmp, FAKE_LISTING=listing, FAKE_RC=str(rc),
                       FAKE_RECEIPT=json.dumps(receipt) if isinstance(receipt, dict) else receipt)
            script = (f'DOCKER={runtime}\nCONTAINER_NAME=wootc-e2e-windows\n'
                      f'SCRIPT_DIR={E2E}\nARTIFACT_DIR={tmp}\n'
                      'info() { :; }\npass() { :; }\ninfra_fail() { echo "FAIL: $*" >&2; }\n'
                      + FUNCTION + '\nbitlocker_eject_installer_media\n')
            result = subprocess.run(['bash', '-c', script], env=env, capture_output=True, text=True, timeout=30)
            calls_file = pathlib.Path(tmp) / 'calls'
            calls = calls_file.read_text() if calls_file.exists() else ''
            return result.returncode, calls

    def test_ejects_the_installer_iso_named_in_storage(self):
        rc, calls = self.run_eject('/storage/win11x64.iso\n')
        self.assertEqual(rc, 0)
        self.assertIn('--allow /storage/win11x64.iso', calls)
        self.assertIn('/run/shm/wootc-control/qmp.sock', calls)

    def test_no_iso_means_nothing_to_eject(self):
        rc, calls = self.run_eject('')
        self.assertEqual(rc, 0)
        self.assertNotIn('wootc-optical-media.py --socket', calls)

    def test_helper_refusal_fails(self):
        self.assertEqual(self.run_eject('/storage/win11x64.iso\n', rc=1)[0], 1)

    def test_receipt_must_show_an_empty_drive(self):
        for receipt in [dict(GOOD, empty=False), dict(GOOD, after=[INSERTED]), 'not json', '']:
            with self.subTest(receipt=receipt):
                self.assertEqual(self.run_eject('/storage/win11x64.iso\n', receipt=receipt)[0], 1)

    def test_unexpected_iso_name_fails(self):
        self.assertEqual(self.run_eject('/storage/../etc/x.iso\n')[0], 1)

    def test_eject_precedes_setup_on_the_bitlocker_axis_only(self):
        call = 'if [ "${WOOTC_E2E_BITLOCKER:-off}" = on ]; then\n    bitlocker_eject_installer_media'
        self.assertIn(call, SOURCE)
        self.assertLess(SOURCE.index(call), SOURCE.index('step "Starting OEM setup through QGA..."'))
        self.assertLess(SOURCE.index(call), SOURCE.index('bitlocker_prepare_fixture 1800 || exit 1'))
        # After the base-image save and snapshot priming, so cached images keep their state.
        self.assertLess(SOURCE.index('prime_snapshot || exit 1'), SOURCE.index(call))


if __name__ == '__main__':
    unittest.main()
