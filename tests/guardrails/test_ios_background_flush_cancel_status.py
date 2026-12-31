from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
VIEW_MODEL = ROOT / "ios/HealthBridgeCompanion/App/HealthBridgeCompanionViewModel.swift"


def test_cancelled_background_flush_does_not_overwrite_the_status_line() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    start = source.index("private func flushPendingOutbox(")
    end = source.index("guard !hasPendingPairing", start)
    guard = source[start:end]

    assert "guard !Task.isCancelled else {" in guard
    cancel_block = guard[guard.index("guard !Task.isCancelled else {") :]
    assert "if stopOnServerRejection {" in cancel_block
    assert cancel_block.index("if stopOnServerRejection {") < cancel_block.index(
        "markManualSyncCancelled()"
    )


def test_stop_gate_checks_every_failure_for_a_server_rejection() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    start = source.index("private func flushPendingOutbox(")
    end = source.index("private func", start + 1)
    body = source[start:end]

    assert "serverRejection = summary.failedDescriptions.first {" in body
    assert "if stopOnServerRejection, serverRejection != nil {" in body


def test_background_failures_cannot_end_a_manual_sync_with_an_error() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    start = source.index("private func noteManualDeliveryFailure(")
    body = source[start : start + 300]

    assert "guard manualRunOwnsFailures," in body


def test_background_flush_never_records_a_manual_failure() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    start = source.index("private func flushPendingOutbox(")
    body = source[start : start + 9000]

    assert (
        "if stopOnServerRejection {\n                    noteManualDeliveryFailure("
        in body
    )
