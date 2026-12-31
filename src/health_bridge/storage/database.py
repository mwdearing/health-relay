import sqlite3
import threading
from collections.abc import Generator
from contextlib import contextmanager
from pathlib import Path
from typing import Final

from health_bridge.private_files import (
    ensure_private_file,
    repair_private_file_mode,
)
from health_bridge.storage._database_lock_files import (
    SQLITE_PRIVATE_SIDECAR_SUFFIXES,
    require_quiescent_database,
)
from health_bridge.storage._database_locks import (
    database_access_lock,
    database_lifecycle_lock,
)
from health_bridge.storage._database_migrations import (
    apply_initial_migration as _apply_initial_migration,
)
from health_bridge.storage._database_migrations import (
    apply_migration as _apply_migration,
)
from health_bridge.storage._database_migrations import (
    delivery_receipt_migration_is_complete as _delivery_receipt_migration_is_complete,
)
from health_bridge.storage._database_migrations import (
    migration_was_applied as _migration_was_applied,
)
from health_bridge.storage._migration_backup_files import DELIVERY_RECEIPT_MIGRATION_ID

__all__ = [
    "connect_database",
    "connect_readonly_database",
    "database_access_lock",
    "database_lifecycle_lock",
    "exclusive_database_maintenance",
    "initialize_database",
]

MIGRATION_IDS: Final = (
    "001_initial",
    "002_sync_window",
    "003_receiver_tokens",
    "004_pairing_invitations",
    "005_pairing_devices",
    "006_sleep_session_revisions",
    "007_sleep_baseline_namespaces",
    DELIVERY_RECEIPT_MIGRATION_ID,
    "009_pairing_transport",
    "010_electrocardiograms",
    "011_medication_dose_events",
    "012_lab_results",
    "013_intake_context",
    "014_intake_context_tokens",
    "015_range_guards",
    "016_source_scoped_types",
    "017_daily_projection_state",
    "018_daily_projection_fence_order",
    "019_catalogue_coverage_index",
    "020_mailbox_enrollment",
    "021_uv_raw_aggregation",
)


def _protect_database_files(db_path: Path) -> tuple[int, int]:
    identity = ensure_private_file(db_path)
    for suffix in SQLITE_PRIVATE_SIDECAR_SUFFIXES:
        sidecar = Path(f"{db_path}{suffix}")
        if not sidecar.exists() and not sidecar.is_symlink():
            continue
        try:
            repair_private_file_mode(sidecar, optional_sidecar=True)
        except FileNotFoundError:
            continue
    return identity


@contextmanager
def connect_database(db_path: Path) -> Generator[sqlite3.Connection, None, None]:
    with (
        database_lifecycle_lock(db_path, exclusive=False, create=True),
        _connect_database_under_lifecycle(db_path) as connection,
    ):
        yield connection


@contextmanager
def _connect_database_under_lifecycle(
    db_path: Path,
) -> Generator[sqlite3.Connection, None, None]:
    with database_access_lock(db_path, exclusive=False, create=True):
        protected_identity = _protect_database_files(db_path)
        try:
            connection = sqlite3.connect(db_path)
            try:
                with connection:
                    opened_identity = _protect_database_files(db_path)
                    if opened_identity != protected_identity:
                        message = f"database path changed before SQLite open: {db_path}"
                        raise OSError(message)
                    _ = connection.execute("pragma foreign_keys = on")
                    yield connection
            finally:
                connection.close()
        finally:
            _ = _protect_database_files(db_path)


@contextmanager
def exclusive_database_maintenance(db_path: Path) -> Generator[None, None, None]:
    with (
        database_lifecycle_lock(db_path, exclusive=True, create=False),
        database_access_lock(db_path, exclusive=True, create=False),
    ):
        require_quiescent_database(db_path)
        yield


@contextmanager
def connect_readonly_database(
    db_path: Path,
) -> Generator[sqlite3.Connection, None, None]:
    with database_access_lock(
        db_path,
        exclusive=True,
        create=False,
        nonblocking=True,
    ):
        require_quiescent_database(db_path)
        resolved = db_path.resolve(strict=True)
        uri = f"{resolved.as_uri()}?mode=ro&immutable=1"
        connection = sqlite3.connect(uri, uri=True)
        try:
            with connection:
                _ = connection.execute("pragma query_only = on")
                _ = connection.execute("pragma foreign_keys = on")
                yield connection
        finally:
            connection.close()


def initialize_database(db_path: Path) -> None:
    pre_receipt_recheck_required = False
    with connect_database(db_path) as connection:
        try:
            _apply_pre_receipt_migrations(connection, db_path)
            if _delivery_receipt_migration_is_complete(connection, db_path):
                _apply_post_receipt_migrations(connection, db_path)
                return
        except sqlite3.Error:
            connection.rollback()
            pre_receipt_recheck_required = True
    with (
        database_lifecycle_lock(db_path, exclusive=True, create=True),
        _connect_database_under_lifecycle(db_path) as connection,
    ):
        if pre_receipt_recheck_required:
            _apply_pre_receipt_migrations(connection, db_path)
        _apply_migration(connection, DELIVERY_RECEIPT_MIGRATION_ID, db_path)
        _apply_post_receipt_migrations(connection, db_path)


_INITIALIZED_DATABASES: dict[str, tuple[int, int]] = {}
_INITIALIZED_DATABASES_LOCK: Final = threading.Lock()


def ensure_database_initialized(db_path: Path) -> None:
    """Run ``initialize_database`` once per process for each database file.

    The key is the file's device and inode, so a file that is unlinked and
    recreated is initialized again. Request-time auth calls take the lock-free
    fast path. Limit: a file overwritten in place (same inode, e.g. a restore
    that copies over it) is not re-checked until the process restarts, and a
    restore should restart the receiver anyway.
    """
    key = str(db_path.resolve())
    try:
        stat_result = db_path.stat()
    except FileNotFoundError:
        stat_result = None
    if stat_result is not None:
        identity = (stat_result.st_dev, stat_result.st_ino)
        if _INITIALIZED_DATABASES.get(key) == identity:
            return
    with _INITIALIZED_DATABASES_LOCK:
        initialize_database(db_path)
        stat_result = db_path.stat()
        _INITIALIZED_DATABASES[key] = (stat_result.st_dev, stat_result.st_ino)


def _apply_pre_receipt_migrations(
    connection: sqlite3.Connection,
    db_path: Path,
) -> None:
    _apply_initial_migration(connection, db_path, MIGRATION_IDS[0])
    for migration_id in MIGRATION_IDS[1:]:
        if migration_id == DELIVERY_RECEIPT_MIGRATION_ID:
            return
        if _migration_was_applied(connection, migration_id):
            continue
        _apply_migration(connection, migration_id, db_path)


def _apply_post_receipt_migrations(
    connection: sqlite3.Connection,
    db_path: Path,
) -> None:
    receipt_index = MIGRATION_IDS.index(DELIVERY_RECEIPT_MIGRATION_ID)
    for migration_id in MIGRATION_IDS[receipt_index + 1 :]:
        if _migration_was_applied(connection, migration_id):
            continue
        _apply_migration(connection, migration_id, db_path)
