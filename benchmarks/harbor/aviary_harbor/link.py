"""One Aviary run, driven through the `aviary` command line and its SSH gate.

Nothing here knows Harbor. `Aviary` is the program and the environment it was given; `Run` is one
run of it. Scripts for the VM go in over standard input, so no command and no variable of a task
shows in the Mac's process list.
"""

import asyncio
import codecs
import contextlib
import json
import os
import re
import secrets
import shutil
import tempfile
from collections import deque
from collections.abc import Awaitable, Callable, Coroutine, Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import Any, BinaryIO

SSH = "/usr/bin/ssh"
# The name of the run's own certificate, which the guest puts among the VM's certificates.
_RUN_NAME = re.compile(r"CN ?= ?Aviary Run (run_[0-9A-Z]{26})\b")
_CERTIFICATE = "/usr/local/share/ca-certificates/aviary-build-ca.crt"
_CHUNK = 1 << 16
# A run takes four connections at a time. One is kept free for the clean-up, so that ending a
# command never has to wait for another command.
_AT_ONCE = 3
# How long a run may take to be listed after its start was asked for and then given up.
_ID_WAIT_SEC = 60
_STOP_TRIES = 3

Chunk = Callable[[bytes, str], Awaitable[None]]


class PlaceError(RuntimeError):
    """The place itself failed: the program, the run or the connection. Not the task's command."""


class ConnectionCutError(PlaceError):
    """The connection to the VM ended before the command did."""


class LimitError(PlaceError):
    """The Mac's own limit for one command over SSH was reached."""


class TooLargeError(PlaceError):
    """A copy out of the VM grew past its limit."""


async def uninterrupted[T](work: Coroutine[None, None, T]) -> T:
    """Runs `work` to its end also when the caller is cancelled, then passes the cancel on."""
    task = asyncio.ensure_future(work)
    cancelled: asyncio.CancelledError | None = None
    while not task.done():
        try:
            await asyncio.wait({task})
        except asyncio.CancelledError as error:
            cancelled = error
    if cancelled is not None:
        # The work's own error stays visible as the cause.
        raise cancelled from (None if task.cancelled() else task.exception())
    return task.result()


async def end_process(process: asyncio.subprocess.Process, patience: float = 5) -> None:
    if process.returncode is not None:
        return
    for send in (process.terminate, process.kill):
        with contextlib.suppress(ProcessLookupError):
            send()
        with contextlib.suppress(TimeoutError):
            await asyncio.wait_for(process.wait(), patience)
            return


@dataclass(frozen=True)
class Finished:
    code: int
    out: bytes
    err: bytes


@dataclass(frozen=True)
class Aviary:
    """One Aviary, named in full: never one from the PATH, never the installed one."""

    program: Path
    root: Path
    home: Path

    def __post_init__(self) -> None:
        for name in ("program", "root", "home"):
            if not getattr(self, name).is_absolute():
                raise ValueError(f"The Aviary's {name} must be an absolute path.")
        real = self.program.resolve()
        if not real.is_file() or not os.access(real, os.X_OK):
            raise ValueError(f"There is no program at {str(self.program)!r}.")
        # The installed program ignores AVIARY_ROOT and always uses the person's own Aviary.
        if any(part.endswith(".app") for part in real.parts):
            raise ValueError(
                f"{str(self.program)!r} belongs to an installed app. Give a development build."
            )
        for name in ("root", "home"):
            if not getattr(self, name).is_dir():
                raise ValueError(f"The Aviary's {name} is not a folder.")

    @property
    def environment(self) -> dict[str, str]:
        """All that the program and `ssh` get. Nothing of this process is passed on."""
        return {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "SHELL": "/bin/sh",
            "HOME": str(self.home),
            "CFFIXED_USER_HOME": str(self.home),
            "AVIARY_ROOT": str(self.root),
            "TERM": "dumb",
            "LANG": "en_US.UTF-8",
        }

    async def call(self, *arguments: str, limit: float = 120) -> Finished:
        """Runs `aviary <arguments>` to its end."""
        process = await asyncio.create_subprocess_exec(
            str(self.program),
            *arguments,
            env=self.environment,
            cwd=str(self.home),
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            start_new_session=True,
        )
        try:
            out, err = await asyncio.wait_for(process.communicate(), limit)
        except TimeoutError:
            raise PlaceError(f"`aviary {arguments[0]}` gave no answer in {limit:g} s.") from None
        finally:
            await end_process(process)
        return Finished(process.returncode or 0, out, err)

    async def check(self) -> None:
        """Refuses a program that would reach another Aviary than the one of `root`.

        `AVIARY_ROOT` is read by development builds only; a release build ignores it and would
        start runs in the person's own Aviary. `config path --root` exists in development builds
        only and talks to no daemon, so it tells the two apart before anything is started.
        """
        found = await self.call("config", "path", "--root", str(self.root), limit=30)
        lines = found.out.decode(errors="replace").splitlines()
        inside = os.path.realpath(self.root) + "/"
        if found.code != 0 or not lines or not os.path.realpath(lines[-1]).startswith(inside):
            raise PlaceError(
                f"{str(self.program)!r} is not a development build of Aviary: it does not keep "
                "to the root it was given. Nothing was started."
            )

    async def active_runs(self) -> dict[str, str]:
        """The runs that are not over, each with its folder."""
        found = await self.call("ps", "--json")
        if found.code != 0:
            raise PlaceError(f"`aviary ps` failed: {_tail(found.err)}")
        try:
            return {str(run["id"]): str(run["folder"]) for run in json.loads(found.out)}
        except (ValueError, TypeError, KeyError):
            raise PlaceError("`aviary ps --json` gave no list of runs.") from None


def _tail(data: bytes, size: int = 800) -> str:
    text = data.decode(errors="replace")[-size:].strip()
    return "".join(c if c.isprintable() or c == "\n" else "?" for c in text)


class Run:
    """One run that holds a shell and nothing else, until it is stopped.

    The agent of the run must be a shell. `--noprofile` is an option of bash that Claude Code and
    Codex refuse, so with one of them the start fails before the program does anything.
    """

    HOLD = ("--noprofile", "--norc", "-s")

    def __init__(self, aviary: Aviary, project: Path, options: Sequence[str]) -> None:
        self._aviary = aviary
        self._project = project
        self._options = list(options)
        self._holder: asyncio.subprocess.Process | None = None
        self._readers: list[asyncio.Task[None]] = []
        self._notes: deque[str] = deque(maxlen=60)
        self._ready = asyncio.Event()
        self._places = asyncio.Semaphore(_AT_ONCE)
        self._folder: Path | None = None
        self.id: str | None = None

    # Start

    async def start(self) -> None:
        """Starts the run and waits until its shell answers. On a failure the caller stops it."""
        self._folder = Path(tempfile.mkdtemp(prefix="aviary-harbor-"))
        self._before = set(await self._aviary.active_runs())
        # In a session of its own: Control-C ends Harbor first, which then stops the run in order.
        # If this process is killed, the shell's input ends, and with it the shell and the run.
        self._holder = await asyncio.create_subprocess_exec(
            str(self._aviary.program),
            "run",
            "--no-banner",
            "--no-saved-state",
            "--ssh",
            *self._options,
            "--",
            *self.HOLD,
            env=self._aviary.environment,
            cwd=str(self._project),
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            start_new_session=True,
        )
        low, high = secrets.randbelow(10**9), secrets.randbelow(10**9)
        # A sum, so that only a shell can give the answer; an echo of the input is none.
        answer = f"aviary-place-{low + high}"
        self._readers = [
            asyncio.create_task(self._read(self._holder.stderr, None)),
            asyncio.create_task(self._read(self._holder.stdout, answer)),
        ]
        with contextlib.suppress(ConnectionError):
            name = f"$(openssl x509 -noout -subject -in {_CERTIFICATE})"
            question = f'echo "aviary-place-$(({low} + {high})) {name}"\n'
            self._holder.stdin.write(question.encode())
            await self._holder.stdin.drain()
        await self._until_ready()
        self.id = self.id or await self._find()
        if self.id is None:
            raise PlaceError("The run started, but it cannot be found in `aviary ps`.")
        block = await self._aviary.call("ssh-config", self.id)
        if block.code != 0:
            raise PlaceError(f"`aviary ssh-config` failed: {_tail(block.err)}")
        (self._folder / "ssh").write_bytes(block.out)

    async def _until_ready(self) -> None:
        """Waits for the shell's answer, or fails when the run ends first."""
        ended = asyncio.create_task(self._holder.wait())
        came = asyncio.create_task(self._ready.wait())
        try:
            await asyncio.wait({ended, came}, return_when=asyncio.FIRST_COMPLETED)
            if not self._ready.is_set():
                await asyncio.wait(self._readers, timeout=5)
            if not self._ready.is_set():
                raise PlaceError(
                    f"The run ended before its shell answered (status {self._holder.returncode}). "
                    "The agent of the run must be a shell. " + self.notes()
                )
        finally:
            for task in (ended, came):
                task.cancel()

    async def _read(self, stream: asyncio.StreamReader, answer: str | None) -> None:
        """Drains one output of the holder, keeps its last lines and looks for the answer."""
        rest = ""
        decoder = codecs.getincrementaldecoder("utf-8")("replace")
        while data := await stream.read(_CHUNK):
            *lines, rest = (rest + decoder.decode(data)).split("\n")
            rest = rest[-4096:]
            for line in lines:
                line = line.rstrip("\r")
                self._notes.append(line[:400])
                if answer is not None and line.startswith(answer + " "):
                    if hit := _RUN_NAME.search(line):
                        self.id = hit.group(1)
                    self._ready.set()

    def notes(self) -> str:
        return "Last lines: " + _tail("\n".join(self._notes).encode())

    # Commands

    async def script(self, text: str, *, clean_up: bool = False, **more: Any) -> Finished:
        """Runs a shell script in the VM. A fourth one waits; a clean-up does not."""
        if clean_up:
            return await self._connect(text, **more)
        async with self._places:
            return await self._connect(text, **more)

    async def _connect(
        self,
        text: str,
        *,
        limit: float,
        stdin: BinaryIO | None = None,
        stdout: BinaryIO | None = None,
        most: int = 1 << 26,
        on_chunk: Chunk | None = None,
    ) -> Finished:
        """One connection, as the agent's user of the VM, with `limit` seconds to its end.

        `stdin` is what the script may read. Output goes to `stdout`, where more than `most`
        bytes is an error, or is collected up to `most` bytes for each of the two streams.
        """
        if self._folder is None or not (self._folder / "ssh").exists():
            raise PlaceError("The run is not running.")
        # The last line says that the script came to its end, and how. Without it the connection
        # was cut: `ssh` gives 255 for that, but so may a command.
        end = secrets.token_hex(16)
        body = f"( {text}\n)\nprintf '\\n%s:%s\\n' {end} \"$?\" >&2".encode()
        remote = f"s=$(head -c {len(body)}) && eval \"$s\""
        process = await asyncio.create_subprocess_exec(
            SSH,
            "-F",
            str(self._folder / "ssh"),
            "-T",
            "-o",
            "BatchMode=yes",
            "-o",
            "ServerAliveInterval=30",
            "-o",
            "ServerAliveCountMax=6",
            f"aviary-{self.id}",
            remote,
            env=self._aviary.environment,
            cwd="/",
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            start_new_session=True,
        )
        out, err = bytearray(), bytearray()

        async def give() -> None:
            # A script that ends early closes its input. Its own status says what happened.
            with contextlib.suppress(ConnectionError):
                process.stdin.write(body)
                await process.stdin.drain()
                while stdin is not None and (data := await asyncio.to_thread(stdin.read, _CHUNK)):
                    process.stdin.write(data)
                    await process.stdin.drain()
            with contextlib.suppress(ConnectionError):
                process.stdin.close()
                await process.stdin.wait_closed()

        async def take_out() -> None:
            size = 0
            while data := await process.stdout.read(_CHUNK):
                size += len(data)
                if stdout is not None:
                    if size > most:
                        raise TooLargeError(f"The copy is larger than {most} bytes.")
                    await asyncio.to_thread(stdout.write, data)
                    continue
                _keep(out, data, most)
                if on_chunk is not None:
                    await on_chunk(data, "stdout")

        async def take_err() -> None:
            tail = b""
            mark = f"\n{end}:".encode()
            while data := await process.stderr.read(_CHUNK):
                _keep(err, data, most)
                tail = (tail + data)[-200:]
                found.update(tail=tail)
                if on_chunk is not None and (said := data.split(mark)[0]):
                    await on_chunk(said, "stderr")

        found: dict[str, bytes] = {"tail": b""}
        try:
            async with asyncio.timeout(limit):
                async with asyncio.TaskGroup() as group:
                    for work in (give, take_out, take_err):
                        group.create_task(work())
                await process.wait()
        except TimeoutError:
            raise LimitError(f"No end after {limit:g} s.") from None
        except BaseExceptionGroup as errors:
            raise errors.exceptions[0] from None
        finally:
            await uninterrupted(end_process(process))
        hit = re.search(rb"\n" + end.encode() + rb":(\d+)\s*\Z", found["tail"])
        if hit is None:
            raise ConnectionCutError(
                f"The connection to the run was cut (ssh status {process.returncode}): "
                + _tail(bytes(err))
            )
        cut = bytes(err).rfind(b"\n" + end.encode())
        return Finished(int(hit.group(1)), bytes(out), bytes(err[:cut] if cut >= 0 else err))

    # Stop

    async def stop(self) -> None:
        """Ends the run and proves it: afterwards `aviary ps` no longer lists it."""
        holder = self._holder
        if holder is None:
            self._forget()
            return
        try:
            run = self.id or await self._find()
            if run is not None:
                await self._stop_known(run)
        finally:
            if holder.stdin is not None:
                with contextlib.suppress(ConnectionError):
                    holder.stdin.close()
            with contextlib.suppress(TimeoutError):
                await asyncio.wait_for(holder.wait(), 10)
            await end_process(holder)
            for reader in self._readers:
                reader.cancel()
            await asyncio.gather(*self._readers, return_exceptions=True)
        self._forget()

    async def _find(self) -> str | None:
        """The run of a start that was given up before the shell told its name.

        None when the start was refused, so that there is no run. A run that is listed only later
        ends by itself: its shell has no input any more.
        """
        for _ in range(_ID_WAIT_SEC):
            here = os.path.realpath(self._project)
            new = [
                run
                for run, folder in (await self._aviary.active_runs()).items()
                if run not in self._before and os.path.realpath(folder) == here
            ]
            if len(new) > 1:
                raise PlaceError(f"One of these runs is left of a failed start: {', '.join(new)}")
            if new:
                return new[0]
            if self._holder.returncode is not None:
                return None
            await asyncio.sleep(1)
        return None

    async def _stop_known(self, run: str) -> None:
        told = ""
        for turn in range(_STOP_TRIES):
            await asyncio.sleep(turn)
            try:
                if run not in await self._aviary.active_runs():
                    return
                told = _tail((await self._aviary.call("stop", run)).err)
                if run not in await self._aviary.active_runs():
                    return
            except PlaceError as error:
                told = str(error)
        raise PlaceError(f"The run {run} could not be stopped and may still be going. {told}")

    def _forget(self) -> None:
        if self._folder is not None:
            shutil.rmtree(self._folder, ignore_errors=True)
        self._folder = None
        self._holder = None


def _keep(buffer: bytearray, data: bytes, most: int) -> None:
    """Collects up to `most` bytes. What a command says beyond it is read and dropped."""
    room = most - len(buffer)
    if room > 0:
        buffer += data[:room]
        if len(data) >= room:
            buffer += b"\n[output cut here by the place]\n"
