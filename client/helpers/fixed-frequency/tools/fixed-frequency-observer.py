# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Private fixture adapter. Installed paths remain outside this constructor."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from wnn_fixed_frequency_observation import *
from wnn_fixed_frequency_observation import Observer as StoredObserver


class Observer(StoredObserver):
    def __init__(self, root, helper, target_lock, pin):
        raw = Path(root)
        allowed = (Path.home()/'tmp/codex').resolve()
        if not raw.resolve().is_relative_to(allowed) or raw.resolve() == allowed:
            raise ReviewRequired('This prototype is restricted to temporary fixtures')
        raw.mkdir(parents=True, exist_ok=True, mode=0o700)
        super().__init__(raw.absolute(), helper, target_lock, pin)
