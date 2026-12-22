"""#288: the background quarantine closure reads the receiver binding first.

Without a binding the cursor checkpoint cannot be applied, so the closure must refuse
(throw) before the item is moved, not after. A behaviour test needs the App target,
which only compiles on macOS, so this pins the order in source.
"""

from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
UPLOADER = (
    ROOT / "ios/HealthBridgeCompanion/App/BackgroundURLSessionOutboxUploader.swift"
)


def _closure() -> str:
    source = UPLOADER.read_text(encoding="utf-8")
    start = source.index("quarantine: { itemID, rejection, statusCode in")
    return source[start : start + 1200]


def test_binding_is_checked_before_quarantine() -> None:
    closure = _closure()
    guard_at = closure.index(
        "guard let bindingID = settingsStore.receiverBindingID else {"
    )
    quarantine_at = closure.index("outbox.quarantineItemReturningCheckpoint(")
    assert guard_at < quarantine_at


def test_missing_binding_throws_instead_of_dropping_the_checkpoint() -> None:
    closure = _closure()
    assert "throw BackgroundQuarantineError.receiverBindingMissing" in closure
    assert "if let outcome, let bindingID" not in closure
