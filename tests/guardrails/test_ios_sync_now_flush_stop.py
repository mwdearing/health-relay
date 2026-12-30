from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
VIEW_MODEL = ROOT / "ios/HealthBridgeCompanion/App/HealthBridgeCompanionViewModel.swift"


def _flush_body() -> str:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    start = source.index("private func flushPendingOutbox(")
    end = source.index("\n    }\n", start)
    return source[start:end]


def test_only_sync_now_stops_the_flush_on_a_server_rejection() -> None:
    body = _flush_body()
    # The rejection stop is gated by the parameter, so background callers carry on.
    assert "stopOnServerRejection: Bool = false" in body
    gate = body.index("if stopOnServerRejection, serverRejection != nil {")
    stop = body.index("return false", gate)
    assert stop - gate < 400
    # The rejection is found by scanning every failure, before the gate reads it.
    assert body.index("CompanionSyncNowCompletion.isServerRejection(") < gate


def test_manual_sync_passes_the_stop_flag() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    assert "flushPendingOutbox(stopOnServerRejection: true)" in source
    manual = source[source.index("private func performManualSync()") :]
    assert "flushPendingOutbox(stopOnServerRejection: true)" in manual.split(
        "\n    }\n", 1
    )[0] or ("flushPendingOutbox(stopOnServerRejection: true)" in manual[:4000])
