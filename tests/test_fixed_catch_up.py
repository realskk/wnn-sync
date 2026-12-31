# SPDX-License-Identifier: GPL-2.0-or-later
"""Daily backlog policy, without a running jserver or HTTPS endpoint."""
import importlib.util
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

tools = Path(__file__).resolve().parents[1]/'client/helpers/fixed-frequency/tools'
spec = importlib.util.spec_from_file_location('catalog', tools/'fixed-frequency-catalog-pilot.py')
catalog = importlib.util.module_from_spec(spec)
with patch.object(sys, 'path', sys.path.copy()):
    spec.loader.exec_module(catalog)
pilot = catalog.pilot


class CatchUpTests(unittest.TestCase):
    def setUp(self):
        self.control = catalog.Control(-1)
        self.budget = pilot.CatchUp(lambda: True)
        for name in ('Transport','Client','existing_join','atomic','private_json','emit'):
            self.enterContext(patch.object(pilot,name))
        self.enterContext(patch.object(pilot,'configured_controls',return_value=None))
        self.enterContext(patch.object(pilot.bindings,'selection'))
        self.core = self.enterContext(patch.object(pilot.state_module.initial,'core'))
        self.core.checkpoint_module.Checkpoint.return_value.path.exists.return_value = False
        self.core.worker.run.return_value = {'status':'done'}
        app = self.core.worker.module.Application.return_value
        app._gate.return_value = ('clear',)
        app._read.return_value = None
        self.store = Mock()
        self.store.open_attested.return_value = dict(observer=Mock(root=tools),transfer=Mock(),join=Mock())
        self.store.open_attested.return_value["join"]._database.return_value = {"cursor":100}
        pilot.existing_join.return_value = dict(complete=True,cursor=100)

    def cycle(self, count, *, failure=None, daily=True):
        def step(*args, **kwargs):
            nonlocal count
            if failure and self.core.run.call_count == 2:
                return failure
            sent = min(8,count)
            count -= sent
            return dict(status='incomplete' if count else 'complete', phase='complete',
                        sent=sent,send_remaining=count)
        self.core.run.side_effect = step
        config = dict(dictionaries=[dict(dictionary='d',count=100)],participant_id='p',capture_id='c')
        result = pilot.run_dictionary(self.store,config,None,tools,'d',None,None,None,Mock(),
                                      round_limit=1,maintenance=True,catch_up=self.budget if daily else None)
        return [r['round'] for r in result['rounds']]

    def test_outbound_pages(self):
        for size, expected in [(0,[0]),(8,[8]),(23,[8,8,7]),(41,[8]*4)]:
            pages = self.cycle(size)
            self.assertEqual([p['sent'] for p in pages],expected)
            self.assertEqual(pages[-1]['send_remaining'],size-sum(expected))
        self.assertEqual(len(self.cycle(23,daily=False)),1)

    def test_shared_budget(self):
        self.assertEqual([len(self.cycle(80)) for _ in range(3)],[4,4,1])

    def test_no_retry_on_partial_round(self):
        failure = dict(phase='receiving',status='incomplete',error='OSError',sent=8,send_remaining=8)
        pages = self.cycle(32,failure=failure)
        self.assertEqual(len(pages),2)
        self.assertEqual(pages[-1],failure)

    def test_pause_and_pipe_close(self):
        reader,writer = os.pipe()
        self.addCleanup(os.close,reader)
        self.control.fd = reader
        self.budget = pilot.CatchUp(self.control.idle_now)
        try:
            os.write(writer,b'pause\n')
            self.assertEqual(len(self.cycle(23)),1)
            os.write(writer,b'resume\n')
            self.assertEqual(len(self.cycle(23)),3)
        finally:
            os.close(writer)
        with self.assertRaises(InterruptedError):
            self.cycle(23)

    def test_slow_page_and_hold(self):
        result = self.cycle(16)[0]
        self.assertFalse(self.budget.allow(result,9))
        self.assertFalse(self.budget.allow(dict(result,send_remaining=0,disabled_held=1),1))
        self.budget.seconds = 1
        self.assertFalse(self.budget.allow(result,2))
