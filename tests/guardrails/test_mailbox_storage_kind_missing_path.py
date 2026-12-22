"""Missing mailbox paths must report unknown before any volume lookup."""

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore"
SOURCE = CORE / "MailboxKeyStorage.swift"
EXISTENCE_GUARD = re.compile(
    r"guard\s+FileManager\.default\.fileExists\(atPath:\s*url\.path\)\s+else\s*\{\s*return\s+\.unknown\s*\}"
)


def _function_body(source: str, name: str) -> str:
    match = re.search(rf"func {name}\([^)]*\)[^{{]*\{{", source)
    if match is None:
        message = f"{name} not found"
        raise AssertionError(message)
    depth = 0
    for index in range(match.end() - 1, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[match.end() : index]
    message = f"{name} body is not closed"
    raise AssertionError(message)


def test_missing_path_returns_unknown_before_any_volume_lookup() -> None:
    body = _function_body(
        SOURCE.read_text(encoding="utf-8"), "systemMailboxStorageKind"
    )
    existence_guard = EXISTENCE_GUARD.search(body)
    assert existence_guard is not None, (
        "missing-path guard returning .unknown is absent"
    )
    volume_lookup = body.find("volumeIsLocalKey")
    assert volume_lookup > existence_guard.end(), (
        "volume lookup must come after the existence guard"
    )
