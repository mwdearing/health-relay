"""The connection cap and pairing budget reach the server built by serve."""

from __future__ import annotations

from typing import TYPE_CHECKING

from health_bridge.receiver.server import build_receiver_server

if TYPE_CHECKING:
    from pathlib import Path


def test_build_receiver_server_applies_configured_limits(tmp_path: Path) -> None:
    with build_receiver_server(
        db_path=tmp_path / "health.sqlite",
        host="127.0.0.1",
        port=0,
        max_connections_per_client=12,
        pairing_redeem_attempts=9,
    ) as server:
        assert server.max_connections_per_client == 12
        assert server.pairing_redeem_limiter.max_attempts == 9
