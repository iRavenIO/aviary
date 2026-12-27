"""Trials and records made by hand, in the shapes of Harbor, Claude Code and Aviary."""

import json
from pathlib import Path


def answer(key, parts=(), model="claude-spike", **usage):
    given = {"input_tokens": 10, "output_tokens": 5, **usage}
    return {
        "type": "assistant",
        "message": {"id": key, "model": model, "usage": given, "content": list(parts)},
    }


def result_of(key, failed=False):
    part = {"type": "tool_result", "tool_use_id": key, "is_error": failed, "content": "x"}
    return {"type": "user", "message": {"content": [part]}}


def command(key, text):
    return {"type": "tool_use", "id": key, "name": "Bash", "input": {"command": text}}


def write_lines(path: Path, lines) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps(line) + "\n" for line in lines))
    return path


def trial(folder: Path, lines, result=None) -> Path:
    write_lines(folder / "agent" / "sessions" / "projects" / "-app" / "s.jsonl", lines)
    if result is not None:
        (folder / "result.json").write_text(json.dumps({"agent_result": result}))
    return folder


def context(seq, **attrs):
    attrs = {"model": "claude-spike", "inputTokens": 10, "outputTokens": 5, **attrs}
    return {"schema": "aviary-event/v1", "seq": seq, "kind": "context", "attrs": attrs}


def export(path: Path, events, **header) -> Path:
    first = {"schema": "aviary-export/v1", "records": len(events), "live": False, **header}
    key = {"schema": "aviary-key/v1", "key_id": "k"}
    return write_lines(path, [first, *events, key])


def recorded(folder: Path, *numbers) -> Path:
    """The record of a trial of side B or C, one call for each of `numbers`."""
    given = numbers or ({},)
    return export(folder / "record.jsonl", [context(n, **a) for n, a in enumerate(given, 1)])
