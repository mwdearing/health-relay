from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
VIEW_MODEL = ROOT / "ios/HealthBridgeCompanion/App/HealthBridgeCompanionViewModel.swift"
FLUSH_SIGNATURE = "private func flushPendingOutbox("
MANUAL_SYNC_SIGNATURE = "private func performManualSync()"
STOP_CALL = "flushPendingOutbox(stopOnServerRejection: true)"


def _line_comment_end(source: str, index: int) -> int:
    end = source.find("\n", index)
    return len(source) if end == -1 else end


def _block_comment_end(source: str, index: int) -> int:
    # Swift block comments nest.
    depth = 0
    cursor = index
    while cursor < len(source):
        if source.startswith("/*", cursor):
            depth += 1
            cursor += 2
        elif source.startswith("*/", cursor):
            depth -= 1
            cursor += 2
            if depth == 0:
                break
        else:
            cursor += 1
    return cursor


def _string_end(source: str, index: int) -> int:
    if source.startswith('"""', index):
        end = source.find('"""', index + 3)
        return len(source) if end == -1 else end + 3
    cursor = index + 1
    while cursor < len(source) and source[cursor] not in '"\n':
        cursor += 2 if source[cursor] == "\\" else 1
    return min(cursor + 1, len(source))


def _masked(source: str) -> str:
    """Return source with comments and string literals blanked, same length and offsets."""
    out = list(source)
    index = 0
    while index < len(source):
        if source.startswith("//", index):
            finish = _line_comment_end(source, index)
        elif source.startswith("/*", index):
            finish = _block_comment_end(source, index)
        elif source[index] == '"':
            finish = _string_end(source, index)
        else:
            index += 1
            continue
        for position in range(index, finish):
            if out[position] != "\n":
                out[position] = " "
        index = finish
    return "".join(out)


def _function_body(source: str, signature: str) -> str:
    """Return the function at signature, from its header through its matching brace.

    Braces inside comments and string literals are ignored.
    """
    start = source.index(signature)
    masked = _masked(source)
    open_at = masked.index("{", start)
    depth = 0
    for offset in range(open_at, len(masked)):
        char = masked[offset]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return source[start : offset + 1]
    message = f"{signature} has no closing brace"
    raise AssertionError(message)


def test_function_body_ignores_braces_in_comments_and_strings() -> None:
    source = (
        "func f() {\n"
        "    // closing } in a comment\n"
        '    let s = "open { and close } in a string"\n'
        "    /* { block } */\n"
        "    g()\n"
        "}\n"
        "func after() {}\n"
    )
    body = _function_body(source, "func f()")
    assert body.endswith("g()\n}")
    assert "func after" not in body


def _flush_body() -> str:
    return _function_body(VIEW_MODEL.read_text(encoding="utf-8"), FLUSH_SIGNATURE)


def test_only_sync_now_stops_the_flush_on_a_server_rejection() -> None:
    body = _flush_body()
    # The rejection stop is gated by the parameter, so background callers carry on.
    assert "stopOnServerRejection: Bool = false" in body
    gate = body.index("if stopOnServerRejection, serverRejection != nil {")
    # The gate must return false inside its own braces, not in a sibling branch.
    gate_body = _function_body(body[gate:], "if stopOnServerRejection")
    assert "return false" in gate_body
    # The rejection is found by scanning every failure, before the gate reads it.
    assert body.index("CompanionSyncNowCompletion.isServerRejection(") < gate


def test_manual_sync_passes_the_stop_flag() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    manual = _function_body(source, MANUAL_SYNC_SIGNATURE)
    assert STOP_CALL in manual
