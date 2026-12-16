# SPDX-License-Identifier: GPL-2.0-or-later
"""Example only: replace paths and authenticate in the HTTPS front server."""
import sys
sys.path.insert(0, "/path/to/wnn-sync/server")
from wnn_http import create_app

application = create_app({
    "WNN_AUTH_USER": "your-account",
    "WNN_HISTORY_DB": "/private/state/sync.sqlite3",
    "WNN_UD_IMPORT_ENABLED": False,  # Enable only after reviewing conditional vocabulary import.
    "WNN_FREQUENCY_ENABLED": False,
    "WNN_FIXED_FREQUENCY_ENABLED": False,
    # Dictionary application is disabled until explicitly configured.
    "WNN_APPLIER": None,
})
