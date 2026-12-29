# SPDX-License-Identifier: GPL-2.0-or-later
"""FreeBSD jserver identity. No dictionary RPC or real process required."""
import importlib.util
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

root = Path(__file__).resolve().parents[1]/'client/helpers/fixed-frequency'
spec = importlib.util.spec_from_file_location('binding_check',root/'tools/check-fixed-frequency-live-binding.py')
checker = importlib.util.module_from_spec(spec)
with patch.object(sys, 'path', [str(root), *sys.path]):
    spec.loader.exec_module(checker)


class ListenerTests(unittest.TestCase):
    def lookup(self, stamp, code=0, pid=123, tool='metadata'):
        listener = f'header\nroot jserver {pid} 4 tcp4 127.0.0.1:22273 *:*\n'
        replies = [subprocess.CompletedProcess([],0,listener),
                   subprocess.CompletedProcess(['lookup'],code,stamp)]
        with patch.object(sys,'platform','freebsd14'), patch.object(
                subprocess,'run',side_effect=replies) as run:
            result = checker.identity(tool)
            if tool:
                self.assertEqual(run.call_args.args[0],[tool,'--server-start',str(pid)])
            return result

    def test_compatible_format_and_true_changes(self):
        stamp = 'Wed Dec  2 03:54:52 2026'
        expected = self.lookup(stamp,tool=None)
        self.assertEqual(self.lookup(stamp+'\n'),expected)
        self.assertNotEqual(self.lookup(stamp,pid=124),expected)
        self.assertNotEqual(self.lookup(stamp.replace(':52',':53')),expected)

    def test_missing_is_never_a_generation(self):
        for stamp in ('-\n',''):
            with self.assertRaises(OSError):
                self.lookup(stamp,tool=None)
        with self.assertRaises(OSError):
            self.lookup('',code=3)
        with self.assertRaises(subprocess.CalledProcessError):
            self.lookup('',code=2)
        with self.assertRaises(ValueError):
            self.lookup('invalid')
