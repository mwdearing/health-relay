# pyright: reportPrivateUsage=false
"""Edge cases from the #75 review (issue #77) for intake-setup."""

from __future__ import annotations

import os
from typing import TYPE_CHECKING

import pytest

from health_bridge.cli_receiver import (
    _intake_url_unusable_reason,
    _validate_private_secret_output_path,
)

if TYPE_CHECKING:
    from pathlib import Path


@pytest.mark.parametrize(
    "url",
    ["http://receiver.example?x=1", "http://receiver.example/#frag"],
)
def test_url_with_query_or_fragment_is_refused(url: str) -> None:
    assert _intake_url_unusable_reason(url) == "it has a query or fragment"


def test_plain_receiver_url_is_still_usable() -> None:
    assert _intake_url_unusable_reason("http://receiver.example:8443") is None


def test_fifo_destination_is_refused_before_any_read(tmp_path: Path) -> None:
    fifo = tmp_path / "token.secret"
    os.mkfifo(fifo)
    db = tmp_path / "health.sqlite"

    with pytest.raises(OSError, match="non-regular file"):
        _ = _validate_private_secret_output_path(fifo, db=db)


def test_missing_and_regular_destinations_are_accepted(tmp_path: Path) -> None:
    db = tmp_path / "health.sqlite"
    _ = _validate_private_secret_output_path(tmp_path / "new.secret", db=db)

    existing = tmp_path / "old.secret"
    existing.write_text("prefix.secret\n", encoding="utf-8")
    _ = _validate_private_secret_output_path(existing, db=db)
