#!/usr/bin/env python3
"""Exercise release preflight failures without signing keys or network access."""
import os
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class ReleasePreflight(unittest.TestCase):
    def run_release(self, *args, **env):
        # Never inherit credentials or load personal zsh startup files.
        env.update(PATH=os.environ['PATH'], ZDOTDIR='/var/empty')
        result = subprocess.run([ROOT / 'scripts/release.sh', *args], cwd=ROOT, env=env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        return result.stderr

    def test_missing_identity(self):
        self.assertIn('Missing Developer ID', self.run_release())

    def test_missing_notarization_credentials(self):
        self.assertIn('Missing Apple ID', self.run_release(SOTTO_SIGNING_IDENTITY='Developer ID Application: Test'))

    def test_notarization_rejects_adhoc_identity(self):
        self.assertIn('Release requires a Developer ID', self.run_release(
            SOTTO_SIGNING_IDENTITY='-', APPLE_ID='test', APPLE_TEAM_ID='test', APPLE_APP_PASSWORD='test'))

    def test_tag_mismatch(self):
        self.assertIn('tag does not match VERSION', self.run_release(
            SOTTO_SIGNING_IDENTITY='Developer ID Application: Test', APPLE_ID='test',
            APPLE_TEAM_ID='test', APPLE_APP_PASSWORD='test', RELEASE_TAG='invalid-tag'))

    def test_explicit_adhoc_mode_needs_no_apple_credentials(self):
        self.assertIn('tag does not match VERSION', self.run_release('--adhoc', RELEASE_TAG='invalid-tag'))

    def test_unknown_release_mode_fails(self):
        self.assertIn('Usage:', self.run_release('--unknown'))

    def test_optimized_python_rejects_wrong_bundle_version(self):
        with tempfile.TemporaryDirectory() as directory:
            contents = Path(directory) / 'Contents'
            contents.mkdir()
            (contents / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleShortVersionString': 'invalid'}))
            result = subprocess.run([sys.executable, '-O', ROOT / 'scripts/check-bundle.py', directory],
                                    capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('VERSION mismatch', result.stderr)


if __name__ == '__main__':
    unittest.main()
