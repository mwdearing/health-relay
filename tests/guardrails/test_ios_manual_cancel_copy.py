from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore"
VIEW_MODEL = ROOT / "ios/HealthBridgeCompanion/App/HealthBridgeCompanionViewModel.swift"
UX_STATE = CORE / "CompanionUXState.swift"


def test_manual_sync_cancellation_never_shows_the_ios_pause_copy() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")

    # The iOS expiry handler cancels only the automatic owner, so manual paths
    # must not use the iOS pause copy.
    assert "markManualSyncPausedByIOS" not in source
    assert "CompanionSyncNowCompletion.pausedByIOSMessage" not in source
    # Four call sites plus the definition.
    assert source.count("markManualSyncCancelled()") == 5


def test_manual_cancel_copy_is_defined() -> None:
    source = UX_STATE.read_text(encoding="utf-8")

    assert "public static let manualCancelledMessage" in source
