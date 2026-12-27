"""`AviaryEnvironment`: Harbor runs a task's container inside an Aviary run.

One place is one run (a VM) with one rootless Podman container, `main`. The Mac side is link.py.
"""

import asyncio
import codecs
import posixpath
import re
import shlex
import tempfile
import time
import uuid
from collections.abc import Sequence
from pathlib import Path
from typing import Any, BinaryIO, Self, override

from harbor.environments.base import BaseEnvironment, ExecResult
from harbor.environments.capabilities import (
    EnvironmentCapabilities,
    EnvironmentResourceCapabilities,
)
from harbor.environments.definition import COMPOSE_FILE_NAME
from harbor.environments.options import EnvironmentOptions
from harbor.environments.tar_transfer import tar_pack_succeeded
from harbor.utils.import_path import import_class
from pydantic import BaseModel, ConfigDict, Field

from aviary_harbor import archive, guard
from aviary_harbor.link import (
    Aviary,
    ConnectionCutError,
    Finished,
    LimitError,
    PlaceError,
    Run,
    uninterrupted,
)

guard.turn_telemetry_off()

CONTAINER = "main"
PLATFORM = "linux/amd64"
# Every process of one command carries this variable, and so do the processes it starts. That is
# how a command is found and ended after its connection is gone.
MARK = "AVIARY_PLACE_COMMAND"
# `timeout` sends TERM at the limit, and KILL this many seconds later.
KILL_AFTER_SEC = 10
# The Mac waits this much longer than the limit in the container.
MAC_EXTRA_SEC = 60
COPY_LIMIT_SEC = 3600
# The run's own certificate is in the VM's system bundle. The guest names the bundle to the agent
# with the same five variables (guest/linux/internal/run/claudestate.go).
VM_BUNDLE = "/etc/ssl/certs/ca-certificates.crt"
CONTAINER_BUNDLE = "/etc/aviary/ca-certificates.crt"
BUNDLE_VARIABLES = (
    "NODE_EXTRA_CA_CERTS",
    "SSL_CERT_FILE",
    "REQUESTS_CA_BUNDLE",
    "CURL_CA_BUNDLE",
    "GIT_SSL_CAINFO",
)
_IMAGE = re.compile(
    r"(?P<name>[a-z0-9][a-z0-9.\-]*(?::[0-9]+)?(?:/[a-z0-9][a-z0-9._\-]*)*)"
    r"(?::[A-Za-z0-9_][A-Za-z0-9_.\-]{0,127})?"
    r"@(?P<digest>sha256:[0-9a-f]{64})"
)


class OtherPlace(BaseModel):
    """A place that is not this one, as Harbor names it in a job file."""

    model_config = ConfigDict(extra="forbid")

    import_path: str
    kwargs: dict[str, Any] = Field(default_factory=dict)

    def load(self) -> type[BaseEnvironment]:
        return import_class(self.import_path, base=BaseEnvironment, label="verifier place")


class AviaryOptions(EnvironmentOptions):
    """The options after `--ek`, or `environment.kwargs` of a job file."""

    program: Path = Field(description="The `aviary` of a development build, as a full path.")
    root: Path = Field(description="Its configuration root (AVIARY_ROOT), as a full path.")
    home: Path = Field(description="The home folder it sees (HOME), as a full path.")
    project: Path = Field(description="The project folder of the runs, as a full path.")
    vm_cpus: int = Field(default=4, ge=1, le=64, description="Processors of the VM.")
    vm_memory_mb: int = Field(default=6144, ge=2048, description="Memory of the VM.")
    verifier: OtherPlace | None = Field(
        default=None, description="The place that hosts a separate verifier: side A."
    )
    host_verifier: bool = Field(
        default=False,
        description="Host a separate verifier here. For checks of this place only.",
    )
    default_limit_sec: int = Field(
        default=9 * 3600,
        ge=1,
        description="The limit of a command to which Harbor gives none.",
    )
    copy_limit_mb: int = Field(default=4096, ge=1, description="The most one copy out may hold.")


# What the options of this place add to those of every place.
OWN_OPTIONS = AviaryOptions.model_fields.keys() - EnvironmentOptions.model_fields.keys()


def pinned_image(name: str) -> str:
    """The image by its digest alone, with its registry. A tag can move, so it is not enough."""
    hit = _IMAGE.fullmatch(name)
    if hit is None:
        raise ValueError(
            f"The image {name!r} is not pinned. Name it as <image>@sha256:<64 hex digits>."
        )
    first, slash, _ = hit["name"].partition("/")
    has_registry = slash and ("." in first or ":" in first or first == "localhost")
    prefix = "" if has_registry else "docker.io/" if slash else "docker.io/library/"
    return f"{prefix}{hit['name']}@{hit['digest']}"


def is_agents(session_id: str) -> bool:
    """Harbor names the agent's place `<trial>__env` and a verifier's `<trial>__verifier__...`."""
    return session_id.endswith("__env")


def words(parts: Sequence[str]) -> str:
    """The parts as words of a shell command."""
    for part in parts:
        if "\0" in part:
            raise ValueError("A command, name or value holds a NUL byte.")
    return shlex.join(parts)


class AviaryEnvironment(BaseEnvironment):
    options_model = AviaryOptions
    options: AviaryOptions

    def __new__(cls, *args: Any, **kwargs: Any) -> Self:
        """Harbor makes the verifier's place from the same class as the agent's. With the option
        `verifier` that place is made from another class, and nothing of it runs here."""
        other = kwargs.get("verifier")
        if other is None or is_agents(kwargs["session_id"]):
            return super().__new__(cls)
        given = OtherPlace.model_validate(other)
        made = given.load()
        if issubclass(made, AviaryEnvironment):
            raise ValueError("The place of the verifier must be another one than Aviary's.")
        shared = {name: value for name, value in kwargs.items() if name not in OWN_OPTIONS}
        return made(*args, **{**shared, **given.kwargs})

    def __init__(self, *args: Any, **kwargs: Any) -> None:
        guard.require_telemetry_off()
        self._run: Run | None = None
        self._up = False
        super().__init__(*args, **kwargs)
        guard.refuse_credentials(self._persistent_env)
        given = self.options
        self._aviary = Aviary(given.program, given.root, given.home)

    # What this place is

    @staticmethod
    @override
    def type() -> str:
        return "aviary"

    @property
    @override
    def capabilities(self) -> EnvironmentCapabilities:
        # Only what the place enforces. `--network none` of Podman enforces "no network".
        return EnvironmentCapabilities(disable_internet=True)

    @classmethod
    @override
    def resource_capabilities(cls) -> EnvironmentResourceCapabilities:
        return EnvironmentResourceCapabilities(
            cpu_limit=True, memory_limit=True, fractional_cpus=True
        )

    @classmethod
    @override
    def preflight(cls, kwargs: dict[str, Any] | None = None) -> None:
        guard.require_telemetry_off()
        super().preflight(kwargs)
        given = cls.parse_options(kwargs)
        try:
            Aviary(given.program, given.root, given.home)
            if given.verifier is not None:
                given.verifier.load()
        except ValueError as error:
            raise SystemExit(str(error)) from None

    @override
    def _validate_definition(self) -> None:
        given = self.options
        if (self.environment_dir / COMPOSE_FILE_NAME).exists():
            raise ValueError(
                f"The task {self.environment_name!r} starts several containers with Compose. "
                "The Aviary place runs one container and does not host such tasks yet."
            )
        if not is_agents(self.session_id) and not given.host_verifier:
            raise ValueError(
                "The Aviary place hosts the agent's container only. Name the place of the "
                "verifier with the option `verifier`."
            )
        if not self.task_env_config.docker_image:
            raise ValueError(
                f"The task {self.environment_name!r} names no published image. The Aviary place "
                "builds none."
            )
        pinned_image(self.task_env_config.docker_image)
        if self._mounts_of_the_person():
            raise ValueError("The Aviary place takes no mounts from the Mac.")
        if not given.project.is_absolute() or not given.project.is_dir():
            raise ValueError("The option `project` must be the full path of a folder.")
        cpus, memory = self._effective_cpus, self._effective_memory_mb
        if cpus is not None and cpus > given.vm_cpus:
            raise ValueError(f"The task needs {cpus} processors, the VM has {given.vm_cpus}.")
        # Beside the container the VM holds a system of its own.
        if memory is not None and memory + 1024 > given.vm_memory_mb:
            raise ValueError(
                f"The task needs {memory} MB of memory and the VM's system 1024 MB more. The VM "
                f"has {given.vm_memory_mb} MB."
            )

    def _mounts_of_the_person(self) -> bool:
        return bool(self._host_mounts)

    # Start and stop

    @override
    async def start(self, force_build: bool) -> None:
        if self._run is not None:
            raise PlaceError("This place was started before.")
        if force_build:
            raise ValueError("The Aviary place uses the published image and builds none.")
        try:
            await self._start()
        except BaseException as reason:
            # Also after a cancel: a start that failed leaves no run behind.
            try:
                await uninterrupted(self._end())
            except Exception as error:
                reason.add_note(f"The clean-up failed too: {error}")
                self.logger.error("Clean-up after a failed start: %s", error)
            raise

    async def _start(self) -> None:
        given = self.options
        await self._aviary.check()
        options = ["--wait-image", "--net", "open"]
        options += ["--cpus", str(given.vm_cpus), "--memory", f"{given.vm_memory_mb}MB"]
        for host in guard.MODEL_HOSTS:
            options += ["--deny", host]
        self._run = Run(self._aviary, given.project, options)
        await self._run.start()
        self.logger.info("The Aviary run %s holds %s", self._run.id, self.session_id)

        image = pinned_image(self.task_env_config.docker_image)
        await self._podman("pull", "-q", "--platform", PLATFORM, image, limit=COPY_LIMIT_SEC)
        create = ["run", "-d", "--name", CONTAINER, "--pull=never", "--platform", PLATFORM]
        if self._effective_cpus is not None:
            create += ["--cpus", str(self._effective_cpus)]
        if self._effective_memory_mb is not None:
            create += ["--memory", f"{self._effective_memory_mb}m"]
        if self._network_disabled:
            create += ["--network", "none"]
        else:
            create += ["-v", f"{VM_BUNDLE}:{CONTAINER_BUNDLE}:ro"]
            for name in BUNDLE_VARIABLES:
                create += ["-e", f"{name}={CONTAINER_BUNDLE}"]
        await self._podman(*create, image, "sh", "-c", "sleep infinity", limit=300)
        await self._probe()
        self._up = True
        if targets := self._mount_targets(writable_only=True):
            made = await self.ensure_dirs(targets)
            if made is not None and made.return_code != 0:
                raise PlaceError(f"Harbor's log folders could not be made: {made.stderr}")
        await self._upload_environment_dir_after_start()

    async def _probe(self) -> None:
        """The container must run its programs and have the two that every command needs."""
        test = "timeout -k 1 5 true && command -v bash >/dev/null && echo fit"
        probe = ["podman", "exec", "-u", "0", CONTAINER, "sh", "-c", test]
        found = await self._run.script(words(probe) + " </dev/null", limit=120)
        if found.out.strip() == b"fit":
            return
        said = (found.err + found.out).decode(errors="replace")
        if "Exec format error" in said:
            raise PlaceError(
                "The run cannot start amd64 programs. Set `image.rosetta: true` in the project's "
                "configuration and build its image again."
            )
        raise PlaceError(
            "The task's container does not run, or has no `timeout` or no `bash`: " + said[-400:]
        )

    async def _podman(self, *arguments: str, limit: float) -> Finished:
        command = words(["podman", *arguments])
        done = await self._run.script(command + " </dev/null", limit=limit)
        if done.code != 0:
            said = done.err.decode(errors="replace")[-800:]
            raise PlaceError(f"`podman {arguments[0]}` failed with {done.code}: {said}")
        return done

    @override
    async def stop(self, delete: bool) -> None:
        # A run is never kept, whatever `delete` says: a container that goes on can go on costing.
        # What Aviary recorded of the run stays in its own data.
        await uninterrupted(self._end())

    async def _end(self) -> None:
        self._up = False
        run = self._run
        if run is None:
            return
        if run.id is not None:
            # In order, so that a program can end by itself. The end of the VM ends the rest.
            try:
                remove = f"podman rm -f -t 2 {CONTAINER} </dev/null"
                await run.script(remove, limit=60, clean_up=True)
            except PlaceError as error:
                self.logger.debug("The container was not removed in order: %s", error)
        await run.stop()

    # Commands

    @override
    async def exec(
        self,
        command: str,
        cwd: str | None = None,
        env: dict[str, str] | None = None,
        timeout_sec: int | None = None,
        user: str | int | None = None,
    ) -> ExecResult:
        variables = self._merge_env(env) or {}
        guard.refuse_credentials(variables)
        limit = timeout_sec if timeout_sec and timeout_sec > 0 else self.options.default_limit_sec
        done = await self._in_container(
            ["bash", "-c", command],
            cwd=cwd or self.task_env_config.workdir,
            env=variables,
            limit=limit,
            user=self._resolve_user(user),
        )
        return ExecResult(
            stdout=done.out.decode(errors="replace"),
            stderr=done.err.decode(errors="replace"),
            return_code=done.code,
        )

    async def _in_container(
        self,
        command: Sequence[str],
        *,
        limit: float,
        cwd: str | None = None,
        env: dict[str, str] | None = None,
        user: str | int | None = None,
        stdin: BinaryIO | None = None,
        stdout: BinaryIO | None = None,
        most: int = 1 << 26,
    ) -> Finished:
        """Runs one command in the container, always under `timeout` there.

        When it does not come to its own end (its limit, a cut connection, a cancel, an error on
        the Mac), all its processes in the container are ended before this returns.
        """
        if not self._up or self._run is None:
            raise PlaceError("The place is not running.")
        mark = uuid.uuid4().hex
        call = ["podman", "exec"]
        if stdin is not None:
            call.append("-i")
        for name, value in {**(env or {}), MARK: mark}.items():
            if not name or "=" in name:
                raise ValueError(f"{name!r} is not a name of a variable.")
            call += ["-e", f"{name}={value}"]
        if user is not None:
            call += ["-u", str(user)]
        if cwd:
            call += ["-w", str(cwd)]
        call += [CONTAINER, "timeout", "-k", str(KILL_AFTER_SEC), str(limit), *command]
        text = words(call) + ("" if stdin is not None else " </dev/null")
        began = time.monotonic()
        streams = stdout is None and self._output_callback() is not None
        try:
            done = await self._run.script(
                text,
                limit=limit + KILL_AFTER_SEC + MAC_EXTRA_SEC,
                stdin=stdin,
                stdout=stdout,
                most=most,
                on_chunk=self._chunks() if streams else None,
            )
        except BaseException as reason:
            await uninterrupted(self._sweep(mark, reason))
            if isinstance(reason, LimitError):
                raise RuntimeError(f"Command timed out after {limit} seconds") from None
            raise
        if done.code in (124, 137) and time.monotonic() - began >= limit:
            # `timeout` ends its own group of processes. One that left the group goes here.
            await uninterrupted(self._sweep(mark, None))
            raise RuntimeError(f"Command timed out after {limit} seconds")
        return done

    def _chunks(self) -> Any:
        """Passes output on as text while the command runs."""
        emit = self._output_callback()
        make = codecs.getincrementaldecoder("utf-8")
        decoders = {"stdout": make("replace"), "stderr": make("replace")}

        async def pass_on(data: bytes, stream: str) -> None:
            if text := decoders[stream].decode(data):
                await emit(text, stream)

        return pass_on

    async def _sweep(self, mark: str, reason: BaseException | None) -> None:
        """Ends every process that carries `mark`. Runs in the VM, outside the container.

        Only its own user may read the variables of a process, and the container's other users are
        not the agent's user of the VM. `podman unshare` makes the shell root over all of them.
        Without it such a process is passed over in silence. A process that drops the variable on
        purpose is not found; it ends with the run.
        """
        look = (
            "n=0; while [ $n -lt 20 ]; do left=; for p in /proc/[0-9]*; do "
            f"if tr '\\0' '\\n' <$p/environ 2>/dev/null | grep -qxF {MARK}={mark}; then "
            'left=1; if [ $n -lt 4 ]; then s=TERM; else s=KILL; fi; kill -$s "${p#/proc/}"; '
            "fi; done 2>/dev/null; "
            '[ -z "$left" ] && exit 0; n=$((n+1)); sleep 0.5; done; exit 1'
        )
        script = words(["podman", "unshare", "sh", "-c", look]) + " </dev/null"
        failed = ""
        for turn in range(5):
            await asyncio.sleep(turn)
            try:
                done = await self._run.script(script, limit=90, clean_up=True)
                if done.code == 0:
                    return
                failed = "its processes did not end"
            except PlaceError as error:
                failed = str(error)
                if not isinstance(error, (ConnectionCutError, LimitError)):
                    break
        # A command that cannot be ended must not go on: the whole run goes.
        self.logger.error("A command could not be ended (%s). The run is stopped.", failed)
        try:
            await self._end()
        except PlaceError as error:
            if reason is None:
                raise
            reason.add_note(str(error))

    # Copies. Relative paths start at the container's root, as with `podman cp`.

    @override
    async def upload_file(self, source_path: Path | str, target_path: str) -> None:
        source, target = Path(source_path), posixpath.join("/", str(target_path))
        if not source.is_file():
            raise FileNotFoundError(f"There is no file {source}.")
        script = (
            'set -e; t=$1; if [ -d "$t" ]; then t="$t/$2"; else mkdir -p -- "$3"; fi; '
            # A name that ends with a slash is a folder, now made.
            'if [ -d "$t" ]; then t="$t/$2"; fi; '
            'rm -f -- "$t"; cat > "$t"; chmod "$4" "$t"; [ "$(wc -c < "$t")" -eq "$5" ]'
        )
        parent = target if target.endswith("/") else posixpath.dirname(target)
        with source.open("rb") as file:
            state = source.stat()
            mode = f"{state.st_mode & 0o777:o}"
            values = [target, source.name, parent, mode, str(state.st_size)]
            await self._copy(["sh", "-c", script, "sh", *values], f"upload {target!r}", stdin=file)

    @override
    async def upload_dir(self, source_dir: Path | str, target_dir: str) -> None:
        target = posixpath.join("/", str(target_dir))
        script = 'mkdir -p -- "$1" && exec tar -xf - -C "$1"'
        with tempfile.TemporaryFile() as file:
            await asyncio.to_thread(archive.pack_folder, Path(source_dir), file)
            file.seek(0)
            await self._copy(["sh", "-c", script, "sh", target], f"upload {target!r}", stdin=file)

    @override
    async def download_file(self, source_path: str, target_path: Path | str) -> None:
        source, target = posixpath.join("/", str(source_path)), Path(target_path)
        folder, name = posixpath.split(source)
        script = '[ -f "$1/$2" ] || { echo "no such file" >&2; exit 2; }; '
        script += 'exec tar -chf - -C "$1" -- "./$2"'
        most = self.options.copy_limit_mb << 20
        with tempfile.TemporaryFile() as file:
            await self._copy(
                ["sh", "-c", script, "sh", folder, name], f"download {source!r}", stdout=file
            )
            file.seek(0)
            await asyncio.to_thread(archive.unpack_file, file, target, most)

    @override
    async def download_dir(self, source_dir: str, target_dir: Path | str) -> None:
        source = posixpath.join("/", str(source_dir))
        script = '[ -d "$1" ] || { echo "no such folder" >&2; exit 2; }; exec tar -cf - -C "$1" .'
        most = self.options.copy_limit_mb << 20
        with tempfile.TemporaryFile() as file:
            command = ["sh", "-c", script, "sh", source]
            await self._copy(command, f"download {source!r}", stdout=file)
            file.seek(0)
            await asyncio.to_thread(
                archive.unpack_folder, file, Path(target_dir), most, self.logger
            )

    async def _copy(
        self,
        command: Sequence[str],
        what: str,
        *,
        stdin: BinaryIO | None = None,
        stdout: BinaryIO | None = None,
    ) -> None:
        done = await self._in_container(
            command,
            limit=COPY_LIMIT_SEC,
            cwd="/",
            user=0,
            stdin=stdin,
            stdout=stdout,
            # Room for the headers of the archive.
            most=(self.options.copy_limit_mb << 20) + (1 << 26) if stdout else 1 << 26,
        )
        said = done.err.decode(errors="replace")
        # GNU tar gives 1 when a file grew while it was read, such as a log. The copy is good.
        fine = done.code == 0 or (
            stdout is not None and tar_pack_succeeded(done.code, stderr=said, logger=self.logger)
        )
        if not fine:
            raise PlaceError(f"Could not {what}: {said.strip()[-400:] or f'status {done.code}'}")

