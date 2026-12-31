import contextlib
import hashlib
import ipaddress
import json
import logging
import math
import re
import socket

# noqa: RUF100 -- no-excuse marker "# noqa: SIZE_OK": cohesive HTTP framing and mappings.
import sqlite3
import time
from collections import OrderedDict, deque
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from datetime import UTC, datetime
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Lock, Semaphore, Timer
from typing import (
    ClassVar,
    Final,
    Self,
    TypeAlias,
    assert_never,
    cast,
    final,
)
from urllib.parse import urlparse

from pydantic import BaseModel, ConfigDict, ValidationError, model_validator
from typing_extensions import override

from health_bridge.mailbox.connections import (
    MailboxConnectionError,
    MailboxConnectionErrorCode,
    MailboxConnectionStore,
)
from health_bridge.receiver._mailbox_key_models import (
    MailboxKeyStoreError,
    strict_base64url_decode,
)
from health_bridge.receiver.batch_acceptance import BatchAcceptanceInput
from health_bridge.receiver.direct_http_acceptance import (
    DirectBatchAccepted,
    DirectBatchPayloadInvalid,
    DirectBatchPrincipalMismatch,
    DirectBatchSleepBaselineConflict,
    DirectBatchStorageUnavailable,
    DirectHTTPAcceptance,
)
from health_bridge.receiver.intake_context_acceptance import (
    OperationResult,
    accept_batch,
)
from health_bridge.receiver.intake_tokens import (
    INTAKE_TOKEN_PREFIX_LENGTH,
    IntakeTokenPrincipal,
    authenticate_intake_token,
)
from health_bridge.receiver.invitations import (
    PairingInvitationError,
    PairingRedemptionCompletion,
    redeem_pairing_invitation,
)
from health_bridge.receiver.mailbox_keys import MailboxKeyStore
from health_bridge.receiver.mailbox_pairing import (
    MailboxPairingCompletion,
    provision_mailbox_connection,
)
from health_bridge.receiver.mailbox_runtime import MailboxRuntimeWorker
from health_bridge.receiver.rejection_counter import RejectionCounter
from health_bridge.receiver.tokens import (
    ReceiverTokenPrincipal,
    authenticate_receiver_token_principal,
)
from health_bridge.receiver.transports import ReceiverTransport
from health_bridge.storage.database import (
    connect_database,
    database_lifecycle_lock,
    initialize_database,
)
from health_bridge.storage.models import IngestResult

_MAILBOX_SHUTDOWN_ERROR = "mailbox_runtime_shutdown_incomplete"
_LOGGER = logging.getLogger(__name__)

MAX_BATCH_BYTES: Final = 5_000_000
_MAX_REQUEST_LINE_BYTES: Final = 65_536
# Per-read inactivity timeout, and the absolute deadline for a whole request head.
DEFAULT_REQUEST_TIMEOUT_SECONDS: Final = 30.0
# Connections served at once, counted from accept until the handler finishes.
# Extra connections are closed without a response so a silent client cannot
# pin one thread and file descriptor each.
MAX_CONCURRENT_CONNECTIONS: Final = 64
# Connections one client address may hold at once, so one peer cannot take every slot.
MAX_CONNECTIONS_PER_CLIENT: Final = 8
# Wall-clock budget for the body and its handling, after the request head arrived.
DEFAULT_REQUEST_DEADLINE_SECONDS: Final = 300.0
MAX_PAIRING_REDEEM_BYTES: Final = 4_096
INTAKE_CONTEXT_CAPABILITIES_PATH: Final = "/v1/intake-context/capabilities"
INTAKE_CONTEXT_BATCHES_PATH: Final = "/v1/intake-context/batches"
MAX_INTAKE_OPERATIONS: Final = 100
INTAKE_CONTEXT_SCHEMA: Final = "healthrelay.intake-context"
INTAKE_CONTEXT_VERSIONS: Final = ["1.0"]
INTAKE_CONTEXT_FEATURES: Final = ["upsert", "delete", "link_projection"]
PAIRING_REDEEM_LIMIT: Final = 5
# Opt-in trusted proxy mode (off by default). Only when the direct peer is loopback
# is X-Forwarded-For read, and a single valid address then keys the per-client
# budget. Anything else (missing, malformed, or a chain) shares one bucket.
FORWARDED_FOR_HEADER: Final = "X-Forwarded-For"
PROXIED_UNKNOWN_CLIENT_KEY: Final = "proxied-unknown"
# A local process can fake a fresh forwarded address per request, so every redeem in
# proxy mode also draws from one global budget this many times the per-client one.
PAIRING_GLOBAL_MULTIPLIER: Final = 10
PAIRING_GLOBAL_KEY: Final = "all"
# Ceilings for the configurable limits. The pairing budget is the only brute-force
# guard on pairing redemption, so it cannot be raised without bound.
MAX_PAIRING_REDEEM_ATTEMPTS: Final = 20
MAX_CONNECTIONS_PER_CLIENT_LIMIT: Final = 64
PAIRING_REDEEM_WINDOW_SECONDS: Final = 60
PAIRING_REDEEM_MAX_CLIENTS: Final = 1_024
INTAKE_RATE_LIMIT_COUNT: Final = 60
INTAKE_RATE_LIMIT_WINDOW_SECONDS: Final = 60.0
INTAKE_RATE_LIMIT_MAX_TOKENS: Final = 1_024
# Capabilities get their own, smaller budget, so a client polling them never spends the
# batch budget its uploads need. The response is privately cacheable for five minutes.
INTAKE_CAPABILITIES_RATE_LIMIT_COUNT: Final = 30
INTAKE_CAPABILITIES_RATE_LIMIT_WINDOW_SECONDS: Final = 60.0
# POST /v1/batches gets its own per-token budget, apart from the intake routes. The app
# drains a backlog in bursts (a 2026-10-20 flush sent 79 in one minute), so the cap sits
# well above that. Kept well under a runaway client budget; see the P2 review on #180.
BATCH_RATE_LIMIT_COUNT: Final = 120
BATCH_RATE_LIMIT_WINDOW_SECONDS: Final = 60.0
INTAKE_CAPABILITIES_CACHE_CONTROL: Final = "private, max-age=300"
JsonPayloadValue: TypeAlias = (
    bool | int | str | list[str] | list[dict[str, str | int | None]] | dict[str, str]
)
JsonPayload: TypeAlias = dict[str, JsonPayloadValue]


class PairingRedeemRequest(BaseModel):
    model_config: ClassVar[ConfigDict] = ConfigDict(extra="forbid", frozen=True)

    invitation_secret: str | None = None
    invitation_code: str | None = None
    installation_id: str
    device_credential: str
    platform: str
    device_signing_public_key: str | None = None
    device_agreement_public_key: str | None = None

    @model_validator(mode="after")
    def exactly_one_credential(self) -> Self:
        if (self.invitation_secret is None) == (self.invitation_code is None):
            message = "exactly one invitation credential is required"
            raise ValueError(message)
        if (self.device_signing_public_key is None) != (
            self.device_agreement_public_key is None
        ):
            message = "mailbox device keys must be provided together"
            raise ValueError(message)
        return self


@final
class PairingRedeemRateLimiter:
    def __init__(
        self,
        *,
        max_attempts: int = PAIRING_REDEEM_LIMIT,
        window_seconds: float = PAIRING_REDEEM_WINDOW_SECONDS,
        max_clients: int = PAIRING_REDEEM_MAX_CLIENTS,
        clock: Callable[[], float] | None = None,
    ) -> None:
        self.max_attempts = max_attempts
        self.window_seconds = window_seconds
        self.max_clients = max_clients
        self.clock = time.monotonic if clock is None else clock
        self._attempts: OrderedDict[str, deque[float]] = OrderedDict()
        self._lock = Lock()

    def allow(self, client_key: str) -> bool:
        now = self.clock()
        cutoff = now - self.window_seconds
        with self._lock:
            attempts = self._attempts.get(client_key)
            if attempts is None:
                if len(self._attempts) >= self.max_clients:
                    _ = self._attempts.popitem(last=False)
                attempts = deque[float]()
                self._attempts[client_key] = attempts
            else:
                self._attempts.move_to_end(client_key)
            while attempts and attempts[0] <= cutoff:
                _ = attempts.popleft()
            if len(attempts) >= self.max_attempts:
                return False
            attempts.append(now)
            return True


def pairing_client_key(
    peer: str,
    forwarded_for: str | None,
    *,
    trust_forwarded_for: bool,
) -> str:
    """Return the key that the pairing budget is charged to.

    Without trusted proxy mode, or when the direct peer is not loopback, the peer
    address is the key. With it, a loopback peer's single valid forwarded address
    replaces the peer, so devices behind one ``tailscale serve`` no longer share
    one budget.
    """
    if not trust_forwarded_for or forwarded_for is None:
        return peer
    try:
        peer_address = ipaddress.ip_address(peer)
    except ValueError:
        return peer
    if isinstance(peer_address, ipaddress.IPv6Address) and peer_address.ipv4_mapped:
        peer_address = peer_address.ipv4_mapped
    if not peer_address.is_loopback:
        return peer
    parts = [part.strip() for part in forwarded_for.split(",")]
    if len(parts) != 1:
        return PROXIED_UNKNOWN_CLIENT_KEY
    try:
        return str(ipaddress.ip_address(parts[0]))
    except ValueError:
        return PROXIED_UNKNOWN_CLIENT_KEY


@final
class IntakeRateLimiter:
    """Sliding-window limiter over authenticated intake token prefixes.

    One key per token prefix, so one producer's noisy client cannot spend
    another's budget. Keys are dropped once their window empties, and the
    oldest key is evicted past ``max_tokens``, keeping memory bounded no
    matter how many distinct prefixes arrive.
    """

    def __init__(
        self,
        *,
        max_batches: int = INTAKE_RATE_LIMIT_COUNT,
        window_seconds: float = INTAKE_RATE_LIMIT_WINDOW_SECONDS,
        max_tokens: int = INTAKE_RATE_LIMIT_MAX_TOKENS,
        clock: Callable[[], float] | None = None,
    ) -> None:
        if max_batches < 1:
            msg = "intake rate limit count must be at least 1"
            raise ValueError(msg)
        if not window_seconds > 0:
            msg = "intake rate limit window must be positive"
            raise ValueError(msg)
        self.max_batches = max_batches
        self.window_seconds = window_seconds
        self.max_tokens = max_tokens
        self.clock = time.monotonic if clock is None else clock
        self._hits: OrderedDict[str, deque[float]] = OrderedDict()
        self._lock = Lock()

    @property
    def tracked_clients(self) -> tuple[str, ...]:
        with self._lock:
            return tuple(self._hits)

    def allow(self, token_prefix: str) -> bool:
        """Count one batch for this token, or refuse when the window is full."""
        with self._lock:
            now = self.clock()
            cutoff = now - self.window_seconds
            self._drop_idle_keys(cutoff)
            hits = self._hits.get(token_prefix)
            if hits is None:
                if len(self._hits) >= self.max_tokens:
                    _ = self._hits.popitem(last=False)
                hits = deque[float]()
                self._hits[token_prefix] = hits
            else:
                self._hits.move_to_end(token_prefix)
            while hits and hits[0] <= cutoff:
                _ = hits.popleft()
            if len(hits) >= self.max_batches:
                return False
            hits.append(now)
            return True

    def retry_after_seconds(self, token_prefix: str) -> int:
        """Whole seconds until the oldest counted batch leaves the window."""
        with self._lock:
            now = self.clock()
            cutoff = now - self.window_seconds
            hits = self._hits.get(token_prefix)
            if hits is None:
                return 1
            window = [hit for hit in hits if hit > cutoff]
        if not window:
            return 1
        return max(1, math.ceil(window[0] + self.window_seconds - now))

    def _drop_idle_keys(self, cutoff: float) -> None:
        for key in [
            key for key, hits in self._hits.items() if not hits or hits[-1] <= cutoff
        ]:
            _ = self._hits.pop(key)


_INTAKE_LIMITER_LOCK = Lock()
_CLIENT_CONNECTIONS_LOCK = Lock()


class ReceiverBindError(OSError):
    """The receiver could not bind its listening socket."""

    def __init__(self, host: str, port: int, cause: OSError) -> None:
        reason = cause.strerror or str(cause)
        super().__init__(f"Could not listen on {host}:{port}: {reason.lower()}")


class ReceiverHTTPServer(ThreadingHTTPServer):
    address_family: int = socket.AF_INET
    # Class-level defaults so a subclass that skips __init__ still works.
    request_timeout_seconds = DEFAULT_REQUEST_TIMEOUT_SECONDS
    request_deadline_seconds = DEFAULT_REQUEST_DEADLINE_SECONDS
    max_connections_per_client = MAX_CONNECTIONS_PER_CLIENT
    intake_rate_limit_count: int = INTAKE_RATE_LIMIT_COUNT
    intake_rate_limit_window_seconds: float = INTAKE_RATE_LIMIT_WINDOW_SECONDS
    batch_rate_limit_count: int = BATCH_RATE_LIMIT_COUNT

    def __init__(  # noqa: PLR0913 - explicit transport dependencies.
        self,
        host: str,
        port: int,
        db_path: Path,
        *,
        mailbox_key_store: MailboxKeyStore | None = None,
        mailbox_connection_store: MailboxConnectionStore | None = None,
        mailbox_worker: MailboxRuntimeWorker | None = None,
        intake_context_enabled: bool = False,
        request_timeout_seconds: float = DEFAULT_REQUEST_TIMEOUT_SECONDS,
        intake_rate_limit_count: int = INTAKE_RATE_LIMIT_COUNT,
        intake_rate_limit_window_seconds: float = INTAKE_RATE_LIMIT_WINDOW_SECONDS,
        batch_rate_limit_count: int = BATCH_RATE_LIMIT_COUNT,
        max_connections: int = MAX_CONCURRENT_CONNECTIONS,
        max_connections_per_client: int = MAX_CONNECTIONS_PER_CLIENT,
        pairing_redeem_attempts: int = PAIRING_REDEEM_LIMIT,
        trust_forwarded_for: bool = False,
        request_deadline_seconds: float = DEFAULT_REQUEST_DEADLINE_SECONDS,
        rejection_counter: RejectionCounter | None = None,
    ) -> None:
        self.db_path: Path = db_path
        self.intake_context_enabled: bool = intake_context_enabled
        self.request_timeout_seconds: float = request_timeout_seconds
        self.intake_rate_limit_count = intake_rate_limit_count
        self.intake_rate_limit_window_seconds = intake_rate_limit_window_seconds
        self.batch_rate_limit_count = batch_rate_limit_count
        self.batch_limiter: IntakeRateLimiter = IntakeRateLimiter(
            max_batches=batch_rate_limit_count,
            window_seconds=BATCH_RATE_LIMIT_WINDOW_SECONDS,
        )
        self.mailbox_key_store: MailboxKeyStore | None = mailbox_key_store
        self.mailbox_connection_store: MailboxConnectionStore | None = (
            mailbox_connection_store
        )
        self.mailbox_worker: MailboxRuntimeWorker | None = mailbox_worker
        self.pairing_redeem_limiter: PairingRedeemRateLimiter = (
            PairingRedeemRateLimiter(
                max_attempts=pairing_redeem_attempts,
            )
        )
        self.trust_forwarded_for: bool = trust_forwarded_for
        self.pairing_global_limiter: PairingRedeemRateLimiter = (
            PairingRedeemRateLimiter(
                max_attempts=pairing_redeem_attempts * PAIRING_GLOBAL_MULTIPLIER,
                max_clients=1,
            )
        )
        self.intake_limiter: IntakeRateLimiter = IntakeRateLimiter(
            max_batches=intake_rate_limit_count,
            window_seconds=intake_rate_limit_window_seconds,
        )
        self.intake_capabilities_limiter: IntakeRateLimiter = IntakeRateLimiter(
            max_batches=INTAKE_CAPABILITIES_RATE_LIMIT_COUNT,
            window_seconds=INTAKE_CAPABILITIES_RATE_LIMIT_WINDOW_SECONDS,
        )
        self.max_connections: int = max_connections
        self.max_connections_per_client: int = max_connections_per_client
        self.request_deadline_seconds: float = request_deadline_seconds
        self._client_connections: dict[str, int] = {}
        self._connection_slots: Semaphore = Semaphore(max_connections)
        self._rejection_counter: RejectionCounter = (
            RejectionCounter() if rejection_counter is None else rejection_counter
        )
        if ":" in host:
            self.address_family = socket.AF_INET6
        if not 1 <= max_connections_per_client <= MAX_CONNECTIONS_PER_CLIENT_LIMIT:
            msg = (
                "max_connections_per_client must be 1 to "
                f"{MAX_CONNECTIONS_PER_CLIENT_LIMIT}"
            )
            raise ValueError(msg)
        if not 1 <= pairing_redeem_attempts <= MAX_PAIRING_REDEEM_ATTEMPTS:
            msg = f"pairing_redeem_attempts must be 1 to {MAX_PAIRING_REDEEM_ATTEMPTS}"
            raise ValueError(msg)
        try:
            super().__init__((host, port), ReceiverRequestHandler)
        except OSError as exc:
            raise ReceiverBindError(host, port, exc) from exc

    @override
    def process_request(
        self,
        request: object,  # noqa: RUF100 -- stdlib override; no-excuse "# noqa: OBJECT_OK".
        client_address: object,  # noqa: RUF100 -- stdlib override; no-excuse "# noqa: OBJECT_OK".
    ) -> None:
        """Start a handler thread only while the global and per-client caps allow."""
        address = cast("tuple[str, int]", client_address)[0]
        slots = self.connection_slots
        if not slots.acquire(blocking=False):
            self.rejection_counter.record("connection_refused")
            self.shutdown_request(cast("socket.socket", request))
            return
        if not self._admit_client(address):
            slots.release()
            self.rejection_counter.record("connection_refused")
            self.shutdown_request(cast("socket.socket", request))
            return
        try:
            super().process_request(
                cast("socket.socket", request), cast("tuple[str, int]", client_address)
            )
        except BaseException:
            self._release_connection(address)
            raise

    @override
    def process_request_thread(
        self,
        request: object,  # noqa: RUF100 -- stdlib override; no-excuse "# noqa: OBJECT_OK".
        client_address: object,  # noqa: RUF100 -- stdlib override; no-excuse "# noqa: OBJECT_OK".
    ) -> None:
        address = cast("tuple[str, int]", client_address)[0]
        try:
            super().process_request_thread(
                cast("socket.socket", request), cast("tuple[str, int]", client_address)
            )
        finally:
            self._release_connection(address)

    def _admit_client(self, address: str) -> bool:
        """Count one more connection from this address if it is under its cap."""
        with _CLIENT_CONNECTIONS_LOCK:
            counts = self.client_connections
            if counts.get(address, 0) >= self.max_connections_per_client:
                return False
            counts[address] = counts.get(address, 0) + 1
            return True

    def _release_connection(self, address: str) -> None:
        with _CLIENT_CONNECTIONS_LOCK:
            counts = self.client_connections
            remaining = counts.get(address, 0) - 1
            if remaining > 0:
                counts[address] = remaining
            else:
                del counts[address]
        self.connection_slots.release()

    @property
    def client_connections(self) -> dict[str, int]:
        """Open connections per client address, created if __init__ was bypassed."""
        counts: dict[str, int] | None = getattr(self, "_client_connections", None)
        if counts is None:
            counts = {}
            self._client_connections = counts
        return counts

    @override
    def server_close(self) -> None:
        # Report rejections still waiting in an open window before going away. Flushed
        # after the listener closes so no new connection can add to it; a daemon handler
        # still mid-request at exit may record after this, and is best effort.
        super().server_close()
        self.rejection_counter.flush_if_due(force=True)

    @property
    def rejection_counter(self) -> RejectionCounter:
        """The rejection counter, built on first use if __init__ was bypassed."""
        counter: RejectionCounter | None = getattr(self, "_rejection_counter", None)
        if counter is None:
            with _INTAKE_LIMITER_LOCK:
                counter = getattr(self, "_rejection_counter", None)
                if counter is None:
                    counter = RejectionCounter()
                    self._rejection_counter = counter
        return counter

    @property
    def connection_slots(self) -> Semaphore:
        """The connection-cap semaphore, built on first use if __init__ was bypassed."""
        slots = getattr(self, "_connection_slots", None)
        if slots is None:
            with _INTAKE_LIMITER_LOCK:
                slots = getattr(self, "_connection_slots", None)
                if slots is None:
                    slots = Semaphore(
                        getattr(self, "max_connections", MAX_CONCURRENT_CONNECTIONS)
                    )
                    self._connection_slots = slots
        return slots

    @property
    def limiter(self) -> IntakeRateLimiter:
        """The intake limiter, built on first use if __init__ was bypassed."""
        limiter = getattr(self, "intake_limiter", None)
        if limiter is None:
            with _INTAKE_LIMITER_LOCK:
                limiter = getattr(self, "intake_limiter", None)
                if limiter is None:
                    limiter = IntakeRateLimiter(
                        max_batches=self.intake_rate_limit_count,
                        window_seconds=self.intake_rate_limit_window_seconds,
                    )
                    self.intake_limiter = limiter
        return limiter

    @property
    def batches_limiter(self) -> IntakeRateLimiter:
        """The /v1/batches limiter, built on first use if __init__ was bypassed."""
        limiter = getattr(self, "batch_limiter", None)
        if limiter is None:
            with _INTAKE_LIMITER_LOCK:
                limiter = getattr(self, "batch_limiter", None)
                if limiter is None:
                    limiter = IntakeRateLimiter(
                        max_batches=getattr(
                            self, "batch_rate_limit_count", BATCH_RATE_LIMIT_COUNT
                        ),
                        window_seconds=BATCH_RATE_LIMIT_WINDOW_SECONDS,
                    )
                    self.batch_limiter = limiter
        return limiter

    @property
    def capabilities_limiter(self) -> IntakeRateLimiter:
        """The capabilities limiter, built on first use if __init__ was bypassed."""
        limiter = getattr(self, "intake_capabilities_limiter", None)
        if limiter is None:
            with _INTAKE_LIMITER_LOCK:
                limiter = getattr(self, "intake_capabilities_limiter", None)
                if limiter is None:
                    limiter = IntakeRateLimiter(
                        max_batches=INTAKE_CAPABILITIES_RATE_LIMIT_COUNT,
                        window_seconds=INTAKE_CAPABILITIES_RATE_LIMIT_WINDOW_SECONDS,
                    )
                    self.intake_capabilities_limiter = limiter
        return limiter

    @override
    def handle_error(
        self,
        request: object,  # noqa: RUF100 -- stdlib override; no-excuse "# noqa: OBJECT_OK".
        client_address: object,  # noqa: RUF100 -- stdlib override; no-excuse "# noqa: OBJECT_OK".
    ) -> None:
        """Suppress socketserver's default traceback and client-address dump."""


@dataclass
class _MailboxProvisioningTransaction:
    key_store: MailboxKeyStore | None
    connection_store: MailboxConnectionStore | None
    device_signing_public_key: str | None
    device_agreement_public_key: str | None
    completion: MailboxPairingCompletion | None = None

    def __call__(self, redemption: PairingRedemptionCompletion) -> None:
        match redemption.transport:
            case ReceiverTransport.DIRECT:
                return
            case ReceiverTransport.MAILBOX:
                pass
        if self.key_store is None or self.connection_store is None:
            raise MailboxTransportUnavailableError
        if (
            self.device_signing_public_key is None
            or self.device_agreement_public_key is None
        ):
            raise MailboxConnectionError(MailboxConnectionErrorCode.MALFORMED)
        _validate_mailbox_public_keys(
            self.device_signing_public_key,
            self.device_agreement_public_key,
        )
        self.completion = provision_mailbox_connection(
            connection_store=self.connection_store,
            key_store=self.key_store,
            installation_id_hash=redemption.installation_id_hash,
            device_signing_public_key=self.device_signing_public_key,
            device_agreement_public_key=self.device_agreement_public_key,
        )


class MailboxTransportUnavailableError(Exception):
    pass


class ReceiverRequestHandler(BaseHTTPRequestHandler):
    _response_started: bool = False
    _request_started: bool = False
    raw_requestline: bytes = b""
    _deadline_timer: Timer | None = None
    _deadline_expired: bool = False
    _deadline_generation: int = 0
    # Shared by all handlers: the critical sections only flip flags and shut down.
    _deadline_lock: ClassVar[Lock] = Lock()

    @override
    def setup(self) -> None:
        super().setup()
        connection = cast("socket.socket", self.connection)
        connection.settimeout(self.receiver_server.request_timeout_seconds)

    @override
    def end_headers(self) -> None:
        self._response_started = True
        super().end_headers()

    @override
    def handle_one_request(self) -> None:
        self._response_started = False
        self._request_started = False
        # A timeout may occur before the request line has been parsed.
        self.requestline: str = ""
        self.request_version: str = self.default_request_version
        self.command: str = ""
        self.raw_requestline = b""
        self.close_connection: bool = True
        self.receiver_server.rejection_counter.flush_if_due()
        try:
            self._read_and_dispatch_request()
        except TimeoutError:
            # Only a request the client actually started can miss its deadline; an
            # idle keep-alive connection timing out is not a rejection.
            if self._deadline_has_expired() and self._request_was_started():
                self.receiver_server.rejection_counter.record("deadline_expired")
            self._finish_failed_request(HTTPStatus.REQUEST_TIMEOUT, "request_timeout")
        except Exception as exc:  # noqa: BLE001 -- privacy-safe request boundary.
            _LOGGER.error("%s", type(exc).__name__)  # noqa: TRY400 -- no traceback.
            self._finish_failed_request(
                HTTPStatus.INTERNAL_SERVER_ERROR, "internal_error"
            )

    def _read_and_dispatch_request(self) -> None:
        """Keep stdlib HTTP parsing and dispatch, with our error boundary outside."""
        receiver = self.receiver_server
        self._arm_deadline(receiver.request_timeout_seconds)
        try:
            head_ready = self._read_request_head()
            if self._deadline_has_expired():
                # Never dispatch a head the deadline cut short; a silent peek is idle.
                if head_ready or self._request_was_started():
                    self.receiver_server.rejection_counter.record("deadline_expired")
                    self._finish_failed_request(
                        HTTPStatus.REQUEST_TIMEOUT, "request_timeout"
                    )
                return
            if not head_ready:
                return
            # The head arrived in time. The body and its handling get their own
            # bounded budget, so a trickled body cannot hold the thread indefinitely.
            self._arm_deadline(receiver.request_deadline_seconds)
            self._dispatch_request()
        finally:
            self._disarm_deadline()

    def _dispatch_request(self) -> None:
        method_name = "do_" + self.command
        if not hasattr(self, method_name):
            self.send_error(
                HTTPStatus.NOT_IMPLEMENTED,
                f"Unsupported method ({self.command!r})",
            )
            return
        method = cast("Callable[[], None]", getattr(self, method_name))
        method()
        self.wfile.flush()

    def _read_request_head(self) -> bool:
        """Read and parse the request line and headers; True when a request is ready."""
        # Wait for the first byte separately: a timeout before it is an idle
        # keep-alive connection, a timeout after it is a stalled request.
        peek = cast("Callable[[int], bytes] | None", getattr(self.rfile, "peek", None))
        if peek is not None:
            if not peek(1):
                self.close_connection = True
                return False
            self._request_started = True
        self.raw_requestline = self.rfile.readline(_MAX_REQUEST_LINE_BYTES + 1)
        if len(self.raw_requestline) > _MAX_REQUEST_LINE_BYTES:
            self.request_version = ""
            self.send_error(HTTPStatus.REQUEST_URI_TOO_LONG)
            return False
        if not self.raw_requestline:
            self.close_connection = True
            return False
        return self.parse_request()

    def _arm_deadline(self, seconds: float) -> None:
        """Start a wall-clock deadline for the current phase of this request."""
        with self._deadline_lock:
            self._cancel_deadline_locked()
            self._deadline_generation += 1
            generation = self._deadline_generation
            self._deadline_expired = False
            timer = Timer(seconds, self._expire_deadline, args=(generation,))
            timer.daemon = True
            self._deadline_timer = timer
        timer.start()

    def _expire_deadline(self, generation: int) -> None:
        with self._deadline_lock:
            if generation != self._deadline_generation or self._deadline_timer is None:
                return
            self._deadline_expired = True
            connection = cast("socket.socket", self.connection)
            # Shutting down only the read side wakes a blocked read with EOF,
            # so the reply can still be written.
            with contextlib.suppress(OSError):
                connection.shutdown(socket.SHUT_RD)

    def _deadline_has_expired(self) -> bool:
        with self._deadline_lock:
            return self._deadline_expired

    def _disarm_deadline(self) -> None:
        with self._deadline_lock:
            self._cancel_deadline_locked()

    def _cancel_deadline_locked(self) -> None:
        timer = self._deadline_timer
        self._deadline_timer = None
        self._deadline_generation += 1
        if timer is not None:
            timer.cancel()

    def _request_was_started(self) -> bool:
        return bool(self.raw_requestline) or self._request_started

    def _finish_failed_request(self, status: HTTPStatus, error: str) -> None:
        self.close_connection = True
        if self._response_started or not self._request_was_started():
            return
        if self.request_version == "HTTP/0.9":
            # The request line was never parsed; answer with a real status line.
            self.request_version = "HTTP/1.0"
        # Discard an unfinished response before replacing it with the fixed error.
        pending_headers = cast(
            "list[bytes] | None", getattr(self, "_headers_buffer", None)
        )
        if pending_headers is not None:
            pending_headers.clear()
        try:
            self._reject_body(status, error, close_connection=True)
        except OSError:
            # A disconnected or timed-out peer may no longer accept a response.
            return

    @property
    def receiver_server(self) -> ReceiverHTTPServer:
        return cast("ReceiverHTTPServer", self.server)

    @override
    def log_message(
        self,
        format: str,
        *_args: object,  # noqa: RUF100 -- stdlib override; no-excuse "# noqa: OBJECT_OK".
    ) -> None:
        """Keep request paths and client addresses out of default stderr logs."""

    def do_GET(self) -> None:
        path = urlparse(self.path).path
        if path == INTAKE_CONTEXT_CAPABILITIES_PATH and self._intake_enabled():
            self._handle_intake_capabilities()
            return
        if path != "/health":
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not_found"})
            return
        receiver_server = getattr(self, "server", None)
        worker = (
            receiver_server.mailbox_worker
            if isinstance(receiver_server, ReceiverHTTPServer)
            else None
        )
        worker_error = None if worker is None else worker.health_error()
        if worker is not None and worker_error is not None:
            status = (
                HTTPStatus.INTERNAL_SERVER_ERROR
                if worker.terminal_error()
                else HTTPStatus.SERVICE_UNAVAILABLE
            )
            self._send_json(
                status,
                {
                    "status": "error" if worker.terminal_error() else "degraded",
                    "error": worker_error,
                    "service": "health-bridge-receiver",
                    "local_first_default": True,
                },
            )
            return
        self._send_json(
            HTTPStatus.OK,
            {
                "status": "ok",
                "service": "health-bridge-receiver",
                "local_first_default": True,
            },
        )

    def do_POST(self) -> None:  # noqa: PLR0911, C901
        path = urlparse(self.path).path
        if path == "/v1/pairing/redeem":
            self._handle_pairing_redeem()
            return
        if path == INTAKE_CONTEXT_BATCHES_PATH and self._intake_enabled():
            self._handle_intake_batches()
            return
        if path != "/v1/batches":
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not_found"})
            return
        principal = self._authorize_batch_request()
        if principal is None:
            return
        # Counted per authenticated token after auth; the body is left unread on 429.
        if not self._admit_intake_request(
            self.receiver_server.batches_limiter, key_on_full_token=True
        ):
            return
        body = self._read_body()
        if body is None:
            return
        result = DirectHTTPAcceptance(self.receiver_server.db_path).accept(
            BatchAcceptanceInput(exact_bytes=body, principal=principal)
        )
        # BasedPyright rejects an unreachable default; terminal assert_never follows.
        match result:  # noqa: RUF100 -- no-excuse marker "# noqa: MATCH_OK"
            case DirectBatchAccepted(ingest_result=ingest_result):
                self._send_json(
                    HTTPStatus.ACCEPTED,
                    _response_for_ingest_result(ingest_result),
                )
                return
            case DirectBatchPayloadInvalid():
                self._send_json(
                    HTTPStatus.UNPROCESSABLE_ENTITY,
                    {"error": "payload does not match health_bridge.batch.v1 schema"},
                )
                return
            case DirectBatchPrincipalMismatch():
                self._send_json(
                    HTTPStatus.FORBIDDEN,
                    {"error": "source_principal_mismatch"},
                )
                return
            case DirectBatchSleepBaselineConflict(
                minimum_reset_epoch=minimum_reset_epoch
            ):
                self._send_json(
                    HTTPStatus.CONFLICT,
                    {
                        "error": "sleep_baseline_reset_epoch_conflict",
                        "minimum_reset_epoch": minimum_reset_epoch,
                    },
                )
                return
            case DirectBatchStorageUnavailable():
                self._send_json(
                    HTTPStatus.INTERNAL_SERVER_ERROR,
                    {"error": "records could not be stored"},
                )
                return
        assert_never(result)

    def _handle_pairing_redeem(self) -> None:
        server = self.receiver_server
        # Every header line counts: duplicate lines joined with a comma form a chain,
        # which the key function refuses to trust, so a second line cannot be used to
        # pick the value that is read.
        forwarded_lines = self.headers.get_all(FORWARDED_FOR_HEADER)
        client_key = pairing_client_key(
            self.client_address[0],
            ", ".join(forwarded_lines) if forwarded_lines else None,
            trust_forwarded_for=server.trust_forwarded_for,
        )
        allowed = server.pairing_redeem_limiter.allow(client_key)
        if allowed and server.trust_forwarded_for:
            allowed = server.pairing_global_limiter.allow(PAIRING_GLOBAL_KEY)
        if not allowed:
            self._send_json(
                HTTPStatus.TOO_MANY_REQUESTS,
                {"error": "pairing_rate_limited"},
                extra_headers={"Retry-After": str(PAIRING_REDEEM_WINDOW_SECONDS)},
            )
            return
        body = self._read_body(
            max_bytes=MAX_PAIRING_REDEEM_BYTES,
            too_large_error="pairing_request_too_large",
        )
        if body is None:
            return
        try:
            payload = PairingRedeemRequest.model_validate_json(body)
            provisioning = _mailbox_provisioning_transaction(
                self.receiver_server,
                payload,
            )
            completion = redeem_pairing_invitation(
                self.receiver_server.db_path,
                invitation_secret=payload.invitation_secret,
                invitation_code=payload.invitation_code,
                installation_id=payload.installation_id,
                device_credential=payload.device_credential,
                platform=payload.platform,
                before_commit=provisioning,
            )
            mailbox_completion = provisioning.completion
        except (PairingInvitationError, ValidationError):
            self._send_json(
                HTTPStatus.BAD_REQUEST,
                {"error": "pairing_invitation_invalid"},
            )
            return
        except MailboxConnectionError as exc:
            status, error = _mailbox_connection_error_response(exc)
            self._send_json(status, {"error": error})
            return
        except MailboxTransportUnavailableError:
            self._send_json(
                HTTPStatus.SERVICE_UNAVAILABLE,
                {"error": "mailbox_transport_unavailable"},
            )
            return
        except (MailboxKeyStoreError, sqlite3.Error, OSError):
            self._send_json(
                HTTPStatus.INTERNAL_SERVER_ERROR,
                {"error": "pairing_temporarily_unavailable"},
            )
            return
        response: JsonPayload = {
            "schema_id": "health_bridge.receiver_pairing_completion.v1",
            "schema_version": "1.0.0",
            "label": completion.label,
            "receiver_url": completion.receiver_url,
        }
        if mailbox_completion is not None:
            response.update(
                {
                    "mailbox_protocol_version": 1,
                    "mailbox_receiver_id": mailbox_completion.receiver_id,
                    "mailbox_device_id": mailbox_completion.device_id,
                    "mailbox_receiver_binding_id": (
                        mailbox_completion.receiver_binding_id
                    ),
                    "mailbox_connection_generation": (
                        mailbox_completion.connection_generation
                    ),
                    "mailbox_receiver_signing_public_key": (
                        mailbox_completion.receiver_signing_public_key
                    ),
                    "mailbox_receiver_agreement_public_key": (
                        mailbox_completion.receiver_agreement_public_key
                    ),
                    "mailbox_receiver_signing_key_id": (
                        mailbox_completion.receiver_signing_key_id
                    ),
                    "mailbox_receiver_agreement_key_id": (
                        mailbox_completion.receiver_agreement_key_id
                    ),
                }
            )
        self._send_json(HTTPStatus.OK, response)

    def _intake_enabled(self) -> bool:
        server = getattr(self, "server", None)
        return bool(getattr(server, "intake_context_enabled", False))

    def _bearer_token(self) -> str | None:
        authorization = self.headers.get("Authorization", "")
        scheme, separator, token = authorization.partition(" ")
        # This is an empty parsed header field, not a credential literal.
        empty_token = token == ""  # nosec B105
        if separator == "" or scheme.lower() != "bearer" or empty_token:
            return None
        return token

    def _send_unauthorized(self) -> None:
        self.receiver_server.rejection_counter.record("unauthenticated")
        self._send_json(
            HTTPStatus.UNAUTHORIZED,
            {"error": "unauthorized"},
            extra_headers={"WWW-Authenticate": "Bearer"},
        )

    def _authorize_intake_request(self) -> IntakeTokenPrincipal | None:
        """Return the intake principal, or send 401 (unknown) or 403 (batch token)."""
        token = self._bearer_token()
        if token is None:
            self._send_unauthorized()
            return None
        db_path = self.receiver_server.db_path
        try:
            principal = authenticate_intake_token(db_path, token)
            is_batch_token = (
                principal is None
                and authenticate_receiver_token_principal(db_path, token) is not None
            )
        except (sqlite3.Error, OSError):
            self._send_json(
                HTTPStatus.INTERNAL_SERVER_ERROR,
                {"error": "authentication_temporarily_unavailable"},
            )
            return None
        if principal is not None:
            return principal
        if is_batch_token:
            self.receiver_server.rejection_counter.record("unauthenticated")
            self._send_json(HTTPStatus.FORBIDDEN, {"error": "wrong_token_type"})
        else:
            self._send_unauthorized()
        return None

    def _handle_intake_capabilities(self) -> None:
        if self._authorize_intake_request() is None:
            return
        if not self._admit_intake_request(self.receiver_server.capabilities_limiter):
            return
        self._send_json(
            HTTPStatus.OK,
            {
                "schema": INTAKE_CONTEXT_SCHEMA,
                "supported_versions": INTAKE_CONTEXT_VERSIONS,
                "max_body_bytes": MAX_BATCH_BYTES,
                "max_operations": MAX_INTAKE_OPERATIONS,
                "authentication": {
                    "scheme": "bearer",
                    "header": "Authorization",
                    # The token type names the credential class; it is not a secret.
                    "token_type": "intake",  # nosec B105
                },
                "features": INTAKE_CONTEXT_FEATURES,
            },
            # Vary: a cached copy is reusable only for the same credential.
            extra_headers={
                "Cache-Control": INTAKE_CAPABILITIES_CACHE_CONTROL,
                "Vary": "Authorization",
            },
        )

    def _admit_intake_request(
        self, limiter: IntakeRateLimiter, *, key_on_full_token: bool = False
    ) -> bool:
        """Count this request for its token; answer 429 and close when over.

        Batch tokens may be operator-chosen, so their key is a digest of the whole
        token and two tokens sharing a prefix never share a budget.
        """
        token = self._bearer_token()
        if token is None:
            limiter_key = ""
        elif key_on_full_token:
            limiter_key = hashlib.sha256(token.encode()).hexdigest()
        else:
            limiter_key = token[:INTAKE_TOKEN_PREFIX_LENGTH]
        if limiter.allow(limiter_key):
            return True
        self.close_connection = True
        self._send_json(
            HTTPStatus.TOO_MANY_REQUESTS,
            {"error": "rate_limited"},
            extra_headers={
                "Retry-After": str(limiter.retry_after_seconds(limiter_key)),
                "Connection": "close",
            },
        )
        return False

    def _handle_intake_batches(self) -> None:  # noqa: PLR0911
        principal = self._authorize_intake_request()
        if principal is None:
            return
        # Counted per authenticated token, so a rejected request never spends
        # another producer's budget; the body is left unread on 429.
        if not self._admit_intake_request(self.receiver_server.limiter):
            return
        body = self._read_body(close_on_reject=True)
        if body is None:
            return
        try:
            document = cast("object", json.loads(body))
        except (ValueError, RecursionError):
            document = None
        if not isinstance(document, dict):
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "invalid_json"})
            return
        producer = cast("dict[str, object]", document).get("producer_id")
        if producer != principal.producer_id:
            self._send_json(HTTPStatus.FORBIDDEN, {"error": "producer_mismatch"})
            return
        operations = cast("dict[str, object]", document).get("operations")
        if (
            isinstance(operations, list)
            and len(cast("list[object]", operations)) > MAX_INTAKE_OPERATIONS
        ):
            self._send_json(
                HTTPStatus.REQUEST_ENTITY_TOO_LARGE,
                {"error": "too_many_operations"},
            )
            return
        try:
            with connect_database(self.receiver_server.db_path) as connection:
                results = accept_batch(
                    connection,
                    owner_id=principal.owner_id,
                    payload=body,
                    received_at=datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ"),
                )
        except (sqlite3.Error, OSError):
            self._send_json(
                HTTPStatus.INTERNAL_SERVER_ERROR,
                {"error": "records could not be stored"},
            )
            return
        expected = (
            len(cast("list[object]", operations)) if isinstance(operations, list) else 0
        )
        # One result per operation or the batch is invalid. A batch that fails
        # validation as a whole stores nothing; should any operation have been
        # committed before a mismatch shows, the 400 tells the producer to retry
        # the whole batch, and committed operations then return as duplicate.
        if not results or len(results) != expected:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "invalid_batch"})
            return
        self._send_json(
            HTTPStatus.OK,
            {"results": [_result_json(result) for result in results]},
        )

    def _authorize_batch_request(self) -> ReceiverTokenPrincipal | None:
        try:
            principal = self._authenticated_principal()
            is_intake_token = principal is None and self._is_intake_token()
        except (sqlite3.Error, OSError):
            self._send_json(
                HTTPStatus.INTERNAL_SERVER_ERROR,
                {"error": "authentication_temporarily_unavailable"},
            )
            return None
        if principal is not None:
            return principal
        if is_intake_token:
            self.receiver_server.rejection_counter.record("unauthenticated")
            self._send_json(HTTPStatus.FORBIDDEN, {"error": "wrong_token_type"})
            return None
        self._send_unauthorized()
        return None

    def _is_intake_token(self) -> bool:
        token = self._bearer_token()
        return (
            token is not None
            and authenticate_intake_token(self.receiver_server.db_path, token)
            is not None
        )

    def _authenticated_principal(self) -> ReceiverTokenPrincipal | None:
        authorization = self.headers.get("Authorization", "")
        scheme, separator, token = authorization.partition(" ")
        # This is an empty parsed header field, not a credential literal.
        empty_token = token == ""  # nosec B105
        if separator == "" or scheme.lower() != "bearer" or empty_token:
            return None
        return authenticate_receiver_token_principal(
            self.receiver_server.db_path,
            token,
        )

    def _read_body(
        self,
        *,
        max_bytes: int = MAX_BATCH_BYTES,
        too_large_error: str = "batch_too_large",
        close_on_reject: bool = False,
    ) -> bytes | None:
        values = self.headers.get_all("Content-Length")
        if values is None or len(values) == 0:
            self._reject_body(
                HTTPStatus.LENGTH_REQUIRED,
                "content_length_required",
                close_connection=close_on_reject,
            )
            return None
        if len(values) != 1:
            self._reject_body(
                HTTPStatus.BAD_REQUEST,
                "invalid_content_length",
                close_connection=close_on_reject,
            )
            return None
        # RFC 9110: 1*DIGIT, surrounded by optional whitespace (space or tab).
        value = values[0].strip(" \t")
        if re.fullmatch(r"[0-9]+", value) is None:
            self._reject_body(
                HTTPStatus.BAD_REQUEST,
                "invalid_content_length",
                close_connection=close_on_reject,
            )
            return None
        # Leading zeros carry no value. More significant digits than the limit has
        # cannot fit; checking that first keeps int() below the interpreter's
        # integer-string conversion limit.
        significant = value.lstrip("0") or "0"
        if len(significant) > len(str(max_bytes)) or int(significant) > max_bytes:
            self._reject_body(
                HTTPStatus.REQUEST_ENTITY_TOO_LARGE,
                too_large_error,
                close_connection=close_on_reject,
            )
            return None
        body = self.rfile.read(int(significant))
        if len(body) != int(significant) and self._deadline_has_expired():
            raise TimeoutError
        return body

    def _reject_body(
        self,
        status: HTTPStatus,
        error: str,
        *,
        close_connection: bool,
    ) -> None:
        """Reject on headers alone; never read the body, optionally close."""
        if close_connection:
            self.close_connection = True
            self._send_json(
                status,
                {"error": error},
                extra_headers={"Connection": "close"},
            )
            return
        self._send_json(status, {"error": error})

    def _send_json(
        self,
        status: HTTPStatus,
        payload: Mapping[str, JsonPayloadValue],
        extra_headers: dict[str, str] | None = None,
    ) -> None:
        response_body = json.dumps(
            payload,
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(response_body)))
            if extra_headers is not None:
                for header_name, header_value in extra_headers.items():
                    self.send_header(header_name, header_value)
            self.end_headers()
            _ = self.wfile.write(response_body)
        except (BrokenPipeError, ConnectionResetError):
            return


def _validate_connection_limits(
    max_connections_per_client: int,
    pairing_redeem_attempts: int,
) -> None:
    if not 1 <= max_connections_per_client <= MAX_CONNECTIONS_PER_CLIENT_LIMIT:
        msg = (
            "max_connections_per_client must be 1 to "
            f"{MAX_CONNECTIONS_PER_CLIENT_LIMIT}"
        )
        raise ValueError(msg)
    if not 1 <= pairing_redeem_attempts <= MAX_PAIRING_REDEEM_ATTEMPTS:
        msg = f"pairing_redeem_attempts must be 1 to {MAX_PAIRING_REDEEM_ATTEMPTS}"
        raise ValueError(msg)


def build_receiver_server(  # noqa: PLR0913 - explicit transport dependencies.
    db_path: Path,
    host: str,
    port: int,
    *,
    mailbox_key_store: MailboxKeyStore | None = None,
    mailbox_connection_store: MailboxConnectionStore | None = None,
    intake_context_enabled: bool = False,
    request_timeout_seconds: float = DEFAULT_REQUEST_TIMEOUT_SECONDS,
    mailbox_worker: MailboxRuntimeWorker | None = None,
    intake_rate_limit_count: int = INTAKE_RATE_LIMIT_COUNT,
    intake_rate_limit_window_seconds: float = INTAKE_RATE_LIMIT_WINDOW_SECONDS,
    batch_rate_limit_count: int = BATCH_RATE_LIMIT_COUNT,
    max_connections_per_client: int = MAX_CONNECTIONS_PER_CLIENT,
    pairing_redeem_attempts: int = PAIRING_REDEEM_LIMIT,
    trust_forwarded_for: bool = False,
) -> ReceiverHTTPServer:
    # Refuse out-of-range limits before the database is touched.
    _validate_connection_limits(max_connections_per_client, pairing_redeem_attempts)
    initialize_database(db_path)
    return ReceiverHTTPServer(
        host=host,
        port=port,
        db_path=db_path,
        mailbox_key_store=mailbox_key_store,
        mailbox_connection_store=mailbox_connection_store,
        intake_context_enabled=intake_context_enabled,
        request_timeout_seconds=request_timeout_seconds,
        mailbox_worker=mailbox_worker,
        intake_rate_limit_count=intake_rate_limit_count,
        intake_rate_limit_window_seconds=intake_rate_limit_window_seconds,
        batch_rate_limit_count=batch_rate_limit_count,
        max_connections_per_client=max_connections_per_client,
        pairing_redeem_attempts=pairing_redeem_attempts,
        trust_forwarded_for=trust_forwarded_for,
    )


def _validate_mailbox_public_keys(
    device_signing_public_key: str,
    device_agreement_public_key: str,
) -> None:
    try:
        _ = strict_base64url_decode(device_signing_public_key, 32)
        _ = strict_base64url_decode(device_agreement_public_key, 32)
    except MailboxKeyStoreError as exc:
        raise MailboxConnectionError(MailboxConnectionErrorCode.MALFORMED) from exc


def _mailbox_provisioning_transaction(
    server: ReceiverHTTPServer,
    payload: PairingRedeemRequest,
) -> _MailboxProvisioningTransaction:
    return _MailboxProvisioningTransaction(
        key_store=server.mailbox_key_store,
        connection_store=server.mailbox_connection_store,
        device_signing_public_key=payload.device_signing_public_key,
        device_agreement_public_key=payload.device_agreement_public_key,
    )


def _mailbox_connection_error_response(
    error: MailboxConnectionError,
) -> tuple[HTTPStatus, str]:
    if error.code is MailboxConnectionErrorCode.MALFORMED:
        return HTTPStatus.BAD_REQUEST, "mailbox_pairing_invalid"
    if error.code is MailboxConnectionErrorCode.CONFLICT:
        return HTTPStatus.CONFLICT, "mailbox_pairing_conflict"
    return HTTPStatus.INTERNAL_SERVER_ERROR, "pairing_temporarily_unavailable"


def serve_receiver(  # noqa: PLR0913 - transport dependencies are explicit.
    db_path: Path,
    host: str,
    port: int,
    *,
    mailbox_key_store: MailboxKeyStore | None = None,
    mailbox_connection_store: MailboxConnectionStore | None = None,
    mailbox_root: Path | None = None,
    intake_context_enabled: bool = False,
    request_timeout_seconds: float = DEFAULT_REQUEST_TIMEOUT_SECONDS,
    on_listening: Callable[[str, int], None] | None = None,
    max_connections_per_client: int = MAX_CONNECTIONS_PER_CLIENT,
    pairing_redeem_attempts: int = PAIRING_REDEEM_LIMIT,
    trust_forwarded_for: bool = False,
) -> None:
    worker = (
        MailboxRuntimeWorker(db_path=db_path, mailbox_root=mailbox_root)
        if mailbox_root is not None
        else None
    )
    with (
        build_receiver_server(
            db_path=db_path,
            host=host,
            port=port,
            mailbox_key_store=mailbox_key_store,
            mailbox_connection_store=mailbox_connection_store,
            mailbox_worker=worker,
            intake_context_enabled=intake_context_enabled,
            request_timeout_seconds=request_timeout_seconds,
            max_connections_per_client=max_connections_per_client,
            pairing_redeem_attempts=pairing_redeem_attempts,
            trust_forwarded_for=trust_forwarded_for,
        ) as server,
        database_lifecycle_lock(db_path, exclusive=False, create=False),
    ):
        if on_listening is not None:
            bound_host, bound_port = server.server_address[:2]
            on_listening(str(bound_host), int(bound_port))
        if worker is not None:
            worker.start()
        try:
            server.serve_forever()
        finally:
            if worker is not None and worker.stop() is False:
                raise RuntimeError(_MAILBOX_SHUTDOWN_ERROR)


def _response_for_ingest_result(result: IngestResult) -> dict[str, str | int]:
    return {
        "status": result.status,
        "source": "receiver",
        "source_count": result.source_count,
        "health_type_count": result.health_type_count,
        "sample_count": result.sample_count,
        "workout_count": result.workout_count,
        "sleep_session_count": result.sleep_session_count,
        "deleted_record_count": result.deleted_record_count,
        "sync_cursor_count": result.sync_cursor_count,
    }


_FIXED_DETAILS: Final = {
    "stale_revision": "stale revision",
    "domain_conflict": "domain conflict",
    "projection_conflict": "projection conflict",
    "permanent_failure": "validation failed",
    "retryable_failure": "retry later",
}


def _result_json(result: OperationResult) -> dict[str, str | int | None]:
    """Serialise a result; ``detail`` is a fixed message, never request data."""
    return {
        "operation_id": result.operation_id,
        "result": result.result,
        "accepted_revision": result.accepted_revision,
        "projection_sequence": result.projection_sequence,
        "server_cursor": result.server_cursor,
        "current_revision": result.current_revision,
        "detail": _FIXED_DETAILS.get(result.result),
    }


def server_port(server: ReceiverHTTPServer) -> int:
    return cast("tuple[str, int]", server.server_address)[1]
