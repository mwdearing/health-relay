"""Regression: a plain delete of a sample sent with a projection observation applies.

Synthetic data only. Before the fix the deletion was dropped and the sample stayed.
"""

import json
import sqlite3
from pathlib import Path
from typing import cast

from health_bridge.contract import HealthBridgeBatchV1
from health_bridge.contract.batch_v1 import (
    DeletedRecord,
    HealthType,
    Sample,
    Source,
    SyncContext,
    SyncCursor,
    TimeWindow,
)
from health_bridge.ingest import ingest_batch

SOURCE_KEY = "synthetic.phone"
WINDOW = TimeWindow(start_time="2026-07-18T00:00:00Z", end_time="2026-07-19T00:00:00Z")
OBSERVATION_KIND = "daily_projection_observation:steps"


def _observation_value() -> str:
    return json.dumps(
        {
            "namespace": "11111111-2222-3333-4444-555555555555",
            "sequence": 1,
            "type_code": "steps",
            "raw_intervals": [
                {
                    "client_record_id": "synthetic-probe-steps-1",
                    "start_time": "2026-07-18T08:00:00Z",
                    "end_time": "2026-07-18T08:10:00Z",
                },
                {
                    "client_record_id": "synthetic-probe-steps-2",
                    "start_time": "2026-07-18T09:00:00Z",
                    "end_time": "2026-07-18T09:10:00Z",
                },
            ],
            "statistics_window": {
                "start_time": "2026-07-18T00:00:00Z",
                "end_time": "2026-07-19T00:00:00Z",
            },
        },
        sort_keys=True,
    )


def _steps_batch() -> HealthBridgeBatchV1:
    samples = (
        Sample(
            client_record_id="synthetic-probe-steps-1",
            source_key=SOURCE_KEY,
            type_code="steps",
            start_time="2026-07-18T08:00:00Z",
            end_time="2026-07-18T08:10:00Z",
            value=500.0,
            unit="count",
        ),
        Sample(
            client_record_id="synthetic-probe-steps-2",
            source_key=SOURCE_KEY,
            type_code="steps",
            start_time="2026-07-18T09:00:00Z",
            end_time="2026-07-18T09:10:00Z",
            value=300.0,
            unit="count",
        ),
    )
    return HealthBridgeBatchV1(
        schema_id="health_bridge.batch.v1",
        schema_version="1.0.0",
        generated_at="2026-07-18T23:00:00Z",
        export_window=WINDOW,
        sources=(
            Source(
                source_key=SOURCE_KEY,
                name="Synthetic Phone",
                kind="phone",
                bundle_id="dev.example.HealthBridgeCompanion",
                device_model="SyntheticPhone",
            ),
        ),
        health_types=(
            HealthType(
                type_code="steps",
                display_name="Steps",
                category="activity",
                default_unit="count",
                sensitivity="high",
                aliases=("HKQuantityTypeIdentifierStepCount",),
            ),
        ),
        samples=samples,
        workouts=(),
        sleep_sessions=(),
        deleted_records=(),
        sync=SyncContext(
            sync_window=WINDOW,
            cursors=(
                SyncCursor(
                    source_key=SOURCE_KEY,
                    cursor_kind=OBSERVATION_KIND,
                    cursor_value=_observation_value(),
                ),
            ),
        ),
    )


_PROBE_ID_1 = "hk-step-sample-00000000-0000-4000-8000-000000000001"
_PROBE_ID_2 = "hk-step-sample-00000000-0000-4000-8000-000000000002"


def _renamed_steps_batch() -> HealthBridgeBatchV1:
    batch = _steps_batch()
    names = {
        "synthetic-probe-steps-1": _PROBE_ID_1,
        "synthetic-probe-steps-2": _PROBE_ID_2,
    }
    samples = tuple(
        sample.model_copy(update={"client_record_id": names[sample.client_record_id]})
        for sample in batch.samples
    )
    observation = cast(
        "dict[str, object]", json.loads(batch.sync.cursors[0].cursor_value)
    )
    raw_intervals = cast("list[dict[str, str]]", observation["raw_intervals"])
    observation["raw_intervals"] = [
        {**interval, "client_record_id": names[interval["client_record_id"]]}
        for interval in raw_intervals
    ]
    cursor = SyncCursor(
        source_key=SOURCE_KEY,
        cursor_kind=batch.sync.cursors[0].cursor_kind,
        cursor_value=json.dumps(observation, sort_keys=True),
    )
    return batch.model_copy(
        update={
            "samples": samples,
            "sync": SyncContext(sync_window=batch.sync.sync_window, cursors=(cursor,)),
        }
    )


def test_plain_delete_of_a_sample_sent_with_an_observation_is_applied(
    tmp_path: Path,
) -> None:
    db_path = tmp_path / "plain-delete.sqlite"
    sent = _renamed_steps_batch()
    _ = ingest_batch(db_path, sent, "Synthetic Phone")
    deletion = sent.model_copy(
        update={
            "samples": (),
            "sync": SyncContext(sync_window=sent.sync.sync_window, cursors=()),
            "deleted_records": (
                DeletedRecord(
                    record_family="sample",
                    source_key=SOURCE_KEY,
                    client_record_id=_PROBE_ID_1,
                    deleted_at="2026-07-18T23:05:00Z",
                ),
            ),
        }
    )
    _ = ingest_batch(db_path, deletion, "Synthetic Phone")
    with sqlite3.connect(db_path) as connection:
        tombstone_row = cast(
            "tuple[int]",
            connection.execute("select count(*) from deleted_records").fetchone(),
        )
        total_row = cast(
            "tuple[float]",
            connection.execute("select sum(value) from samples").fetchone(),
        )
    tombstones = tombstone_row[0]
    total = total_row[0]
    assert tombstones == 1
    assert total == 300.0
