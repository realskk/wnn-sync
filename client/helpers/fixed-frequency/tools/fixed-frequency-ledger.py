# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Private fixture adapter; the shared ledger does not relax this path boundary."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from wnn_fixed_frequency_store import *
from wnn_fixed_frequency_store import Ledger as StoredLedger


class Ledger(StoredLedger):
    def __init__(self, root):
        root = Path(root)
        allowed = (Path.home()/'tmp/codex').resolve()
        resolved = root.resolve()
        if not resolved.is_relative_to(allowed) or resolved == allowed:
            raise ValueError('Private temporary ledger required')
        root.mkdir(mode=0o700, parents=True, exist_ok=True)
        super().__init__(root.absolute())
