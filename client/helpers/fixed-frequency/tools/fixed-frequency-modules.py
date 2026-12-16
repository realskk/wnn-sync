# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Load private sibling modules once per worker process, without sys.path edits.
No runtime state, files, RPC or network connections are cached here.
"""
import importlib.util
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent


def load(name, filename):
    """Reuse code/type objects by absolute source path, regardless of alias."""
    if (not isinstance(filename, str) or Path(filename).name != filename
            or not filename.startswith('fixed-frequency-') or not filename.endswith('.py')):
        raise ValueError('Private sibling module required')
    path = (HERE / filename).resolve()
    if path.parent != HERE:
        raise ValueError('Private module escaped source directory')
    key = '_wnn_fixed_frequency:' + str(path)
    if key in sys.modules:
        return sys.modules[key]
    spec = importlib.util.spec_from_file_location(key, path)
    module = importlib.util.module_from_spec(spec)
    # 依存モジュールからも同じ型/コードを参照する。実行失敗は保持しない。
    sys.modules[key] = module
    try:
        spec.loader.exec_module(module)
    except BaseException:
        if sys.modules.get(key) is module:
            del sys.modules[key]
        raise
    return module
