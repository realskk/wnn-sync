# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise HTTP framing and retry policy without a live server or credentials."""
import http.client
import importlib.util
import io
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
from urllib.parse import urlsplit

root = Path(__file__).resolve().parents[1]/'client/helpers/fixed-frequency'
spec = importlib.util.spec_from_file_location('pilot', root/'tools/fixed-frequency-special-pilot.py')
pilot = importlib.util.module_from_spec(spec)
with patch.object(sys, 'path', sys.path.copy()):
    spec.loader.exec_module(pilot)


def response(status, data, length):
    wire = (f'HTTP/1.1 {status} Test\r\nContent-Type: application/json\r\n'
            f'Content-Length: {length}\r\n\r\n').encode() + data
    sock = Mock()
    sock.makefile.return_value = io.BytesIO(wire)
    reply = http.client.HTTPResponse(sock)
    reply.begin()
    return reply


class DelayedResponse(unittest.TestCase):
    def setUp(self):
        self.client = object.__new__(pilot.Client)
        self.client.url = urlsplit('https://example.invalid/')
        self.client.profile = {'timeout': 1}
        self.client.context = None
        self.client._authorization = 'test-only'
        self.client.validate_request = Mock()
        self.client.validate_response = Mock(return_value='accepted')
        self.body = {'request_id':'same-id'}
        base = Path.home()/'tmp/codex'
        base.mkdir(parents=True,exist_ok=True)
        self.work = Path(self.enterContext(tempfile.TemporaryDirectory(dir=base)))
        self.conn = self.enterContext(patch('http.client.HTTPSConnection')).return_value
        self.enterContext(patch.object(pilot,'cancel'))
        self.enterContext(patch.object(pilot,'emit'))
        self.enterContext(patch.object(pilot.time,'monotonic',side_effect=range(0,200,10)))

    def run_request(self,*replies):
        self.conn.getresponse.side_effect = replies
        return pilot.request_with_retry(self.client,'contributions',self.body,self.work)

    def test_short_read_reuses_request_and_never_accepts_partial_json(self):
        self.assertEqual(self.run_request(response(200,b'{}',12),response(200,b'{}',2)),'accepted')
        calls = self.conn.request.call_args_list
        self.assertEqual(len(calls),2)
        self.assertEqual(calls[0],calls[1])
        self.client.validate_response.assert_called_once()

    def test_rate_limit_defers_without_immediate_replay(self):
        with self.assertRaises(pilot.TransportError) as err:
            self.run_request(response(429,b'',0))
        self.assertTrue(pilot.retryable_failure(err.exception))
        self.conn.request.assert_called_once()

    def test_request_timeout_retry_budget(self):
        with self.assertRaises(pilot.TransportError) as err:
            self.run_request(*(response(408,b'',0) for _ in range(3)))
        self.assertTrue(pilot.retryable_failure(err.exception))
        self.assertEqual(self.conn.request.call_count,3)

    def test_invalid_size_or_json_not_replayed(self):
        for reply in (response(200,b'{}',900000),response(200,b'{',1)):
            with self.assertRaises(pilot.TransportError) as err:
                self.run_request(reply)
            self.assertFalse(pilot.retryable_failure(err.exception))
        self.assertEqual(self.conn.request.call_count,2)
