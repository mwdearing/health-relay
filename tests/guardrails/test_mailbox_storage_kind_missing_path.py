from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore"
SOURCE = CORE / "MailboxKeyStorage.swift"


def test_missing_path_is_unknown_not_local() -> None:
    source = SOURCE.read_text(encoding="utf-8")
    assert "FileManager.default.fileExists(atPath: url.path)" in source
    assert "report unknown rather than local." in source
