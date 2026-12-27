"""The runner of the stand-in gate: it asks the stand-in model server (`standin-server`) as
an agent would, one question and one command's result, and writes Claude Code's session file and
Harbor's result for it. No task and no container: it tries the driver, not the agent."""

import json
import os
import secrets
import shutil
import socket
import subprocess
import tempfile
import time
import urllib.error
from contextlib import contextmanager
from pathlib import Path

from aviary_bench import guard
from aviary_bench.driver import Ran


SOURCE = Path(__file__).resolve().parents[1] / "standin-server"


def verify(port: int, word: str) -> None:
    """Whether the program on the port is the one that was given `word` at its start."""
    url = guard.check_address(f"http://127.0.0.1:{port}/standin/word", port, None)
    try:
        with guard.standin_opener().open(url, timeout=10) as reply:
            said = reply.read(256)
    except urllib.error.HTTPError:
        said = b""
    if said != word.encode():
        raise guard.Refused(f"the program on port {port} is not the stand-in")


@contextmanager
def start(log: Path):
    """Builds the stand-in from its source, starts it on a free port and gives the port and a
    check that it is still the one that answers there."""
    go = shutil.which("go") or "/opt/homebrew/bin/go"
    with tempfile.TemporaryDirectory() as folder:
        binary = Path(folder) / "standin"
        subprocess.run(
            [go, "build", "-o", str(binary), "."],
            cwd=SOURCE,
            env=dict(os.environ, GOWORK="off", GOTOOLCHAIN="local"),
            check=True,
            timeout=240,
        )
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        word = secrets.token_hex(16)
        log.parent.mkdir(parents=True, exist_ok=True)
        server = subprocess.Popen(
            [str(binary), str(port), str(log)], env={"AVIARY_STANDIN_WORD": word}
        )
        try:
            for attempt in range(100):
                try:
                    verify(port, word)
                    break
                except OSError:
                    if server.poll() is not None or attempt == 99:
                        raise guard.Refused("the stand-in did not start") from None
                    time.sleep(0.1)
            yield port, lambda: verify(port, word)
        finally:
            server.kill()
            server.wait()


def runner(port: int, check):
    address = f"http://127.0.0.1:{port}/v1/messages"
    opener = guard.standin_opener()

    def run(slot, gate, folder: Path, key: str, authorised) -> Ran:
        check()
        guard.check_address(address, port, authorised)
        session = folder / "agent" / "sessions" / "projects" / "-app" / "session.jsonl"
        session.parent.mkdir(parents=True)
        history = [{"role": "user", "content": f"SPIKE-TOOL {slot.task}"}]
        totals = {"n_input_tokens": 0, "n_cache_tokens": 0, "n_output_tokens": 0}
        events = []
        for turn in (1, 2):
            body = {"model": gate.model, "max_tokens": 64, "messages": history,
                    "tools": [{"name": "Bash", "input_schema": {"type": "object"}}]}  # fmt: skip
            request = guard.urllib.request.Request(
                address,
                json.dumps(body).encode(),
                {"content-type": "application/json", "x-api-key": key},
            )
            with opener.open(request, timeout=30) as reply:
                message = json.loads(reply.read())
            message["id"] = f"{slot.name}.{turn}"  # the stand-in repeats its own
            usage = message["usage"]
            totals["n_input_tokens"] += usage["input_tokens"]
            totals["n_output_tokens"] += usage["output_tokens"]
            attrs = {"model": message["model"], "inputTokens": usage["input_tokens"],
                     "outputTokens": usage["output_tokens"]}  # fmt: skip
            events.append(
                {"schema": "aviary-event/v1", "seq": turn, "kind": "context", "attrs": attrs}
            )
            with session.open("a") as out:
                out.write(json.dumps({"type": "assistant", "message": message}) + "\n")
            calls = [p for p in message["content"] if p["type"] == "tool_use"]
            if not calls:
                break
            result = {"type": "tool_result", "tool_use_id": calls[0]["id"], "content": "done"}
            history += [{"role": "assistant", "content": message["content"]},
                        {"role": "user", "content": [result]}]  # fmt: skip
            with session.open("a") as out:
                out.write(json.dumps({"type": "user", "message": history[-1]}) + "\n")
        totals["cost_usd"] = 0.0001 * len(events)  # made up; the stand-in costs nothing
        if slot.side != "A":
            header = {"schema": "aviary-export/v1", "records": len(events), "live": False}
            (folder / "record.jsonl").write_text(
                "".join(json.dumps(line) + "\n" for line in [header, *events])
            )
        (folder / "result.json").write_text(json.dumps({"agent_result": totals}))
        return Ran("done")

    return run
