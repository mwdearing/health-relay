import json
import sqlite3
from pathlib import Path
from typing import Literal, cast

import pytest

from health_bridge.contract.batch_v1 import HealthBridgeBatchV1, Sample
from health_bridge.queries import get_timeseries
from health_bridge.storage.catalog import UndeclaredReferenceError
from health_bridge.storage.daily_projections import ProjectionObservationInvalidError
from tests.ingest import test_daily_projection_corrections as root
from tests.mcp.committed_read_support import JSON_OBJECT


def _sample_row_count(db: Path) -> int:
    connection = sqlite3.connect(db)
    try:
        row = cast(
            "tuple[int]", connection.execute("select count(*) from samples").fetchone()
        )
        return row[0]
    finally:
        connection.close()


def _points(db: Path) -> list[tuple[float, str | None]]:
    return [
        (point.value, point.projection_status)
        for point in get_timeseries(
            db,
            ("steps",),
            root.START,
            root.END,
        ).points
    ]


def test_repeated_raw_content_advances_invalidation_before_stale_statistics(
    tmp_path: Path,
) -> None:
    db = tmp_path / "repeated-content.sqlite"
    root.ingest_root_batch(db, root.root_batch((root.raw_sample(),), sequence=1))
    root.ingest_root_batch(
        db, root.root_batch((root.daily_sample(6.0),), sequence=2, statistics=True)
    )
    root.ingest_root_batch(db, root.root_batch((root.raw_sample(),), sequence=4))
    root.assert_kept_marked(db, 6.0)
    root.ingest_root_batch(
        db, root.root_batch((root.daily_sample(7.0),), sequence=3, statistics=True)
    )
    root.assert_kept_marked(db, 6.0)
    assert (6.0, "last_known") in _points(db)
    assert all(value != 7.0 for value, _ in _points(db))


def test_repeated_deletion_content_preserves_its_newer_invalidation_order(
    tmp_path: Path,
) -> None:
    db = tmp_path / "repeated-deletion.sqlite"
    root.ingest_root_batch(db, root.root_batch((root.raw_sample(),), sequence=1))
    root.ingest_root_batch(
        db, root.root_batch(deleted=(root.raw_deletion(),), sequence=2)
    )
    root.ingest_root_batch(
        db, root.root_batch((root.daily_sample(0.0),), sequence=3, statistics=True)
    )
    root.ingest_root_batch(
        db, root.root_batch(deleted=(root.raw_deletion(),), sequence=5)
    )
    root.assert_kept_marked(db, 0.0)
    root.ingest_root_batch(
        db, root.root_batch((root.daily_sample(8.0),), sequence=4, statistics=True)
    )
    root.assert_kept_marked(db, 0.0)
    assert _points(db) == [(0.0, "last_known")]


@pytest.mark.parametrize("kind", ["raw", "daily"])
def test_identical_unordered_replay_preserves_the_order_fence(
    tmp_path: Path,
    kind: Literal["raw", "daily"],
) -> None:
    db = tmp_path / "safety.sqlite"
    sample = root.raw_sample(6.0) if kind == "raw" else root.daily_sample(6.0)
    root.ingest_root_batch(db, root.root_batch((sample,), sequence=5, statistics=True))
    root.ingest_root_batch(db, root.root_batch((sample,)))
    root.ingest_root_batch(
        db,
        root.root_batch(
            (sample.model_copy(update={"value": 1.0}),), sequence=4, statistics=True
        ),
    )
    assert [value for value, _ in _points(db)] == [6.0]


def test_stale_delete_removes_raw_and_keeps_newer_total(
    tmp_path: Path,
) -> None:
    # A stale delete is still a real deletion: the raw sample goes, and the newer stored
    # total keeps its value (marked unknown; see test_stale_delete_applies_raw.py).
    db = tmp_path / "safety.sqlite"
    root.ingest_root_batch(db, root.root_batch((root.raw_sample(),), sequence=5))
    root.ingest_root_batch(
        db, root.root_batch((root.daily_sample(),), sequence=6, statistics=True)
    )
    root.ingest_root_batch(
        db, root.root_batch(deleted=(root.raw_deletion(),), sequence=4)
    )
    assert root.current_total(db) == 6.0
    assert sorted(value for value, _ in _points(db)) == [6.0]


def test_unseen_older_raw_history_is_retained_without_invalidating_newer_statistics(
    tmp_path: Path,
) -> None:
    db = tmp_path / "safety.sqlite"
    root.ingest_root_batch(
        db, root.root_batch((root.daily_sample(),), sequence=5, statistics=True)
    )
    root.ingest_root_batch(db, root.root_batch((root.raw_sample(),), sequence=2))
    assert root.current_total(db) == 6.0
    assert sorted(value for value, _ in _points(db)) == [2.0, 6.0]


@pytest.mark.parametrize("value", [0.0, 6.0])
def test_actual_reaggregation_restores_only_its_observed_value(
    tmp_path: Path, value: float
) -> None:
    db = tmp_path / "safety.sqlite"
    root.ingest_root_batch(
        db,
        root.root_batch(
            (root.daily_sample(10.0), root.raw_sample()), sequence=1, statistics=True
        ),
    )
    root.ingest_root_batch(
        db, root.root_batch(deleted=(root.raw_deletion(),), sequence=2)
    )
    root.assert_kept_marked(db, 10.0)
    root.ingest_root_batch(db, root.root_batch(sequence=3, statistics=True))
    root.assert_kept_marked(db, 10.0)
    root.ingest_root_batch(
        db, root.root_batch((root.daily_sample(value),), sequence=4, statistics=True)
    )
    assert root.current_total(db) == value
    assert _points(db) == [(value, "current")]


def test_incomparable_namespace_cannot_restore_or_overwrite_current_data(
    tmp_path: Path,
) -> None:
    db = tmp_path / "safety.sqlite"
    root.ingest_root_batch(
        db,
        root.root_batch(
            (root.raw_sample(), root.daily_sample()), sequence=1, statistics=True
        ),
    )
    foreign = root.root_batch((root.raw_sample(1.0),), sequence=20)
    cursor = foreign.sync.cursors[0]
    body = JSON_OBJECT.validate_json(cursor.cursor_value)
    body["namespace"] = "synthetic-incomparable-owner"
    foreign = foreign.model_copy(
        update={
            "sync": foreign.sync.model_copy(
                update={
                    "cursors": (
                        cursor.model_copy(update={"cursor_value": json.dumps(body)}),
                    ),
                }
            )
        }
    )
    before = _points(db)
    with pytest.raises(ProjectionObservationInvalidError, match="namespace changed"):
        root.ingest_root_batch(db, foreign)
    # Refused before any state changes: the stored total is unchanged.
    assert _points(db) == before
    assert root.current_total(db) == 6.0


def test_equal_order_chunks_do_not_imply_global_record_admission(
    tmp_path: Path,
) -> None:
    db = tmp_path / "safety.sqlite"
    first = root.raw_sample()
    second = first.model_copy(
        update={"client_record_id": "synthetic-second", "value": 3.0}
    )
    root.ingest_root_batch(db, root.root_batch((first,), sequence=1))
    root.ingest_root_batch(db, root.root_batch((second,), sequence=1))
    root.ingest_root_batch(
        db, root.root_batch((root.daily_sample(),), sequence=3, statistics=True)
    )
    third = first.model_copy(
        update={"client_record_id": "synthetic-third", "value": 4.0}
    )
    root.ingest_root_batch(db, root.root_batch((third,), sequence=1))
    assert root.current_total(db) == 6.0
    assert sorted(value for value, _ in _points(db)) == [2.0, 3.0, 4.0, 6.0]


def test_failed_chunk_rolls_back_order_and_invalidation_then_can_retry(
    tmp_path: Path,
) -> None:
    db = tmp_path / "safety.sqlite"
    root.ingest_root_batch(
        db,
        root.root_batch(
            (root.raw_sample(), root.daily_sample()), sequence=1, statistics=True
        ),
    )
    changed = root.raw_sample(4.0)
    invalid = root.daily_sample(1.0).model_copy(
        update={"source_key": "synthetic.absent"}
    )
    with pytest.raises(UndeclaredReferenceError):
        root.ingest_root_batch(db, root.root_batch((changed, invalid), sequence=2))
    assert root.current_total(db) == 6.0
    assert sorted(value for value, _ in _points(db)) == [2.0, 6.0]
    root.ingest_root_batch(db, root.root_batch((changed,), sequence=2))
    root.assert_kept_marked(db, 6.0)


def test_tombstoned_raw_replay_cannot_resurrect_or_invalidate_recollection(
    tmp_path: Path,
) -> None:
    db = tmp_path / "safety.sqlite"
    root.ingest_root_batch(
        db,
        root.root_batch(
            (root.raw_sample(), root.daily_sample()), sequence=1, statistics=True
        ),
    )
    root.ingest_root_batch(
        db, root.root_batch(deleted=(root.raw_deletion(),), sequence=2)
    )
    root.ingest_root_batch(
        db, root.root_batch((root.daily_sample(0.0),), sequence=3, statistics=True)
    )
    rows_after_delete = _sample_row_count(db)
    root.ingest_root_batch(db, root.root_batch((root.raw_sample(),), sequence=4))
    assert _sample_row_count(db) == rows_after_delete
    assert root.current_total(db) == 0.0
    assert _points(db) == [(0.0, "current")]


def test_uint64_order_is_not_narrowed_to_sqlite_signed_integer(tmp_path: Path) -> None:
    db = tmp_path / "safety.sqlite"
    maximum = 18_446_744_073_709_551_615
    root.ingest_root_batch(
        db, root.root_batch((root.daily_sample(),), sequence=maximum, statistics=True)
    )
    root.ingest_root_batch(
        db,
        root.root_batch(
            (root.daily_sample(1.0),), sequence=maximum - 1, statistics=True
        ),
    )
    assert root.current_total(db) == 6.0


@pytest.mark.parametrize("malformation", ["sequence", "type_code", "raw_intervals"])
def test_malformed_evidence_fails_before_mutating_any_record(
    tmp_path: Path, malformation: str
) -> None:
    db = tmp_path / "safety.sqlite"
    root.ingest_root_batch(
        db,
        root.root_batch(
            (root.daily_sample(), root.raw_sample()), sequence=1, statistics=True
        ),
    )
    batch = root.root_batch((root.raw_sample(1.0),), sequence=2)
    cursor = batch.sync.cursors[0]
    body = JSON_OBJECT.validate_json(cursor.cursor_value)
    body[malformation] = "invalid"
    malformed = batch.model_copy(
        update={
            "sync": batch.sync.model_copy(
                update={
                    "cursors": (
                        cursor.model_copy(update={"cursor_value": json.dumps(body)}),
                    ),
                }
            )
        }
    )
    with pytest.raises(ValueError, match=r"validation error|invalid projection"):
        root.ingest_root_batch(db, malformed)
    assert root.current_total(db) == 6.0


def test_client_metadata_cannot_assert_projection_currentness(tmp_path: Path) -> None:
    db = tmp_path / "safety.sqlite"
    daily = root.daily_sample().model_copy(
        update={
            "metadata": {
                **root.daily_sample().metadata,
                "projection_status": "current",
                "_bridge_daily_projection": "current",
            }
        }
    )
    root.ingest_root_batch(db, root.root_batch((daily,)))
    root.assert_kept_marked(db, 6.0)
    assert _points(db) == [(6.0, "unknown")]


def test_empty_observation_advances_unknown_fence_without_fabricating_zero(
    tmp_path: Path,
) -> None:
    db = tmp_path / "safety.sqlite"
    root.ingest_root_batch(
        db, root.root_batch((root.daily_sample(),), sequence=1, statistics=True)
    )
    root.ingest_root_batch(db, root.root_batch(sequence=8, statistics=True))
    root.assert_kept_marked(db, 6.0)
    assert _points(db) == [(6.0, "unknown")]
    root.ingest_root_batch(
        db, root.root_batch((root.daily_sample(2.0),), sequence=7, statistics=True)
    )
    root.assert_kept_marked(db, 6.0)
    root.ingest_root_batch(
        db, root.root_batch((root.daily_sample(0.0),), sequence=9, statistics=True)
    )
    assert root.current_total(db) == 0.0


def test_changed_unordered_raw_cannot_allow_lower_order_new_projection_identity(
    tmp_path: Path,
) -> None:
    db = tmp_path / "safety.sqlite"
    root.ingest_root_batch(
        db,
        root.root_batch(
            (root.raw_sample(), root.daily_sample()), sequence=5, statistics=True
        ),
    )
    root.ingest_root_batch(db, root.root_batch((root.raw_sample(4.0),)))
    root.assert_kept_marked(db, 6.0)
    alternate = root.daily_sample(1.0).model_copy(
        update={"client_record_id": "synthetic-alternate"}
    )
    root.ingest_root_batch(
        db, root.root_batch((alternate,), sequence=4, statistics=True)
    )
    root.assert_kept_marked(db, 6.0)


@pytest.mark.parametrize("legacy_row_first", [False, True])
def test_tombstoned_sample_never_reappears_on_any_surface(
    tmp_path: Path, legacy_row_first: bool
) -> None:
    db = tmp_path / "tombstone.sqlite"
    if legacy_row_first:
        root.ingest_root_batch(db, root.root_batch((root.raw_sample(),), sequence=1))
    root.ingest_root_batch(
        db, root.root_batch(deleted=(root.raw_deletion(),), sequence=2)
    )
    rows_after_delete = _sample_row_count(db)
    total_after_delete = root.current_total(db)
    points_after_delete = _points(db)
    root.ingest_root_batch(db, root.root_batch((root.raw_sample(),), sequence=3))
    assert _sample_row_count(db) == rows_after_delete == 0
    assert root.current_total(db) == total_after_delete
    assert _points(db) == points_after_delete
    assert all(value != 1.0 for value, _status in _points(db))


def test_observation_naming_a_record_from_an_earlier_batch_is_refused_with_reason(
    tmp_path: Path,
) -> None:
    db = tmp_path / "cross-batch.sqlite"
    root.ingest_root_batch(db, root.root_batch((root.raw_sample(),), sequence=1))
    # The observation names the raw interval, but its sample went in an earlier batch.
    full = root.root_batch(
        (root.raw_sample(), root.daily_sample()), sequence=2, statistics=True
    )
    observed = full.model_copy(
        update={
            "samples": tuple(
                item
                for item in full.samples
                if item.client_record_id != root.raw_sample().client_record_id
            )
        }
    )
    with pytest.raises(
        ProjectionObservationInvalidError, match="no matching sample or deletion"
    ):
        root.ingest_root_batch(db, observed)


def _unknown_day_rows(db: Path) -> int:
    with sqlite3.connect(db) as connection:
        row = cast(
            "tuple[int]",
            connection.execute(
                "select count(*) from daily_projection_records where status = 'unknown'"
            ).fetchone(),
        )
    return int(row[0])


def test_tombstoned_replay_does_not_close_an_unknown_statistics_window(
    tmp_path: Path,
) -> None:
    # A deleted sample is not stored, so its interval is not evidence of coverage.
    # Replaying it inside a statistics window must leave the window unknown.
    db = tmp_path / "tombstone-gap.sqlite"
    root.ingest_root_batch(db, root.root_batch((root.raw_sample(),), sequence=1))
    root.ingest_root_batch(
        db, root.root_batch(deleted=(root.raw_deletion(),), sequence=2)
    )
    root.ingest_root_batch(
        db, root.root_batch((root.raw_sample(),), sequence=3, statistics=True)
    )
    assert _unknown_day_rows(db) >= 1


def _window_only_tombstone_batch(sample: Sample, sequence: int) -> HealthBridgeBatchV1:
    # The statistics window is exactly the tombstoned sample's interval, so the sample
    # is the only candidate that could close the unknown gap. Kept to record the
    # behaviour: the raw deletion already leaves the day unknown, so closing the gap
    # changes no row.
    batch = root.root_batch((sample,), sequence=sequence)
    cursor = batch.sync.cursors[0]
    observation = cast("dict[str, object]", json.loads(cursor.cursor_value))
    observation["raw_intervals"] = [
        {
            "client_record_id": sample.client_record_id,
            "start_time": sample.start_time,
            "end_time": sample.end_time,
        }
    ]
    observation["statistics_window"] = {
        "start_time": sample.start_time,
        "end_time": sample.end_time,
    }
    new_cursor = cursor.model_copy(
        update={"cursor_value": json.dumps(observation, sort_keys=True)}
    )
    return batch.model_copy(
        update={"sync": batch.sync.model_copy(update={"cursors": (new_cursor,)})}
    )


def test_tombstoned_sample_alone_in_unknown_window_changes_no_stored_row(
    tmp_path: Path,
) -> None:
    db = tmp_path / "tombstone-only-gap.sqlite"
    sample = root.raw_sample()
    root.ingest_root_batch(db, root.root_batch((sample,), sequence=1))
    root.ingest_root_batch(
        db, root.root_batch(deleted=(root.raw_deletion(),), sequence=2)
    )
    before = _unknown_day_rows(db)
    root.ingest_root_batch(db, _window_only_tombstone_batch(sample, sequence=3))
    assert _unknown_day_rows(db) == before
