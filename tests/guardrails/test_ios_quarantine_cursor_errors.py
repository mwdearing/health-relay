from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
VIEW_MODEL = ROOT / "ios/HealthBridgeCompanion/App/HealthBridgeCompanionViewModel.swift"


def test_quarantine_cursor_failure_is_surfaced_not_swallowed() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")

    assert "try? cursorFinalizer.completeAfterQuarantine(" not in source
    assert "try cursorFinalizer.completeAfterQuarantine(" in source
    start = source.index("try cursorFinalizer.completeAfterQuarantine(")
    block = source[start : start + 400]
    assert "failedDescriptions.append(describe(error))" in block
    assert "continue" in source[start : start + 900]
