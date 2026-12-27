"""A stand-in for `aviary`, `ssh` and the VM's `podman`: commands run on the Mac, no VM.

`install(folder)` writes the three programs. The container's folders (/tmp, /app, /logs and so on)
are folders below `<folder>/container`. What was asked for is in `<folder>/log`, one JSON list a
line. A file `<folder>/fail-<name>` switches a fault on.
"""

import json
import os
import re
import signal
import subprocess
import sys
import time
from pathlib import Path

RUN = "run_01TESTTESTTESTTESTTESTTEST"
_INSIDE = re.compile(r"(?<![\w./-])/(tmp|app|logs|solution|tests)(?=[/\s'\";)]|$)")


def install(folder: Path) -> Path:
    for name in ("root", "home", "project", "bin", "marks", "container/app", "container/tmp"):
        (folder / name).mkdir(parents=True)
    for name in ("aviary", "ssh", "podman", "openssl"):
        program = folder / "bin" / name
        program.write_text(
            f'#!/bin/sh\nexec "{sys.executable}" -I "{__file__}" "{folder}" {name} "$@"\n'
        )
        program.chmod(0o755)
    return folder / "bin"


def asked(folder: Path) -> list[list[str]]:
    log = folder / "log"
    return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []


def fails(folder: Path, name: str) -> bool:
    return (folder / f"fail-{name}").exists()


def kill_group(folder: Path, name: str) -> None:
    """Ends what the marks of `name` stand for: a command, or with `*` all that is in the VM."""
    for mark in (folder / "marks").glob(f"{name}-*"):
        if mark.name.startswith("open-"):
            continue
        mark.unlink(missing_ok=True)
        try:
            os.killpg(int(mark.name.split("-")[1]), signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass


def is_alive(mark: Path) -> bool:
    try:
        os.kill(int(mark.name.split("-")[1]), 0)
        return True
    except ProcessLookupError:
        return False


def aviary(folder: Path, words: list[str]) -> int:
    live = folder / "live"
    if words[:2] == ["config", "path"]:
        if fails(folder, "release"):
            print("Error: Unknown option '--root'", file=sys.stderr)
            return 64
        print(f"{words[3]}/config.yaml")
    elif words[0] == "ps":
        print(json.dumps([{"id": RUN, "folder": live.read_text()}] if live.exists() else []))
    elif words[0] == "stop":
        if fails(folder, "stop"):
            print("Aviary: the run does not answer", file=sys.stderr)
            return 70
        live.unlink(missing_ok=True)
        kill_group(folder, "*")
    elif words[0] == "ssh-config":
        if fails(folder, "ssh-config"):
            return 69
        print(f"Host aviary-{words[1]}")
    elif words[0] == "run":
        if fails(folder, "room"):
            print("Aviary: there is no room for the run", file=sys.stderr)
            return 69
        time.sleep(2 if fails(folder, "slow-list") else 0)
        live.write_text(os.getcwd())
        print("Aviary: starting", file=sys.stderr, flush=True)
        if fails(folder, "hang"):
            time.sleep(600)
        agent = words[words.index("--") + 1 :]
        if fails(folder, "agent"):
            print(f"error: unknown option '{agent[0]}'", file=sys.stderr)
            live.unlink()
            return 1
        # In a VM the shell reads the run's certificate; here `openssl` is one more stand-in.
        path = {"PATH": f"{folder}/bin:/usr/bin:/bin"}
        shell = subprocess.Popen(["/bin/bash", *agent], env=path)
        while shell.poll() is None:
            if not live.exists():
                shell.terminate()
            time.sleep(0.02)
        live.unlink(missing_ok=True)
        kill_group(folder, "*")
    return 0


def openssl(folder: Path, words: list[str]) -> int:
    print("subject=O = Aviary" if fails(folder, "name") else f"subject=CN = Aviary Run {RUN}")
    return 0


def ssh(folder: Path, words: list[str]) -> int:
    if not (folder / "live").exists() or fails(folder, "ssh"):
        print("Connection closed", file=sys.stderr)
        return 255
    marks = folder / "marks"
    (marks / f"open-{os.getpid()}").touch()
    if sum(is_alive(mark) for mark in marks.glob("open-*")) > 4:
        print("The run has 4 shell terminals open already", file=sys.stderr)
        return 255
    size = int(re.search(r"head -c (\d+)", words[-1])[1])
    text = b""
    while len(text) < size and (more := os.read(0, size - len(text))):
        text += more
    script = text.decode()
    if swept := re.search(r"AVIARY_PLACE_COMMAND=([0-9a-f]{32});? ?(?:then)?", script):
        # As in the VM: without `podman unshare` the processes of other users are not seen.
        if "/proc/" in script and "podman unshare " in script:
            kill_group(folder, swept[1])
            script = "( true\n)" + script[script.rindex("\nprintf") :]
    environment = {**os.environ, "PATH": f"{folder}/bin:/usr/bin:/bin:/usr/sbin:/sbin"}
    # As in a VM: what runs there goes on when the connection is cut.
    child = subprocess.Popen(
        ["/bin/bash", "-c", script], env=environment, start_new_session=True
    )
    (folder / "marks" / f"script-{child.pid}").touch()
    return child.wait()


def podman(folder: Path, words: list[str]) -> int:
    if words[0] == "rm":
        (folder / "up").unlink(missing_ok=True)
        return 0
    if fails(folder, words[0]):
        print("Error: " + (folder / f"fail-{words[0]}").read_text(), file=sys.stderr)
        return 125
    if words[0] == "pull":
        time.sleep(600 if fails(folder, "slow-pull") else 0)
    elif words[0] == "run":
        (folder / "up").touch()
    if words[0] != "exec":
        return 0
    inside = folder / "container"
    environment = {
        "PATH": f"{folder}/bin:/usr/bin:/bin:/opt/homebrew/bin",
        "FAKE_ROOT": str(inside),
        "COPYFILE_DISABLE": "1",
    }
    at, where, mark = 1, inside / "app", "probe"
    while words[at].startswith("-"):
        if words[at] == "-i":
            at += 1
            continue
        if words[at] == "-e":
            name, value = words[at + 1].split("=", 1)
            environment[name] = _INSIDE.sub(lambda hit: f"{inside}/{hit[1]}", value)
            mark = value if name == "AVIARY_PLACE_COMMAND" else mark
        if words[at] == "-w":
            where = Path(_INSIDE.sub(rf"{inside}/\1", words[at + 1]))
        at += 2
    command = words[at + 1 :]
    if command[0] == "sh" and command[2].startswith("timeout"):
        print("fit")
        return 0
    assert command[:2] == ["timeout", "-k"], "a command without a limit"
    limit = float(command[3])
    command = [_INSIDE.sub(lambda hit: f"{inside}/{hit[1]}", word) for word in command[4:]]
    child = subprocess.Popen(command, cwd=where, env=environment, start_new_session=True)
    (folder / "marks" / f"{mark}-{child.pid}").touch()
    try:
        code = child.wait(limit)
        return code if code >= 0 else 128 - code
    except subprocess.TimeoutExpired:
        os.killpg(child.pid, signal.SIGKILL)
        return 124


if __name__ == "__main__":
    here, program, *rest = sys.argv[1:]
    with open(f"{here}/log", "a") as log:
        log.write(json.dumps([program, *rest]) + "\n")
    programs = {"aviary": aviary, "ssh": ssh, "podman": podman, "openssl": openssl}
    sys.exit(programs[program](Path(here), rest))
