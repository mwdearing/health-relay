"""#290: the status line never shows the diagnostic suffix (domain and code)."""

from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
VIEW_MODEL = ROOT / "ios/HealthBridgeCompanion/App/HealthBridgeCompanionViewModel.swift"
STATUS_MARKERS = ("statusMessage", "setStatus(")


def _source() -> str:
    return VIEW_MODEL.read_text(encoding="utf-8")


def test_status_helper_cuts_the_diagnostic_suffix() -> None:
    source = _source()
    assert "private func describeForStatus(_ error: Error) -> String {" in source
    start = source.index("private func describeForStatus")
    assert 'range(of: " | domain=")' in source[start : start + 400]


def test_status_lines_use_the_status_helper() -> None:
    offending: list[str] = []
    for number, line in enumerate(_source().splitlines(), start=1):
        if (
            any(marker in line for marker in STATUS_MARKERS)
            and "describe(error)" in line
        ):
            offending.append(f"{number}: {line.strip()}")
    assert not offending, "use describeForStatus on status lines: " + "; ".join(
        offending
    )
