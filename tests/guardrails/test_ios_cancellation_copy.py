from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "ios/HealthBridgeCompanion/App"
CORE = ROOT / "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore"
VIEW_MODEL = APP / "HealthBridgeCompanionViewModel.swift"
UX_STATE = CORE / "CompanionUXState.swift"


def test_bare_cancellation_gets_neutral_copy_not_the_ios_pause_message() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    assert (
        '"Sync was cancelled before it finished. | domain=swift.cancellationerror"'
        in source
    )


def test_status_sanitizer_does_not_match_any_cancellation_error_text() -> None:
    source = UX_STATE.read_text(encoding="utf-8")
    assert '"cancellationerror"' not in source
    assert 'message.contains("ios stopped background time")' in source
