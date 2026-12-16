# SPDX-License-Identifier: GPL-2.0-or-later
"""Source-release checks. No jserver, real HTTP or user configuration."""
import ast
import hashlib
import importlib.util
import json
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'server'))


class PublicPackageTests(unittest.TestCase):
    def test_client_manifest_matches_all_sources(self):
        root=ROOT/'client';manifest=json.loads((root/'manifest.json').read_text())
        actual={p.relative_to(root).as_posix():hashlib.sha256(p.read_bytes()).hexdigest()
                for p in root.rglob('*') if p.is_file() and p!=root/'manifest.json'
                and '__pycache__' not in p.parts and p.suffix!='.pyc'}
        self.assertEqual(actual,manifest['files'])
        self.assertIs(manifest['contains_host_state'],False)

    def test_native_sources_and_license_are_present(self):
        root=ROOT/'client'
        for name in ('helpers/sources/wnn-dic-lock.c','helpers/fixed-frequency/tools/fixed-frequency-metadata.c',
                     'wnn-sync-pkg.el','wnn-sync-build.el','build-helpers.py','COPYING','NOTICE'):
            self.assertTrue((root/name).is_file(),name)
        self.assertIn('version 2',(ROOT/'COPYING').read_text())

    def test_python_syntax_and_local_import_closure(self):
        for root in (ROOT/'server',ROOT/'client/helpers/fixed-frequency'):
            for path in root.rglob('*.py'):
                tree=ast.parse(path.read_text(),filename=str(path))
                for node in ast.walk(tree):
                    if isinstance(node,ast.ImportFrom) and node.module and node.module.startswith('wnn_'):
                        self.assertTrue((root/(node.module+'.py')).is_file(),node.module)

    def test_api_rejects_unauthenticated_request(self):
        from wnn_http import create_app
        app=create_app({'WNN_AUTH_USER':'example-account','TESTING':True})
        self.assertEqual(app.test_client().get('/').status_code,403)

    def test_api_has_no_storage_or_application_by_default(self):
        from wnn_http import create_app
        app=create_app({'TESTING':True})
        self.assertIsNone(app.config['WNN_APPLIER'])
        self.assertEqual(app.test_client().get('/').status_code,503)

    def test_release_has_one_emacs_package_root_and_no_private_data(self):
        spec=importlib.util.spec_from_file_location('public_release',ROOT/'tools/build-release.py')
        module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
        base=Path.home()/'tmp/codex';base.mkdir(parents=True,exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='wnn-public-test-',dir=base) as temp:
            output=module.build(Path(temp)/'release')
            archive=next(output.glob('*.tar'))
            with tarfile.open(archive) as tar:
                names=tar.getnames()
            self.assertEqual(len({n.split('/')[0] for n in names}),1)
            self.assertTrue(any(n.endswith('/wnn-sync-pkg.el') for n in names))
            self.assertFalse(any(n.endswith(('.dic','.fzk','.db','.sqlite3','.bin')) for n in names))
            self.assertTrue((output/'SHA256SUMS').is_file())


if __name__=='__main__':unittest.main()
