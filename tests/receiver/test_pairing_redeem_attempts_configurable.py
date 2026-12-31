"""#198: the pairing-redeem attempt cap is configurable per receiver server."""

from pathlib import Path

import pytest

from health_bridge.receiver.server import ReceiverHTTPServer, build_receiver_server


def test_default_pairing_redeem_cap_is_unchanged(tmp_path: Path) -> None:
    server = build_receiver_server(tmp_path / "receiver.sqlite", "127.0.0.1", 0)
    try:
        limiter = server.pairing_redeem_limiter
        assert all(limiter.allow("198.51.100.2") for _ in range(5))
        assert not limiter.allow("198.51.100.2")
    finally:
        server.server_close()


def test_raised_pairing_redeem_cap_admits_more_attempts(tmp_path: Path) -> None:
    server = build_receiver_server(tmp_path / "receiver.sqlite", "127.0.0.1", 0)
    server.server_close()

    raised = ReceiverHTTPServer(
        host="127.0.0.1",
        port=0,
        db_path=tmp_path / "receiver.sqlite",
        pairing_redeem_attempts=9,
    )
    try:
        limiter = raised.pairing_redeem_limiter
        assert all(limiter.allow("198.51.100.2") for _ in range(9))
        assert not limiter.allow("198.51.100.2")
    finally:
        raised.server_close()


def test_limits_above_the_ceiling_are_refused_by_the_server(tmp_path: Path) -> None:
    with pytest.raises(ValueError, match="pairing_redeem_attempts"):
        _ = build_receiver_server(
            db_path=tmp_path / "h.sqlite",
            host="127.0.0.1",
            port=0,
            pairing_redeem_attempts=1_000_000,
        )
    with pytest.raises(ValueError, match="max_connections_per_client"):
        _ = build_receiver_server(
            db_path=tmp_path / "h.sqlite",
            host="127.0.0.1",
            port=0,
            max_connections_per_client=10_000,
        )
