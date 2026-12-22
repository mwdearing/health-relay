from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FACTORY = (
    ROOT
    / "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore"
    / "ElectrocardiogramSyncBatchFactory.swift"
)


def test_ecg_too_large_to_send_alone_is_sent_summary_only() -> None:
    source = FACTORY.read_text(encoding="utf-8")
    assert (
        "HealthBridgeBatchEncoder().encodedByteCount(of: electrocardiogram)" in source
    )
    assert "> OutboundBatchSizePolicy.defaultMaxRecordBytesPerBatch" in source
    assert "voltagesMicrovolts: nil" in source
