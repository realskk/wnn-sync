# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Host path regression: tilde must refer to HOME, independent of cwd."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'client/build-helpers.py'
if not SCRIPT.exists():
    SCRIPT = ROOT / 'packaging/public-tools/build-helpers.py'
spec = importlib.util.spec_from_file_location('helper_builder', SCRIPT)
builder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(builder)


class HelperBuildPathTests(unittest.TestCase):
    def setUp(self):
        base = Path.home() / 'tmp/codex'
        base.mkdir(parents=True, exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(prefix='helper-path-test-', dir=base)
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        self.home = self.work / 'home'
        self.home.mkdir()
        self.source = self.work / 'source'
        self.source.mkdir()
        manifest = json.dumps(dict(kind='wnn-sync-unified-client', contains_host_state=False, files={})).encode()
        (self.source / 'manifest.json').write_bytes(manifest)
        self.platform = 'regression-platform'
        self.key = hashlib.sha256(manifest + b'\0' + self.platform.encode()).hexdigest()
        self.destination = self.home / '.emacs.d/wnn-sync/build' / self.key
        self.destination.mkdir(parents=True)
        (self.destination / 'ready.json').write_text(json.dumps(dict(key=self.key, platform=self.platform, files={})))

    def test_tilde_reuses_build_under_home_from_different_cwd(self):
        with patch.dict(os.environ, HOME=str(self.home)):
            result = builder.build('~/.emacs.d/wnn-sync', self.platform, root=self.source)
        self.assertEqual(result, self.destination)
        self.assertFalse((self.work / '~').exists())

    def test_absolute_path_is_unchanged(self):
        result = builder.build(self.home / '.emacs.d/wnn-sync', self.platform, root=self.source)
        self.assertEqual(result, self.destination)

    def test_tilde_does_not_bypass_symlink_refusal(self):
        (self.home / 'linked-data').symlink_to(self.home / '.emacs.d/wnn-sync', target_is_directory=True)
        with patch.dict(os.environ, HOME=str(self.home)):
            with self.assertRaisesRegex(ValueError, 'Owned local data'):
                builder.build('~/linked-data', self.platform, root=self.source)


if __name__ == '__main__':
    unittest.main()
