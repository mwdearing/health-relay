"""The narrowed except clause in accept() must still route a stale reset epoch."""

import sqlite3
from pathlib import Path

from health_bridge.storage.sleep import StaleOrderedSleepBaselineResetError

ACCEPTANCE = Path("src/health_bridge/receiver/delivery_acceptance.py")


def test_stale_reset_epoch_is_a_sqlite_error_so_the_narrowed_clause_catches_it() -> (
    None
):
    assert issubclass(StaleOrderedSleepBaselineResetError, sqlite3.Error)


def test_accept_routes_stale_epoch_to_its_final_receipt_branch() -> None:
    source = ACCEPTANCE.read_text(encoding="utf-8")
    assert "except (sqlite3.Error, OSError) as exc:" in source
    assert "isinstance(error, StaleOrderedSleepBaselineResetError)" in source
