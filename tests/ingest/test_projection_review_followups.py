"""Follow-ups from the PR 281 review: raw deletions with no stored record, and
daily aggregates without a projection row. Synthetic data only."""

import sqlite3
from pathlib import Path
from typing import cast

from health_bridge.contract.batch_v1 import Sample
from health_bridge.queries import get_timeseries
from tests.ingest import test_daily_projection_corrections as root

_send = root._send  # noqa: SLF001  # pyright: ignore[reportPrivateUsage]
_batch = root._batch  # noqa: SLF001  # pyright: ignore[reportPrivateUsage]
_daily = root._daily  # noqa: SLF001  # pyright: ignore[reportPrivateUsage]
_deletion = root._deletion  # noqa: SLF001  # pyright: ignore[reportPrivateUsage]
_total = root._total  # noqa: SLF001  # pyright: ignore[reportPrivateUsage]
_raw = root._raw  # noqa: SLF001  # pyright: ignore[reportPrivateUsage]

_RECORDS_SQL = (
    "select client_record_id, start_time, end_time from daily_projection_records"
)


def _record_bounds(db: Path) -> list[tuple[str, str, str]]:
    with sqlite3.connect(db) as connection:
        rows = cast(
            "list[tuple[str, str, str]]",
            connection.execute(_RECORDS_SQL).fetchall(),
        )
    return [(row[0], row[1], row[2]) for row in rows]


def test_raw_deletion_without_stored_record_stores_no_empty_bounds(
    tmp_path: Path,
) -> None:
    # Given: a daily projection is stored, and a raw sample was never ingested here.
    db = tmp_path / "followup.sqlite"
    _send(db, _batch((_daily(),), sequence=5, statistics=True))
    assert _total(db) == 6.0
    # When: the phone reports a deletion for that unknown raw sample.
    _send(db, _batch(deleted=(_deletion(),), sequence=4))
    # Then: no record is written with empty time bounds, and the total is kept.
    empty = [row for row in _record_bounds(db) if row[1] == "" or row[2] == ""]
    assert empty == [], f"raw deletion stored empty bounds: {empty}"
    assert _total(db) == 6.0


def test_daily_aggregate_without_projection_row_keeps_a_status(
    tmp_path: Path,
) -> None:
    # Given: a daily aggregate sample arrives with no projection observation.
    db = tmp_path / "followup.sqlite"
    _send(db, _batch((_daily(),)))
    # When: the timeseries is read.
    points = get_timeseries(db, ("steps",), root.START, root.END).points
    # Then: the day carries a projection status rather than none.
    statuses = [point.projection_status for point in points if point.value == 6.0]
    assert statuses, "daily aggregate was not returned"
    assert all(status is not None for status in statuses), statuses


def _forged_daily_metadata_raw(value: float) -> Sample:
    # A raw-looking sample whose client metadata claims a daily aggregate.
    return _raw(value).model_copy(
        update={
            "client_record_id": "synthetic-forged-daily-metadata",
            "metadata": {"aggregation": "daily_sum", "sample_kind": "raw_quantity"},
        }
    )


def test_client_daily_metadata_cannot_replace_or_hide_a_real_total(
    tmp_path: Path,
) -> None:
    # Given: a real daily total of 6.0 is current.
    db = tmp_path / "followup.sqlite"
    _send(db, _batch((_daily(6.0),), sequence=1, statistics=True))
    assert _total(db) == 6.0
    # When: a sample arrives whose metadata claims it is a daily aggregate.
    _send(db, _batch((_forged_daily_metadata_raw(99.0),)))
    # Then: the real total is unchanged and still current.
    assert _total(db) == 6.0
    statuses = sorted(
        (point.value, point.projection_status)
        for point in get_timeseries(db, ("steps",), root.START, root.END).points
    )
    assert statuses == [(6.0, "current"), (99.0, "unknown")]


def test_client_daily_metadata_alone_never_yields_a_current_total(
    tmp_path: Path,
) -> None:
    # Given: only the forged-metadata sample is stored; no observation backs it.
    db = tmp_path / "followup.sqlite"
    _send(db, _batch((_forged_daily_metadata_raw(99.0),)))
    # Then: no current total is reported for the day.
    assert _total(db) is None
