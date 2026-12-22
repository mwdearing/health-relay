from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore"
FACTORY = CORE / "ElectrocardiogramSyncBatchFactory.swift"
VIEW_MODEL = ROOT / "ios/HealthBridgeCompanion/App/HealthBridgeCompanionViewModel.swift"


def test_omitted_waveforms_are_counted_on_the_phone() -> None:
    factory = FACTORY.read_text(encoding="utf-8")
    view_model = VIEW_MODEL.read_text(encoding="utf-8")

    assert "public static func omittedWaveformCount(" in factory
    assert "@Published private(set) var omittedWaveformCount = 0" in view_model
    assert (
        "omittedWaveformCount = ElectrocardiogramSyncBatchFactory.omittedWaveformCount("
        in view_model
    )


def test_receiver_payload_gains_no_omission_field() -> None:
    factory = FACTORY.read_text(encoding="utf-8")

    # The count stays on the phone; the uploaded ECG record keeps its existing fields.
    assert "omitted" not in factory.split("omittedWaveformCount")[0]
