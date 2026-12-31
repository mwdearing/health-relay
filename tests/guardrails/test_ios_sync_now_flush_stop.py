from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
VIEW_MODEL = ROOT / "ios/HealthBridgeCompanion/App/HealthBridgeCompanionViewModel.swift"
FLUSH_SIGNATURE = "private func flushPendingOutbox("
MANUAL_SYNC_SIGNATURE = "private func performManualSync()"
STOP_CALL = "flushPendingOutbox(stopOnServerRejection: true)"


def _function_body(source: str, signature: str) -> str:
    """Return the function at signature, from its header through its matching brace."""
    start = source.index(signature)
    open_at = source.index("{", start)
    depth = 0
    for offset in range(open_at, len(source)):
        char = source[offset]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return source[start : offset + 1]
    message = f"{signature} has no closing brace"
    raise AssertionError(message)


def _flush_body() -> str:
    return _function_body(VIEW_MODEL.read_text(encoding="utf-8"), FLUSH_SIGNATURE)


def test_only_sync_now_stops_the_flush_on_a_server_rejection() -> None:
    body = _flush_body()
    # The rejection stop is gated by the parameter, so background callers carry on.
    assert "stopOnServerRejection: Bool = false" in body
    gate = body.index("if stopOnServerRejection, serverRejection != nil {")
    # The gate must return false inside its own braces, not in a sibling branch.
    gate_body = _function_body(body[gate:], "if stopOnServerRejection")
    assert "return false" in gate_body
    # The rejection is found by scanning every failure, before the gate reads it.
    assert body.index("CompanionSyncNowCompletion.isServerRejection(") < gate


def test_manual_sync_passes_the_stop_flag() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    manual = _function_body(source, MANUAL_SYNC_SIGNATURE)
    assert STOP_CALL in manual
