"""A stale observation-bearing raw delete removes the sample, leaves newer projection
data alone, and fences the affected day. Synthetic data only."""

import sqlite3
from pathlib import Path
from typing import cast

from health_bridge.queries import get_timeseries
from tests.ingest import test_daily_projection_corrections as root

# Shared fixture helpers from the corrections tests; reused here on purpose.
_send = root._send  # noqa: SLF001  # pyright: ignore[reportPrivateUsage]
_batch = root._batch  # noqa: SLF001  # pyright: ignore[reportPrivateUsage]
_daily = root._daily  # noqa: SLF001  # pyright: ignore[reportPrivateUsage]
_raw = root._raw  # noqa: SLF001  # pyright: ignore[reportPrivateUsage]
_deletion = root._deletion  # noqa: SLF001  # pyright: ignore[reportPrivateUsage]
_total = root._total  # noqa: SLF001  # pyright: ignore[reportPrivateUsage]


def _counts(db: Path) -> tuple[int, int, int]:
    with sqlite3.connect(db) as connection:
        samples = cast(
            "tuple[int]",
            connection.execute(
                "select count(*) from samples where client_record_id = ?",
                ("synthetic-root-raw",),
            ).fetchone(),
        )[0]
        tombstones = cast(
            "tuple[int]",
            connection.execute(
                "select count(*) from deleted_records where client_record_id = ?",
                ("synthetic-root-raw",),
            ).fetchone(),
        )[0]
        fenced = cast(
            "tuple[int]",
            connection.execute(
                "select count(*) from daily_projection_fences where uncertain = 1",
            ).fetchone(),
        )[0]
    return samples, tombstones, fenced


def _newer_state(db: Path) -> None:
    # Newer projection: raw sample plus its daily statistics at sequence 5.
    _send(db, _batch((_daily(), _raw()), sequence=5, statistics=True))


def test_stale_delete_removes_sample_and_writes_tombstone(tmp_path: Path) -> None:
    db = tmp_path / "stale-delete.sqlite"
    _newer_state(db)
    _send(db, _batch(deleted=(_deletion(),), sequence=4))
    samples, tombstones, _ = _counts(db)
    assert samples == 0
    assert tombstones == 1


def test_stale_delete_leaves_newer_projection_values_unchanged(tmp_path: Path) -> None:
    db = tmp_path / "stale-delete.sqlite"
    _newer_state(db)
    _send(db, _batch(deleted=(_deletion(),), sequence=4))
    values = [
        point.value
        for point in get_timeseries(db, ("steps",), root.START, root.END).points
    ]
    assert 6.0 in values


def test_stale_delete_fences_the_affected_day(tmp_path: Path) -> None:
    db = tmp_path / "stale-delete.sqlite"
    _newer_state(db)
    assert _total(db) == 6.0
    _send(db, _batch(deleted=(_deletion(),), sequence=4))
    # Same handling as other fenced days: the stored value stays, marked unknown.
    points = [
        (point.value, point.projection_status)
        for point in get_timeseries(db, ("steps",), root.START, root.END).points
    ]
    assert (6.0, "unknown") in points


def test_replayed_stale_delete_is_harmless(tmp_path: Path) -> None:
    db = tmp_path / "stale-delete.sqlite"
    _newer_state(db)
    stale = _batch(deleted=(_deletion(),), sequence=4)
    _send(db, stale)
    before = _counts(db)
    _send(db, stale)
    assert _counts(db)[:2] == (0, 1)
    assert before[:2] == (0, 1)


def test_later_valid_observation_clears_the_fence(tmp_path: Path) -> None:
    db = tmp_path / "stale-delete.sqlite"
    _newer_state(db)
    _send(db, _batch(deleted=(_deletion(),), sequence=4))
    _send(db, _batch((_daily(7.0),), sequence=6, statistics=True))
    assert _total(db) == 7.0


def test_replay_after_a_later_valid_observation_does_not_refence_the_day(
    tmp_path: Path,
) -> None:
    db = tmp_path / "stale-delete.sqlite"
    _newer_state(db)
    stale = _batch(deleted=(_deletion(),), sequence=4)
    _send(db, stale)
    _send(db, _batch((_daily(7.0),), sequence=6, statistics=True))
    _send(db, stale)
    assert _total(db) == 7.0
