from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
VIEW_MODEL = ROOT / "ios/HealthBridgeCompanion/App/HealthBridgeCompanionViewModel.swift"
FILE_OUTBOX = (
    ROOT
    / "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/FileOutbox.swift"
)


def test_flush_quarantine_failure_does_not_escape_the_upload_catch() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    start = source.index("// Resending the same bytes can never succeed")
    failed = "outbox.noteDiagnosticDelivery(itemID: item.id, outcome: .failed)"
    end = source.index(failed, start)
    block = source[start:end]

    assert "try? outbox.quarantineItemReturningCheckpoint(" in block
    assert "try outbox.quarantineItemReturningCheckpoint(" not in block


def test_quarantine_outcome_names_the_rejected_item() -> None:
    source = FILE_OUTBOX.read_text(encoding="utf-8")
    start = source.index("public func quarantineItemReturningCheckpoint(")
    end = source.index("public func quarantinedItems()", start)
    block = source[start:end]

    # A duplicate payload reuses the stored copy; the outcome still names this item.
    assert "record: record," in block
    assert "duplicate ?? record" not in block
