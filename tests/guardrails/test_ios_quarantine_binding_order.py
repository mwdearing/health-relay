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
    """Return the quarantine closure body, from its header to the matching brace."""
    source = UPLOADER.read_text(encoding="utf-8")
    header = "quarantine: { itemID, rejection, statusCode in"
    start = source.index(header)
    depth = 0
    for offset in range(start + len(header) - 1, len(source)):
        char = source[offset]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return source[start : offset + 1]
    message = "quarantine closure has no closing brace"
    raise AssertionError(message)


def test_binding_is_checked_before_quarantine() -> None:
    closure = _closure()
    guard_at = closure.index("BackgroundQuarantineBinding.require(")
    quarantine_at = closure.index("outbox.quarantineItemReturningCheckpoint(")
    assert guard_at < quarantine_at


def test_missing_binding_throws_instead_of_dropping_the_checkpoint() -> None:
    closure = _closure()
    assert "BackgroundQuarantineBinding.require(" in closure
    assert "if let outcome, let bindingID" not in closure
