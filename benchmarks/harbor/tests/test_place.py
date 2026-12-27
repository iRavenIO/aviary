"""What the place refuses, what a failed start and a stop leave, and whole Harbor jobs. No VM."""

import asyncio
import contextlib
import io
import json
import logging
import os
import socket
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from typing import Any, ClassVar
from unittest import mock

import fake
from checks import IMAGE, make_place
from harbor import telemetry
from harbor.environments.base import BaseEnvironment, ExecResult
from harbor.models.task.config import NetworkMode, NetworkPolicy

from aviary_harbor import __main__ as launcher
from aviary_harbor import archive, guard, link
from aviary_harbor.environment import AviaryEnvironment, pinned_image, words
from aviary_harbor.link import PlaceError


class Case(unittest.IsolatedAsyncioTestCase):
    def setUp(self) -> None:
        holder = tempfile.TemporaryDirectory(prefix="place-test-", ignore_cleanup_errors=True)
        self.addCleanup(holder.cleanup)
        self.folder = Path(holder.name)
        self.fake = self.folder / "fake"
        programs = fake.install(self.fake)
        self.options = {
            "program": str(programs / "aviary"),
            **{name: str(self.fake / name) for name in ("root", "home", "project")},
        }
        patch = mock.patch.object(link, "SSH", str(programs / "ssh"))
        patch.start()
        self.addCleanup(patch.stop)

    def place(self, **more: object) -> AviaryEnvironment:
        return make_place(self.folder / "made", self.options, **more)

    def fault(self, name: str, text: str = "") -> None:
        (self.fake / f"fail-{name}").write_text(text)

    def asked(self, program: str) -> list[list[str]]:
        return [words[1:] for words in fake.asked(self.fake) if words[0] == program]

    def nothing_left(self) -> None:
        self.assertFalse((self.fake / "live").exists(), "a run was left")
        # The folder's path is in the command line of every stand-in, and only there.
        found = subprocess.run(["/usr/bin/pgrep", "-f", str(self.fake)], capture_output=True)
        self.assertEqual(found.stdout, b"", "a program was left")


class Refusals(Case):
    def test_the_aviary_must_be_named_in_full(self) -> None:
        for name in ("program", "root", "home", "project"):
            kept = self.options.pop(name)
            with self.subTest(missing=name), self.assertRaisesRegex(ValueError, name):
                self.place()
            for wrong in ("aviary", "", "~/x", "/no/such/thing"):
                self.options[name] = wrong
                with self.subTest(name=name, wrong=wrong), self.assertRaises(ValueError):
                    self.place()
            self.options[name] = kept
        self.assertEqual(fake.asked(self.fake), [])

    def test_the_installed_aviary(self) -> None:
        inside = self.folder / "Aviary.app/Contents/MacOS/aviary"
        inside.parent.mkdir(parents=True)
        Path(self.options["program"]).rename(inside)
        # Also when it hides behind a link.
        for way in (inside, self.folder / "link"):
            if way != inside:
                way.symlink_to(inside)
            self.options["program"] = str(way)
            with self.assertRaisesRegex(ValueError, "installed app"):
                self.place()
            with self.assertRaisesRegex(SystemExit, "installed app"):
                AviaryEnvironment.preflight(self.options)

    async def test_a_release_build_is_found_before_it_starts_anything(self) -> None:
        self.fault("release")
        with self.assertRaisesRegex(PlaceError, "not a development build"):
            await self.place().start(force_build=False)
        self.assertEqual([words[0] for words in self.asked("aviary")], ["config"])

    def test_tasks_it_cannot_host(self) -> None:
        for text, more in {
            "no published image": {"config": {"docker_image": None}},
            "not pinned": {"config": {"docker_image": "python:3.11"}},
            "agent's container only": {"session_id": "made-up__abc__verifier__trial"},
            "processors": {"config": {"cpus": 5}},
            "memory": {"config": {"memory_mb": 6000}},
            "mounts": {"mounts": [{"type": "bind", "source": "/", "target": "/mac"}]},
            "looks like a sign-in": {"persistent_env": {"openai_api_key": "x"}},
            "allowlist": {
                "network_policy": NetworkPolicy(
                    network_mode=NetworkMode.ALLOWLIST, allowed_hosts=["example.com"]
                )
            },
        }.items():
            with self.subTest(text), self.assertRaisesRegex(ValueError, text):
                self.place(**more)

    def test_compose(self) -> None:
        folder = self.folder / "made/environment"
        folder.mkdir(parents=True)
        (folder / "docker-compose.yaml").write_text("services: {}\n")
        with self.assertRaisesRegex(ValueError, "Compose.*does not host such tasks yet"):
            self.place()

    def test_names_of_images(self) -> None:
        digest = "sha256:" + "a" * 64
        for given, wanted in {
            "alpine": "docker.io/library/alpine",
            "a/b:v1": "docker.io/a/b",
            "ghcr.io/a/b": "ghcr.io/a/b",
            "localhost:5000/x:1": "localhost:5000/x",
        }.items():
            self.assertEqual(pinned_image(f"{given}@{digest}"), f"{wanted}@{digest}")
        for wrong in ("alpine", "a@sha256:1", f"--privileged@{digest}", f"a b@{digest}", digest):
            with self.assertRaises(ValueError):
                pinned_image(wrong)

    def test_words(self) -> None:
        self.assertEqual(words(["a b", "$(x)", "it's"]), "'a b' '$(x)' 'it'\"'\"'s'")


class StartAndStop(Case):
    def sleepers(self, seconds: str) -> bytes:
        words = ["/usr/bin/pgrep", "-f", f"^sleep {seconds}"]
        return subprocess.run(words, capture_output=True).stdout

    async def test_what_a_start_asks_for(self) -> None:
        place = self.place()
        await place.start(force_build=False)
        run = next(w for w in self.asked("aviary") if w[0] == "run")
        self.assertEqual(run[run.index("--") + 1 :], ["--noprofile", "--norc", "-s"])
        denied = {run[n + 1] for n, word in enumerate(run) if word == "--deny"}
        self.assertLessEqual({"*.anthropic.com", "*.openai.com", "chatgpt.com"}, denied)
        made = next(w for w in self.asked("podman") if w[0] == "run")
        self.assertIn(IMAGE, made)
        self.assertIn("--pull=never", made)
        for pair in (["--cpus", "2"], ["--memory", "4096m"], ["--platform", "linux/amd64"]):
            self.assertEqual(made[made.index(pair[0]) + 1], pair[1])
        self.assertIn("SSL_CERT_FILE=/etc/aviary/ca-certificates.crt", made)
        await place.stop(delete=False)
        self.nothing_left()

    async def test_a_run_without_a_named_certificate(self) -> None:
        self.fault("name")
        place = self.place()
        await place.start(force_build=False)
        self.assertEqual((await place.exec("echo up")).stdout, "up\n")
        await place.stop(delete=True)
        self.nothing_left()

    async def test_no_network(self) -> None:
        policy = NetworkPolicy(network_mode=NetworkMode.NO_NETWORK)
        place = self.place(network_policy=policy)
        await place.start(force_build=False)
        made = next(w for w in self.asked("podman") if w[0] == "run")
        self.assertEqual(made[made.index("--network") + 1], "none")
        await place.stop(delete=True)

    async def test_every_command_has_a_limit_in_the_container(self) -> None:
        place = self.place()
        await place.start(force_build=False)
        for given, wanted in ((None, "32400"), (0, "32400"), (17, "17")):
            await place.exec("true", timeout_sec=given)
            call = self.asked("podman")[-1]
            at = call.index("main")
            self.assertEqual(call[at + 1 : at + 5], ["timeout", "-k", "10", wanted])
        await place.stop(delete=True)

    async def test_nothing_of_the_task_is_in_a_command_line_of_the_mac(self) -> None:
        place = self.place()
        await place.start(force_build=False)
        await place.exec("echo word-of-the-task", env={"NAME": "value-of-the-task"})
        said = json.dumps(self.asked("ssh"))
        self.assertNotIn("of-the-task", said)
        await place.stop(delete=True)

    async def test_a_failed_start_leaves_nothing(self) -> None:
        for name, wanted in {
            "room": "no room",
            "agent": "must be a shell",
            "ssh-config": "ssh-config",
            "ssh": "cut",
            "pull": "manifest unknown",
            "run": "manifest unknown",
        }.items():
            self.fault(name, "manifest unknown")
            with self.subTest(name):
                with self.assertRaisesRegex(PlaceError, wanted):
                    await self.place().start(force_build=False)
                self.nothing_left()
            (self.fake / f"fail-{name}").unlink()

    async def test_an_interrupted_start_leaves_nothing(self) -> None:
        # During the pull; before the shell answers; before the run is listed.
        for name, wait in (("slow-pull", 3), ("hang", 1.5), ("slow-list", 0.8)):
            self.fault(name)
            with self.subTest(name):
                with self.assertRaises(TimeoutError):
                    async with asyncio.timeout(wait):
                        await self.place().start(force_build=False)
                self.nothing_left()
            (self.fake / f"fail-{name}").unlink()

    async def test_a_stop_that_does_not_work_is_an_error(self) -> None:
        place = self.place()
        await place.start(force_build=False)
        self.fault("stop")
        # The stand-in's shell would end with its input and take the run with it.
        with mock.patch.object(link, "_STOP_TRIES", 1):
            with self.assertRaisesRegex(PlaceError, "could not be stopped and may still be going"):
                await place.stop(delete=True)
        (self.fake / "fail-stop").unlink()
        await place.stop(delete=True)
        self.nothing_left()

    async def test_stop_ends_what_runs(self) -> None:
        await self.place().stop(delete=True)  # A place that never started.
        place = self.place()
        await place.start(force_build=False)
        going = asyncio.create_task(place.exec("sleep 7774; true"))
        await asyncio.sleep(2)
        await place.stop(delete=True)
        await place.stop(delete=True)
        self.assertFalse((self.fake / "live").exists())
        going.cancel()
        with contextlib.suppress(asyncio.CancelledError, PlaceError):
            await going
        with self.assertRaisesRegex(PlaceError, "not running"):
            await place.exec("true")
        self.nothing_left()
        self.assertEqual(self.sleepers("7774"), b"")

    async def test_a_command_that_cannot_be_ended_stops_the_run(self) -> None:
        place = self.place()
        await place.start(force_build=False)
        task = asyncio.create_task(place.exec("sleep 7775; true"))
        await asyncio.sleep(2)
        self.fault("ssh")
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task
        self.assertFalse((self.fake / "live").exists())
        self.assertEqual(self.sleepers("7775"), b"")

    async def test_the_run_ends_with_this_process(self) -> None:
        """Killed, Harbor can clean nothing up. The run ends because its shell's input does."""
        script = (
            "import asyncio, sys; from pathlib import Path; from checks import make_place\n"
            "from aviary_harbor import link; link.SSH = sys.argv[2]\n"
            "import json; place = make_place(Path(sys.argv[1]), json.loads(sys.argv[3]))\n"
            "async def go():\n"
            "    await place.start(False); print('up', flush=True); await asyncio.sleep(600)\n"
            "asyncio.run(go())\n"
        )
        child = await asyncio.create_subprocess_exec(
            sys.executable, "-c", script, str(self.folder / "other"), link.SSH,
            json.dumps(self.options), stdout=subprocess.PIPE,
        )  # fmt: skip
        self.assertEqual(await child.stdout.readline(), b"up\n")
        self.assertTrue((self.fake / "live").exists())
        child.kill()
        await child.wait()
        for _ in range(50):
            await asyncio.sleep(0.1)
            if not (self.fake / "live").exists():
                break
        self.nothing_left()


class Archives(unittest.TestCase):
    def setUp(self) -> None:
        holder = tempfile.TemporaryDirectory()
        self.addCleanup(holder.cleanup)
        self.folder = Path(holder.name) / "target"
        self.outside = Path(holder.name) / "outside"

    def made(self, *members: tuple[str, dict[str, object]]) -> io.BytesIO:
        file = io.BytesIO()
        with tarfile.open(fileobj=file, mode="w") as tar:
            for name, more in members:
                info = tarfile.TarInfo(name)
                for key, value in more.items():
                    setattr(info, key, value)
                tar.addfile(info, io.BytesIO(b"x" * info.size))
        file.seek(0)
        return file

    def test_nothing_is_written_outside(self) -> None:
        link_out = {"type": tarfile.SYMTYPE, "linkname": "../outside"}
        file = self.made(
            ("../outside", {"size": 1}),
            (str(self.outside), {"size": 1}),
            ("way", link_out),
            ("way/x", {"size": 1}),
            ("hard", {"type": tarfile.LNKTYPE, "linkname": "../outside"}),
            ("device", {"type": tarfile.CHRTYPE}),
            ("set", {"size": 1, "mode": 0o4777}),
        )
        archive.unpack_folder(file, self.folder, 100, logging.getLogger("t"))
        self.assertFalse(self.outside.exists())
        self.assertFalse((self.folder / "way").is_symlink())
        self.assertFalse((self.folder / "device").exists())
        self.assertEqual((self.folder / "set").stat().st_mode & 0o7000, 0)

    def test_sizes_and_kinds(self) -> None:
        logger = logging.getLogger("t")
        with self.assertRaisesRegex(ValueError, "larger than"):
            archive.unpack_folder(self.made(("a", {"size": 101})), self.folder, 100, logger)
        for members in (
            [],
            [("a", {"type": tarfile.SYMTYPE, "linkname": "/etc/passwd"})],
            [("a", {"size": 1}), ("b", {"size": 1})],
        ):
            with self.assertRaisesRegex(ValueError, "exactly one"):
                archive.unpack_file(self.made(*members), self.folder / "a", 100)
        cut = io.BytesIO(self.made(("a", {"size": 5000})).read()[:2000])
        with self.assertRaises(tarfile.ReadError):
            archive.unpack_file(cut, self.folder / "a", 10000)
        self.assertFalse((self.folder / "a").exists())


class SideA(BaseEnvironment):
    """A place that is not Aviary's. It gives the reward if the file of the agent reached it."""

    made: ClassVar[list[tuple[str, str]]] = []

    def __init__(self, *args: Any, size: str, **kwargs: Any) -> None:
        super().__init__(*args, **kwargs)
        self.files: set[str] = set()
        self.made.append((size, self.task_env_config.docker_image))

    @staticmethod
    def type() -> str:
        return "side-a"

    def _validate_definition(self) -> None:
        pass

    async def start(self, force_build: bool) -> None:
        pass

    async def stop(self, delete: bool) -> None:
        pass

    async def exec(self, command: str, *_: Any, **__: Any) -> ExecResult:
        return ExecResult(stdout="", stderr="", return_code=0)

    async def upload_file(self, source_path: Path | str, target_path: str) -> None:
        self.files.add(target_path)

    async def upload_dir(self, source_dir: Path | str, target_dir: str) -> None:
        pass

    async def download_file(self, source_path: str, target_path: Path | str) -> None:
        Path(target_path).write_text("1" if "/app/result.txt" in self.files else "0")

    async def download_dir(self, source_dir: str, target_dir: Path | str) -> None:
        Path(target_dir, "reward.txt").write_text("1" if "/app/result.txt" in self.files else "0")


class Jobs(Case):
    """Whole Harbor jobs through the launcher, on a task made here."""

    def setUp(self) -> None:
        super().setUp()
        self.task = self.folder / "tasks/made-up"
        for name in ("environment", "solution", "tests"):
            (self.task / name).mkdir(parents=True)
        (self.task / "environment/Dockerfile").write_text(f"FROM {IMAGE}\n")
        (self.task / "instruction.md").write_text("Write result.txt.\n")
        (self.task / "solution/solve.sh").write_text('echo done > "$FAKE_ROOT/app/result.txt"\n')
        (self.task / "tests/test.sh").write_text(
            'cd "$FAKE_ROOT"; [ -f app/result.txt ] && r=1 || r=0\n'
            "echo $r > logs/verifier/reward.txt\n"
        )
        (self.task / "task.toml").write_text(
            'artifacts = ["/app/result.txt"]\n[task]\nname = "made/made-up"\n'
            f'[environment]\ndocker_image = "{IMAGE}"\ncpus = 1\nmemory_mb = 512\n'
            '[verifier]\nenvironment_mode = "separate"\n'
            f'[verifier.environment]\ndocker_image = "{IMAGE}"\n'
        )
        # Harbor brings no tests: a published verifier image holds its own.
        (self.fake / "container/tests").mkdir()
        (self.task / "tests/test.sh").rename(self.fake / "container/tests/test.sh")
        (self.task / "tests/test.sh").write_text("exit 1\n")
        self.jobs = self.folder / "jobs"
        self.sent: list[object] = []

        def connect(_: socket.socket, address: object) -> None:
            self.sent.append(address)
            raise OSError("no network in this test")

        hostile = {"HARBOR_TELEMETRY": "on", "LITELLM_LOCAL_MODEL_COST_MAP": "False"}
        for patch in (
            mock.patch.object(telemetry, "_spawn_sender", self.sent.append),
            mock.patch.object(socket.socket, "connect", connect),
            mock.patch.dict(os.environ, {**hostile, "ANTHROPIC_API_KEY": "made-up-value"}),
        ):
            patch.start()
            self.addCleanup(patch.stop)

    def launch(self, *words: str, **place: object) -> tuple[int, dict[str, object]]:
        file = self.folder / "place.json"
        file.write_text(json.dumps({**self.options, **place}))
        given = [*words, "--task", str(self.task), "--place", str(file), "--jobs", str(self.jobs)]
        out = io.StringIO()
        with mock.patch.object(sys, "argv", ["x", *given]), contextlib.redirect_stdout(out):
            code = launcher.main()
        line = next(s for s in out.getvalue().splitlines() if s.startswith("AVIARY-HARBOR "))
        return code, json.loads(line.removeprefix("AVIARY-HARBOR "))

    def test_solution_and_no_op(self) -> None:
        for agent, reward in (("oracle", 1), ("nop", 0)):
            with self.subTest(agent):
                code, said = self.launch("--agent", agent, "--name", agent)
                self.assertEqual((code, said["error"], said["rewards"]), (0, None, None))
                self.nothing_left()
                (self.fake / "container/app/result.txt").unlink(missing_ok=True)
                words = ["--agent", agent, "--name", f"{agent}-graded", "--grade"]
                code, said = self.launch(*words, host_verifier=True)
                wanted = (0, None, {"reward": reward})
                self.assertEqual((code, said["error"], said["rewards"]), wanted)
                self.nothing_left()
                (self.fake / "container/app/result.txt").unlink(missing_ok=True)
        self.assertEqual(self.sent, [], "something was sent from the Mac")
        self.assertNotIn("ANTHROPIC_API_KEY", os.environ)

    def test_the_verifier_goes_to_its_own_place(self) -> None:
        words = ["--agent", "oracle", "--name", "split", "--grade"]
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            self.launch(*words)
        self.assertEqual(fake.asked(self.fake), [])
        side = {"import_path": "test_place:SideA", "kwargs": {"size": "same"}}
        SideA.made.clear()
        code, said = self.launch(*words, verifier=side)
        self.assertEqual((code, said["error"], said["rewards"]), (0, None, {"reward": 1}))
        self.assertEqual(SideA.made, [("same", IMAGE)])
        started = [w for w in self.asked("aviary") if w[0] == "run"]
        self.assertEqual(len(started), 1, "the verifier had a run too")
        side["import_path"] = "aviary_harbor.environment:AviaryEnvironment"
        code, said = self.launch(*words[:3], "again", "--grade", verifier=side)
        self.assertIn("another one than Aviary's", str(said["error"]))

    def test_other_agents_cannot_be_named(self) -> None:
        for agent in ("claude-code", "codex", "module:Class"):
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                self.launch("--agent", agent, "--name", "x")
        self.assertEqual(fake.asked(self.fake), [])

    def test_telemetry_is_off_without_the_launcher(self) -> None:
        os.environ["HARBOR_TELEMETRY"] = "on"
        self.assertFalse(telemetry._telemetry_disabled())
        AviaryEnvironment.preflight(self.options)
        self.assertTrue(telemetry._telemetry_disabled())
        os.environ["HARBOR_TELEMETRY"] = "on"
        self.place()
        self.assertTrue(telemetry._telemetry_disabled())

    def test_a_harbor_that_renames_its_switch(self) -> None:
        with mock.patch.object(telemetry, "TELEMETRY_ENV", "OTHER_NAME"):
            with self.assertRaisesRegex(RuntimeError, "could not be turned off"):
                guard.require_telemetry_off()


if __name__ == "__main__":
    unittest.main()
