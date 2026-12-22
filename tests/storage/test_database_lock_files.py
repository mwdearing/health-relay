import os
from pathlib import Path

import pytest

from health_bridge.storage import _database_lock_files as lock_files


def test_open_database_lock_fd_returns_fd_for_a_private_database(
    tmp_path: Path,
) -> None:
    db_path = tmp_path / "health.sqlite"
    _ = db_path.write_bytes(b"")
    db_path.chmod(0o600)
    fd = lock_files.open_database_lock_fd(db_path, create=False)
    os.close(fd)


def test_open_database_lock_fd_refuses_an_unlinked_database_without_retry(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # The database is unlinked between the open and the fstat, so the opened
    # inode has a zero link count. The lock open must refuse it, not repair it.
    db_path = tmp_path / "health.sqlite"
    _ = db_path.write_bytes(b"")
    db_path.chmod(0o600)
    real_open = os.open

    def open_then_unlink(path: os.PathLike[str] | str, flags: int, *args: int) -> int:
        fd = real_open(path, flags, *args)
        if Path(path) == db_path:
            db_path.unlink()
        return fd

    monkeypatch.setattr(os, "open", open_then_unlink)
    with pytest.raises(OSError, match="invalid database file"):
        _ = lock_files.open_database_lock_fd(db_path, create=False)
