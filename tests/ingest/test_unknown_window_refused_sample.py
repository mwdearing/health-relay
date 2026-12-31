# pyright: reportPrivateUsage=false
# ruff: noqa: SLF001 -- reuses the corrections fixture helpers, which are private to that module
import sqlite3
from pathlib import Path

from health_bridge.storage import daily_projections, database
from tests.ingest import test_daily_projection_corrections as root


def _fence_starts(connection: sqlite3.Connection, sequence: int) -> set[str]:
    rows: list[tuple[str]] = connection.execute(
        "select start_time from daily_projection_fences where sequence = ?",
        (f"{sequence:020d}",),
    ).fetchall()
    return {str(row[0]) for row in rows}


def test_refused_completed_sample_does_not_close_its_day_gap(tmp_path: Path) -> None:
    # The batch carries a completed 2026-06-01 sample that was not admitted (refused as
    # stale). Only admitted samples may close a gap, so that day stays open.
    db = tmp_path / "refused-gap.sqlite"
    root._send(db, root._batch())
    batch = root._batch((root._daily(7.0),), sequence=5, statistics=True)
    observations = daily_projections.parse_observations(batch)
    with database.connect_database(db) as connection:
        daily_projections._unknown_windows(connection, observations, [])
        starts = _fence_starts(connection, 5)
    assert "2026-06-01T00:00:00Z" in starts


def test_admitted_completed_sample_closes_its_day_gap(tmp_path: Path) -> None:
    db = tmp_path / "admitted-gap.sqlite"
    root._send(db, root._batch())
    batch = root._batch((root._daily(7.0),), sequence=5, statistics=True)
    observations = daily_projections.parse_observations(batch)
    with database.connect_database(db) as connection:
        admitted = list(batch.samples)
        daily_projections._unknown_windows(connection, observations, admitted)
        starts = _fence_starts(connection, 5)
    assert "2026-06-01T00:00:00Z" not in starts
    assert "2026-06-02T00:00:00Z" in starts


def test_identical_replay_keeps_the_day_current(tmp_path: Path) -> None:
    db = tmp_path / "replay.sqlite"
    root._send(db, root._batch())
    batch = root._batch((root._daily(7.0),), sequence=5, statistics=True)
    root._send(db, batch)
    assert root._total(db) == 7.0
    root._send(db, batch)
    assert root._total(db) == 7.0
