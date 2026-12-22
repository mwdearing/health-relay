"""A re-delivered identical batch must not double stored records."""

import sqlite3
from pathlib import Path

from health_bridge.ingest import ingest_fixture
from health_bridge.storage import initialize_database

FIXTURE_PATH = Path("fixtures/health_bridge_batch_v1.electrocardiogram.synthetic.json")
SKIP_TABLES = {"sqlite_sequence"}


def _record_counts(db_path: Path) -> dict[str, int]:
    with sqlite3.connect(db_path) as connection:
        tables = [
            str(row[0])
            for row in connection.execute(
                "select name from sqlite_master where type = 'table' "
                "and name not like 'sqlite_%' and name not like 'schema_%'"
            )
        ]
        counts = {
            table: int(
                connection.execute(f'select count(*) from "{table}"').fetchone()[0]  # noqa: S608 -- table names come from sqlite_master
            )
            for table in tables
            if table not in SKIP_TABLES
        }
    # sync_runs logs each ingest by design; not compared.
    counts.pop("sync_runs", None)
    return {table: count for table, count in counts.items() if count}


def test_redelivered_identical_batch_does_not_duplicate_records(tmp_path: Path) -> None:
    once = tmp_path / "once.sqlite"
    twice = tmp_path / "twice.sqlite"
    initialize_database(once)
    initialize_database(twice)

    ingest_fixture(once, FIXTURE_PATH)
    ingest_fixture(twice, FIXTURE_PATH)
    ingest_fixture(twice, FIXTURE_PATH)

    assert _record_counts(twice) == _record_counts(once)
