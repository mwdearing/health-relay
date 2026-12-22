"""A re-delivered identical batch must not double stored records."""

import sqlite3
from pathlib import Path
from typing import cast

from health_bridge.ingest import ingest_fixture
from health_bridge.storage import initialize_database

FIXTURE_PATH = Path("fixtures/health_bridge_batch_v1.electrocardiogram.synthetic.json")
SKIP_TABLES = {"sqlite_sequence"}


def _record_counts(db_path: Path) -> dict[str, int]:
    with sqlite3.connect(db_path) as connection:
        table_query = (
            "select name from sqlite_master where type = 'table' "
            "and name not like 'sqlite_%' and name not like 'schema_%'"
        )
        rows: list[tuple[str]] = connection.execute(table_query).fetchall()
        tables = [str(row[0]) for row in rows]
        counts: dict[str, int] = {}
        for table in tables:
            if table in SKIP_TABLES:
                continue
            count_query = f'select count(*) from "{table}"'  # noqa: S608 -- table names come from sqlite_master
            count_row = cast("tuple[int]", connection.execute(count_query).fetchone())
            counts[table] = int(count_row[0])
    # sync_runs logs each ingest by design; not compared.
    _ = counts.pop("sync_runs", None)
    return {table: count for table, count in counts.items() if count}


def test_redelivered_identical_batch_does_not_duplicate_records(tmp_path: Path) -> None:
    once = tmp_path / "once.sqlite"
    twice = tmp_path / "twice.sqlite"
    initialize_database(once)
    initialize_database(twice)

    _ = ingest_fixture(once, FIXTURE_PATH)
    _ = ingest_fixture(twice, FIXTURE_PATH)
    _ = ingest_fixture(twice, FIXTURE_PATH)

    assert _record_counts(twice) == _record_counts(once)
