"""The measures of one trial.

Three sources, for one trial:

- Claude Code's session files in the trial's folder (`agent/sessions`), on every side. They are
  the only source of side A that holds cache writes. They are written in the container, where
  the agent can reach them, so they are untrusted.
- Harbor's `result.json`, on every side. It has no calls and no cache writes.
- An exported Aviary record (`aviary run export`), on sides B and C. The agent cannot reach it.

A source that is incomplete is refused. A figure is never guessed.
"""

import json
from dataclasses import dataclass, field
from pathlib import Path

MAX_FILE_BYTES = 256 * 1024 * 1024


class MeasureError(ValueError):
    pass


@dataclass
class Usage:
    calls: int = 0
    input: int = 0  # not from the cache
    output: int = 0
    cache_read: int = 0
    cache_write_5m: int = 0
    cache_write_1h: int = 0

    @property
    def cache_write(self) -> int:
        return self.cache_write_5m + self.cache_write_1h

    def add(self, other: "Usage") -> None:
        for name in vars(self):
            setattr(self, name, getattr(self, name) + getattr(other, name))


@dataclass
class Measure:
    """The calls of one source, for each model."""

    models: dict[str, Usage] = field(default_factory=dict)

    def add(self, model: str, usage: Usage) -> None:
        self.models.setdefault(model, Usage()).add(usage)

    def total(self) -> Usage:
        total = Usage()
        for usage in self.models.values():
            total.add(usage)
        return total


def _count(value: object) -> int:
    if value is None:
        return 0
    if type(value) is not int or value < 0:
        raise MeasureError(f"not a token count: {value!r}")
    return value


def _read(path: Path) -> str:
    if path.is_symlink() or not path.is_file():
        raise MeasureError(f"not a plain file: {path.name}")
    if path.stat().st_size > MAX_FILE_BYTES:
        raise MeasureError(f"too large: {path.name}")
    return path.read_text(encoding="utf-8", errors="replace")


def json_lines(path: Path) -> list[dict]:
    """The objects of a JSON Lines file. A last line without its line end may be cut off (the
    program was stopped while it wrote) and is left out; any other bad line is an error."""
    lines = _read(path).split("\n")
    out = []
    for index, line in enumerate(lines):
        if not line.strip():
            continue
        try:
            value = json.loads(line)
        except (ValueError, RecursionError):
            if index == len(lines) - 1:
                break
            raise MeasureError(f"{path.name}: line {index + 1} is not JSON") from None
        if not isinstance(value, dict):
            raise MeasureError(f"{path.name}: line {index + 1} is not an object")
        out.append(value)
    return out


def session_files(trial: Path) -> list[Path]:
    folder = trial / "agent" / "sessions"
    if folder.is_symlink() or (trial / "agent").is_symlink():
        raise MeasureError("the sessions folder is a link")
    found = sorted(folder.glob("**/*.jsonl"))
    for path in found:
        if not path.resolve().is_relative_to(folder.resolve()):
            raise MeasureError("a session file is outside the trial")
    if not found:
        raise MeasureError("no session file")
    return found


def _largest(one: object, other: object) -> object:
    """Of two figures of one answer the larger; what is no figure stays, to be refused later."""
    if isinstance(one, dict) and isinstance(other, dict):
        return {key: _largest(one.get(key), other.get(key)) for key in {*one, *other}}
    if type(one) is int and type(other) is int:
        return max(one, other)
    if one is None or other is None:
        return one if other is None else other
    return one if type(one) is not int else other


def messages(lines: list[dict], out: dict[str, dict] | None = None) -> dict[str, dict]:
    """The model's answers by id, in order. Claude Code writes one line for each part of an
    answer, with the same id: the parts are joined, and of each figure the largest holds. Give
    `out` to join the answers of several files."""
    out = {} if out is None else out
    for line in lines:
        message = line.get("message")
        if line.get("type") != "assistant" or not isinstance(message, dict):
            continue
        if message.get("model") == "<synthetic>":  # written by the program, no call
            continue
        key, usage = message.get("id"), message.get("usage")
        if not isinstance(key, str) or not isinstance(usage, dict):
            raise MeasureError("an answer without an id or a usage")
        entry = out.setdefault(key, {"parts": []})
        entry["model"] = str(message.get("model"))
        entry["usage"] = _largest(entry.get("usage", {}), usage)
        content = message.get("content")
        entry["parts"] += content if isinstance(content, list) else []
    return out


def from_sessions(trial: Path) -> Measure:
    answers: dict[str, dict] = {}
    for path in session_files(trial):
        messages(json_lines(path), answers)
    measure = Measure()
    for answer in answers.values():
        usage = answer["usage"]
        if usage.get("input_tokens") is None or usage.get("output_tokens") is None:
            raise MeasureError("an answer without its input or output count")
        split = usage.get("cache_creation") or {}
        written = _count(usage.get("cache_creation_input_tokens"))
        hour = _count(split.get("ephemeral_1h_input_tokens"))
        if hour > written:
            raise MeasureError("more 1-hour writes than writes")
        measure.add(
            answer["model"],
            Usage(
                calls=1,
                input=_count(usage.get("input_tokens")),
                output=_count(usage.get("output_tokens")),
                cache_read=_count(usage.get("cache_read_input_tokens")),
                cache_write_5m=written - hour,
                cache_write_1h=hour,
            ),
        )
    return measure


def from_record(export: Path) -> tuple[Measure, Measure]:
    """The main calls and the side calls (titles, summaries, checks) of an exported record."""
    lines = json_lines(export)
    header = lines[0] if lines else {}
    if header.get("schema") != "aviary-export/v1":
        raise MeasureError("not an Aviary export")
    for key in ("faults", "damaged_records", "live"):
        if header.get(key):
            raise MeasureError(f"the record is not complete: {key}")
    events = [line for line in lines[1:] if line.get("schema") == "aviary-event/v1"]
    if len(events) != header.get("records"):
        raise MeasureError("records are missing from the export")
    if [event.get("seq") for event in events] != list(range(1, len(events) + 1)):
        raise MeasureError("records are missing from the export")
    main, side = Measure(), Measure()
    for event in events:
        if event.get("kind") == "loss":
            raise MeasureError("the record says that events were lost")
        if event.get("kind") != "context":
            continue
        attrs = event.get("attrs")
        if not isinstance(attrs, dict) or "model" not in attrs:
            raise MeasureError(f"the numbers of record {event.get('seq')} are not in the export")
        if attrs.get("inputTokens") is None or attrs.get("outputTokens") is None:
            raise MeasureError(f"record {event.get('seq')} has no input or output count")
        written = _count(attrs.get("cacheWriteTokens"))
        hour = _count(attrs.get("cacheWrite1hTokens"))
        if hour > written:
            raise MeasureError("more 1-hour writes than writes")
        (side if attrs.get("side") else main).add(
            str(attrs["model"]),
            Usage(
                calls=1,
                input=_count(attrs.get("inputTokens")),
                output=_count(attrs.get("outputTokens")),
                cache_read=_count(attrs.get("cacheReadTokens")),
                cache_write_5m=written - hour,
                cache_write_1h=hour,
            ),
        )
    return main, side


@dataclass
class Result:
    """What Harbor says about a trial. A figure that it does not give is None."""

    input: int | None  # the cached tokens included
    cached: int | None
    output: int | None
    cost_usd: float | None


def from_result(trial: Path) -> Result:
    data = json.loads(_read(trial / "result.json"))
    if not isinstance(data, dict):
        raise MeasureError("result.json is not an object")
    agent = data.get("agent_result")
    if agent is None:
        agent = {}
    if not isinstance(agent, dict):
        raise MeasureError("agent_result is not an object")
    return Result(
        *(agent.get(k) for k in ("n_input_tokens", "n_cache_tokens", "n_output_tokens", "cost_usd"))
    )


def disagreements(one: str, first: Usage, other: str, second: Usage) -> list[str]:
    return [
        f"{name}: {one} has {getattr(first, name)}, {other} has {getattr(second, name)}"
        for name in ("calls", "input", "output", "cache_read", "cache_write_5m", "cache_write_1h")
        if getattr(first, name) != getattr(second, name)
    ]


def against_result(sessions: Usage, result: Result) -> list[str]:
    """Harbor counts the cache in its input. That its cached tokens are the cache reads alone is
    taken from its documents and not seen on a real trial."""
    expected = {
        "input": (sessions.input + sessions.cache_read + sessions.cache_write, result.input),
        "cached": (sessions.cache_read, result.cached),
        "output": (sessions.output, result.output),
    }
    return [
        f"{name}: the sessions have {ours}, result.json has {theirs}"
        for name, (ours, theirs) in expected.items()
        if ours != theirs
    ]


def agreement(trial: Path, export: Path) -> list[str]:
    """Where the sources of one trial of side B or C differ. Empty: they agree. The record's side
    calls are not in the session files and are not compared."""
    sessions = from_sessions(trial).total()
    main, _ = from_record(export)
    return disagreements("the record", main.total(), "the sessions", sessions) + against_result(
        sessions, from_result(trial)
    )


@dataclass
class Behaviour:
    """What side D could act on, counted the same on every side.

    `idle_turns`: answers without a tool call, the last answer of each session file left out,
    since that one is the reply. `repeated_failures`: a shell command that failed again, counted
    from its second failure on.
"""

    turns: int = 0
    idle_turns: int = 0
    repeated_failures: int = 0


def behaviour(trial: Path) -> Behaviour:
    """The same whatever the files are called: a resumed session holds the lines of the one
    before, so answers and commands are joined over the files by their ids."""
    answers: dict[str, dict] = {}
    replies: set[str] = set()  # the last answer of a file
    failed: set[str] = set()  # the ids of tool calls that failed
    for path in session_files(trial):
        lines = json_lines(path)
        replies.update(list(messages(lines))[-1:])
        messages(lines, answers)
        for line in lines:
            message = line.get("message")
            content = message.get("content") if isinstance(message, dict) else None
            if line.get("type") != "user" or not isinstance(content, list):
                continue
            for part in content:
                if isinstance(part, dict) and part.get("type") == "tool_result":
                    if part.get("is_error"):
                        failed.add(str(part.get("tool_use_id")))
    found = Behaviour()
    commands: dict[str, str] = {}
    for key, answer in answers.items():
        calls = [
            part for part in answer["parts"]
            if isinstance(part, dict) and part.get("type") == "tool_use"
        ]  # fmt: skip
        found.turns += 1
        found.idle_turns += not calls and key not in replies
        for call in calls:
            given = call.get("input")
            if call.get("name") == "Bash" and isinstance(given, dict):
                commands[str(call.get("id"))] = str(given.get("command"))
    again = [command for key, command in commands.items() if key in failed]
    found.repeated_failures = len(again) - len(set(again))
    return found
