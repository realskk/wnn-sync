# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Pinned download/extraction boundaries; no network or installed client access."""
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'packaging/public-tools/fetch-client.py'
if not SCRIPT.exists():
    SCRIPT = ROOT / 'tools/fetch-client.py'
spec = importlib.util.spec_from_file_location('release_fetch', SCRIPT)
fetch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fetch)


class ReleaseFetchTests(unittest.TestCase):
    def setUp(self):
        base = Path.home() / 'tmp/codex'
        base.mkdir(parents=True, exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(dir=base, prefix='wnn-fetch-test-')
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)

    def archive(self, entries):
        archive = self.work / 'client.tar'
        with tarfile.open(archive, 'w') as tar:
            for name, data, kind in entries:
                info = tarfile.TarInfo(name)
                info.type = kind
                info.size = len(data) if kind == tarfile.REGTYPE else 0
                tar.addfile(info, io.BytesIO(data) if info.isfile() else None)
        return archive

    def sources(self, version='0.12.0'):
        source = b'; update entry\n'
        manifest = dict(package_version=version, kind='wnn-sync-unified-client',
                        contains_host_state=False,
                        files={'wnn-sync-pkg.el': hashlib.sha256(source).hexdigest()})
        return [('wnn-sync-0.12.0/wnn-sync-pkg.el', source, tarfile.REGTYPE),
                ('wnn-sync-0.12.0/manifest.json', json.dumps(manifest).encode(), tarfile.REGTYPE)]

    def test_checked_sources(self):
        root = fetch.unpack(self.archive(self.sources()), self.work, '0.12.0')
        self.assertEqual((root / 'wnn-sync-pkg.el').read_bytes(), b'; update entry\n')
        self.assertEqual((root / 'wnn-sync-pkg.el').stat().st_mode & 0o777, 0o600)

    def test_links_traversal_duplicate_and_wrong_root_rejected_before_extract(self):
        for entry in [('wnn-sync-0.12.0/link', b'', tarfile.SYMTYPE),
                      ('wnn-sync-0.12.0/../outside', b'x', tarfile.REGTYPE),
                      ('other/wnn-sync-pkg.el', b'x', tarfile.REGTYPE),
                      self.sources()[0]]:
            with self.subTest(entry=entry):
                with self.assertRaises(ValueError):
                    fetch.unpack(self.archive(self.sources() + [entry]), self.work, '0.12.0')
                self.assertFalse((self.work / 'wnn-sync-0.12.0').exists())

    def test_manifest_version_and_inventory(self):
        with self.assertRaisesRegex(ValueError, 'identity'):
            fetch.unpack(self.archive(self.sources('0.11.0')), self.work, '0.12.0')

    def test_changed_member_rejected(self):
        entries = self.sources()
        entries[0] = (entries[0][0], b'changed', tarfile.REGTYPE)
        with self.assertRaisesRegex(ValueError, 'manifest'):
            fetch.unpack(self.archive(entries), self.work, '0.12.0')

    def test_bad_version_or_digest_never_downloads(self):
        with patch.object(fetch, 'download') as download:
            for version, digest in [('latest', '0' * 64), ('0.12.0', 'wrong')]:
                with self.assertRaises(ValueError):
                    fetch.fetch(version, digest)
            download.assert_not_called()

    def test_pinned_checksum_mismatch_never_downloads_archive(self):
        def download(url, destination, limit):
            destination.write_text('f' * 64 + '  wnn-sync-0.12.0.tar\n')
        with patch.object(fetch, 'download', side_effect=download) as mocked:
            with self.assertRaisesRegex(ValueError, 'pinned'):
                fetch.fetch('0.12.0', '0' * 64)
            self.assertEqual(mocked.call_count, 1)
