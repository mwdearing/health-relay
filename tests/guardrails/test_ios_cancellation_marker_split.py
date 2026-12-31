from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
VIEW_MODEL = ROOT / "ios/HealthBridgeCompanion/App/HealthBridgeCompanionViewModel.swift"
MARKER = "domain=swift.cancellationerror"


def _describe_body(source: str) -> str:
    start = source.index("    private func describe(_ error: Error) -> String {")
    return source[start : source.index("\n    }\n", start)]


def test_describe_never_adds_the_ios_pause_marker() -> None:
    assert MARKER not in _describe_body(VIEW_MODEL.read_text(encoding="utf-8"))


def test_automatic_failure_sites_add_the_marker_for_cancellations() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    assert "private func describeAutomaticFailure(_ error: Error) -> String {" in source
    assert source.count("describeAutomaticFailure(error)") == 4
