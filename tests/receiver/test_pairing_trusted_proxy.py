"""#198: trusted proxy mode keys the pairing budget on the forwarded client address.

The mode is off by default. When on, only a loopback peer's single valid forwarded
address is used as the key. Client-supplied values that are malformed or chained
share one bucket, and a global budget stops a local process from faking a fresh
address on every request.
"""

from pathlib import Path

import pytest

from health_bridge.receiver.server import (
    PROXIED_UNKNOWN_CLIENT_KEY,
    PairingRedeemRateLimiter,
    ReceiverHTTPServer,
    pairing_client_key,
)


def test_default_mode_ignores_the_forwarded_header() -> None:
    key = pairing_client_key("127.0.0.1", "198.51.100.7", trust_forwarded_for=False)
    assert key == "127.0.0.1"


def test_trusted_mode_uses_a_single_forwarded_address_from_a_loopback_peer() -> None:
    key = pairing_client_key("127.0.0.1", "198.51.100.7", trust_forwarded_for=True)
    assert key == "198.51.100.7"


def test_trusted_mode_ignores_the_header_from_a_non_loopback_peer() -> None:
    key = pairing_client_key("198.51.100.9", "203.0.113.1", trust_forwarded_for=True)
    assert key == "198.51.100.9"


def test_trusted_mode_without_the_header_keeps_the_peer() -> None:
    key = pairing_client_key("127.0.0.1", None, trust_forwarded_for=True)
    assert key == "127.0.0.1"


@pytest.mark.parametrize(
    "forwarded",
    [
        "",
        "   ",
        "not-an-address",
        "198.51.100.7, 203.0.113.1",
        "198.51.100.7,",
        "198.51.100.7 203.0.113.1",
    ],
)
def test_malformed_or_chained_values_share_one_bucket(forwarded: str) -> None:
    key = pairing_client_key("127.0.0.1", forwarded, trust_forwarded_for=True)
    assert key == PROXIED_UNKNOWN_CLIENT_KEY


def test_ipv6_loopback_peer_is_trusted_and_normalised() -> None:
    key = pairing_client_key("::1", "2001:DB8::0001", trust_forwarded_for=True)
    assert key == "2001:db8::1"


def test_spoofed_addresses_hit_the_global_budget(tmp_path: Path) -> None:
    server = ReceiverHTTPServer(
        host="127.0.0.1",
        port=0,
        db_path=tmp_path / "receiver.sqlite",
        pairing_redeem_attempts=2,
        trust_forwarded_for=True,
    )
    try:
        # Given a local process that fakes a fresh forwarded address on every request
        admitted = 0
        for index in range(100):
            key = pairing_client_key(
                "127.0.0.1",
                f"198.51.100.{index % 250 + 1}",
                trust_forwarded_for=True,
            )
            if server.pairing_redeem_limiter.allow(key) and (
                server.pairing_global_limiter.allow("all")
            ):
                admitted += 1
        # Then the global budget caps admissions, not the per-address budget
        assert admitted == 2 * 10
    finally:
        server.server_close()


def test_default_server_has_no_global_gate(tmp_path: Path) -> None:
    server = ReceiverHTTPServer(
        host="127.0.0.1",
        port=0,
        db_path=tmp_path / "receiver.sqlite",
    )
    try:
        assert server.trust_forwarded_for is False
        assert isinstance(server.pairing_global_limiter, PairingRedeemRateLimiter)
    finally:
        server.server_close()


def test_duplicate_forwarded_lines_join_into_a_chain_and_share_one_bucket() -> None:
    # The handler joins every X-Forwarded-For line with ", " before keying, so a
    # second line makes a chain that cannot pick the value that is trusted.
    joined = "198.51.100.7, 198.51.100.8"
    key = pairing_client_key("127.0.0.1", joined, trust_forwarded_for=True)
    assert key == PROXIED_UNKNOWN_CLIENT_KEY


def test_ipv4_mapped_loopback_peer_is_trusted() -> None:
    key = pairing_client_key(
        "::ffff:127.0.0.1", "198.51.100.7", trust_forwarded_for=True
    )
    assert key == "198.51.100.7"
