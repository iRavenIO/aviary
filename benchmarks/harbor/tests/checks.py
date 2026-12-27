"""The checks of a place, written from Harbor's interface (`harbor/environments/base.py`).

Harbor has none for a place of our own. The same class runs twice: with the stand-in programs
(test_checks.py) and in a VM (vm_checks.py). One started place serves all checks of a class.
"""

import asyncio
import logging
import os
import shutil
import tempfile
import time
from pathlib import Path
from typing import Any, ClassVar

from harbor.models.task.config import EnvironmentConfig
from harbor.models.trial.paths import TrialPaths

from aviary_harbor.environment import AviaryEnvironment
from aviary_harbor.link import PlaceError

IMAGE = (
    "docker.io/harborframework/terminal-bench"
    "@sha256:99da0ead996b32412b132ecc59fee12d065d61c7d54738e1613cbd0b63f7e066"
)
ODD_NAMES = [
    "two words",
    "it's",
    'a "quoted" one',
    "-rf",
    "$(touch pwned)`touch pwned`;touch pwned",
    "line\nbreak",
    "über-\u6587",
    "back\\slash",
    "*",
]
ODD_VALUES = [*ODD_NAMES, "", "a=b=c", "%s %d", "tab\there\n", "~", "#x", "!!"]


def make_place(folder: Path, options: dict[str, Any], **more: Any) -> AviaryEnvironment:
    """A place as Harbor's factory makes it."""
    environment = folder / "environment"
    environment.mkdir(parents=True, exist_ok=True)
    trial = TrialPaths(folder / "trial")
    trial.mkdir()
    config = {"docker_image": IMAGE, "cpus": 2, "memory_mb": 4096, **more.pop("config", {})}
    return AviaryEnvironment(
        environment_dir=environment,
        environment_name="made-up",
        session_id=more.pop("session_id", "made-up__abc__env"),
        trial_paths=trial,
        task_env_config=EnvironmentConfig(**config),
        logger=logging.getLogger("checks"),
        **options,
        **more,
    )


class PlaceChecks:
    """Mixed into a test case. `options` is set by the case before the place starts."""

    options: ClassVar[dict[str, Any]]
    place: ClassVar[AviaryEnvironment]
    loop: ClassVar[asyncio.AbstractEventLoop]
    base = "/tmp/checks"

    @classmethod
    def go(cls, work: Any, limit: float = 600) -> Any:
        return cls.loop.run_until_complete(asyncio.wait_for(work, limit))

    @classmethod
    def setUpClass(cls) -> None:
        cls.loop = asyncio.new_event_loop()
        cls.folder = Path(tempfile.mkdtemp(prefix="place-checks-"))
        cls.prepare()
        cls.place = make_place(
            cls.folder / "made", cls.options, persistent_env={"KEPT": "kept value"}
        )
        cls.go(cls.place.start(force_build=False), 1800)

    @classmethod
    def tearDownClass(cls) -> None:
        cls.go(cls.place.stop(delete=True))
        cls.go(asyncio.sleep(0.2))  # The pipes of ended programs close.
        cls.loop.close()
        shutil.rmtree(cls.folder)

    def setUp(self) -> None:
        self.mac = Path(tempfile.mkdtemp(dir=self.folder))
        self.go(self.place.exec(f"rm -rf {self.base}; mkdir -p {self.base}", user="root"))

    def said(self, command: str, **more: Any) -> str:
        done = self.go(self.place.exec(command, **more))
        self.assertEqual(done.return_code, 0, done)
        return done.stdout

    async def alive(self, token: str) -> bool:
        """Whether a process with `token` in its command line is in the container."""
        raise NotImplementedError

    # exec

    def test_streams_and_code(self) -> None:
        done = self.go(self.place.exec("echo out; echo err >&2; exit 7"))
        self.assertEqual((done.stdout, done.stderr, done.return_code), ("out\n", "err\n", 7))

    def test_codes_that_others_use_too(self) -> None:
        for code in (1, 124, 125, 126, 137, 255):
            self.assertEqual(self.go(self.place.exec(f"exit {code}")).return_code, code)

    def test_command_with_lines_and_quotes(self) -> None:
        command = "cat <<'END'\nit's \"$HOME\" `x` \\\nEND\nprintf %s \"a  b\""
        self.assertEqual(self.said(command), "it's \"$HOME\" `x` \\\na  b")

    def test_folder(self) -> None:
        for name in ("plain", "two  words'", "$(id)"):
            self.go(self.place.exec('mkdir -p "$D"', env={"D": f"{self.base}/{name}"}))
            where = self.said("pwd", cwd=f"{self.base}/{name}")
            self.assertTrue(where.endswith(f"/tmp/checks/{name}\n"), where)

    def test_variables(self) -> None:
        for value in ODD_VALUES:
            self.assertEqual(self.said('printf %s "$ODD"', env={"ODD": value}), value)
        self.assertEqual(self.said('printf %s "$KEPT"'), "kept value")
        self.assertEqual(self.said('printf %s "$KEPT"', env={"KEPT": "new"}), "new")

    def test_refused_values(self) -> None:
        for more in ({"command": "a\0b"}, {"command": "true", "env": {"A=B": "c"}}):
            with self.assertRaises(ValueError):
                self.go(self.place.exec(**more))

    def test_no_sign_in_goes_in(self) -> None:
        with self.assertRaises(ValueError) as caught:
            self.go(self.place.exec("true", env={"ANTHROPIC_API_KEY": "made-up-value"}))
        self.assertNotIn("made-up-value", str(caught.exception))

    def test_input_is_empty(self) -> None:
        self.assertEqual(self.said("cat; echo end"), "end\n")

    def test_large_and_odd_output(self) -> None:
        text = self.said("head -c 5000000 /dev/zero | tr '\\0' x")
        self.assertEqual(len(text), 5_000_000)
        self.assertEqual(self.said("printf 'a\\377b'"), "a\ufffdb")

    def test_output_while_it_runs(self) -> None:
        seen: list[tuple[str, str]] = []

        async def take(text: str, stream: str) -> None:
            seen.append((stream, text))

        async def work() -> None:
            with self.place.scoped_output_callback(take):
                await self.place.exec("echo one; echo two >&2")

        self.go(work())
        self.assertEqual("".join(t for s, t in seen if s == "stdout"), "one\n")
        self.assertEqual("".join(t for s, t in seen if s == "stderr"), "two\n")

    def test_program_left_running(self) -> None:
        """A service that a command leaves behind stays, and does not hold the command up."""
        began = time.monotonic()
        self.said("nohup sleep 7771 >/dev/null 2>&1 & echo started")
        self.assertLess(time.monotonic() - began, 30)
        self.assertTrue(self.go(self.alive("sleep 7771")))
        self.go(self.place.exec("pkill -f 'sleep 777[1]' || true"))

    def test_side_by_side(self) -> None:
        async def work() -> list[Any]:
            return await asyncio.gather(*(self.place.exec(f"sleep 1; echo {n}") for n in range(9)))

        self.assertEqual([d.stdout for d in self.go(work())], [f"{n}\n" for n in range(9)])

    def test_limit(self) -> None:
        began = time.monotonic()
        with self.assertRaisesRegex(RuntimeError, "timed out after 3 seconds"):
            self.go(self.place.exec("sleep 7772; true", timeout_sec=3))
        self.assertLess(time.monotonic() - began, 40)
        self.assertFalse(self.go(self.alive("sleep 7772")))

    def test_cancel_ends_the_command(self) -> None:
        async def work() -> None:
            task = asyncio.create_task(self.place.exec("sleep 7773; true"))
            await asyncio.sleep(5)
            self.assertTrue(await self.alive("sleep 7773"))
            task.cancel()
            await task

        with self.assertRaises(asyncio.CancelledError):
            self.go(work())
        self.assertFalse(self.go(self.alive("sleep 7773")))

    # Files

    def test_files_of_all_sizes(self) -> None:
        for size in (0, 1, 20_000_000):
            data = os.urandom(size)
            (self.mac / "in").write_bytes(data)
            self.go(self.place.upload_file(self.mac / "in", f"{self.base}/new/folder/f"))
            self.go(self.place.download_file(f"{self.base}/new/folder/f", self.mac / "o/out"))
            self.assertEqual((self.mac / "o/out").read_bytes(), data)

    def test_file_modes(self) -> None:
        (self.mac / "run.sh").write_text("#!/bin/sh\necho ran\n")
        (self.mac / "run.sh").chmod(0o755)
        self.go(self.place.upload_file(self.mac / "run.sh", f"{self.base}/run.sh"))
        self.assertEqual(self.said(f"{self.base}/run.sh"), "ran\n")
        self.go(self.place.download_file(f"{self.base}/run.sh", self.mac / "back"))
        self.assertTrue(os.access(self.mac / "back", os.X_OK))

    def test_file_into_a_folder(self) -> None:
        (self.mac / "name").write_text("x")
        self.go(self.place.exec(f"mkdir {self.base}/there"))
        self.go(self.place.upload_file(self.mac / "name", f"{self.base}/there"))
        self.go(self.place.upload_file(self.mac / "name", f"{self.base}/new/"))
        self.said(f"test -f {self.base}/there/name && test -f {self.base}/new/name")

    def test_odd_names(self) -> None:
        for number, name in enumerate(ODD_NAMES):
            (self.mac / "in").write_text(name)
            target = f"{self.base}/{name}/{name}"
            self.go(self.place.upload_file(self.mac / "in", target))
            self.assertTrue(self.go(self.place.is_file(target)), name)
            self.go(self.place.download_file(target, self.mac / f"{number}" / name))
            self.assertEqual((self.mac / f"{number}" / name).read_text(), name)
        self.go(self.place.download_dir(self.base, self.mac / "all"))
        self.assertEqual({p.name for p in (self.mac / "all").iterdir()}, set(ODD_NAMES))
        self.assertEqual(self.said(f"find {self.base} . -name pwned"), "")

    def test_folders(self) -> None:
        tree = self.mac / "tree"
        (tree / "sub/empty").mkdir(parents=True)
        (tree / "sub/run").write_text("x")
        (tree / "sub/run").chmod(0o755)
        (tree / "link").symlink_to("sub/run")
        self.go(self.place.upload_dir(tree, f"{self.base}/a/b"))
        self.said(f"cd {self.base}/a/b && test -x sub/run && test -d sub/empty && test -L link")
        (self.mac / "back/sub").mkdir(parents=True)
        (self.mac / "back/sub/run").write_text("old")
        (self.mac / "back/stays").write_text("mine")
        self.go(self.place.download_dir(f"{self.base}/a/b", self.mac / "back"))
        self.assertEqual((self.mac / "back/link").read_text(), "x")
        self.assertTrue((self.mac / "back/sub/empty").is_dir())
        self.assertEqual((self.mac / "back/stays").read_text(), "mine")

    def test_empty_folder(self) -> None:
        (self.mac / "none").mkdir()
        self.go(self.place.upload_dir(self.mac / "none", f"{self.base}/none"))
        self.go(self.place.download_dir(f"{self.base}/none", self.mac / "none2"))
        self.assertEqual(list((self.mac / "none2").iterdir()), [])

    def test_missing(self) -> None:
        for work in (
            self.place.upload_file(self.mac / "no", f"{self.base}/no"),
            self.place.upload_dir(self.mac / "no", f"{self.base}/no"),
        ):
            with self.assertRaises(FileNotFoundError):
                self.go(work)
        self.go(self.place.exec(f"mkdir {self.base}/folder"))
        for work in (
            self.place.download_file(f"{self.base}/no", self.mac / "x"),
            self.place.download_file(f"{self.base}/folder", self.mac / "x"),
            self.place.download_dir(f"{self.base}/no", self.mac / "y"),
        ):
            with self.assertRaises(PlaceError):
                self.go(work)
        self.assertFalse((self.mac / "x").exists())

    def test_what_an_agent_may_leave(self) -> None:
        """Links out of the folder and special files stay behind; the rest still comes."""
        self.said(
            f"cd {self.base} && ln -s /etc/passwd out && ln -s ../../../x up && mkfifo pipe "
            "&& echo good > good"
        )
        self.go(self.place.download_dir(self.base, self.mac / "back"))
        self.assertEqual([p.name for p in (self.mac / "back").iterdir()], ["good"])

    def test_link_on_the_mac_is_not_followed(self) -> None:
        (self.mac / "victim").write_text("safe")
        (self.mac / "out").symlink_to(self.mac / "victim")
        self.said(f"echo new > {self.base}/f")
        self.go(self.place.download_file(f"{self.base}/f", self.mac / "out"))
        self.assertEqual((self.mac / "victim").read_text(), "safe")

    def test_copy_that_is_too_large(self) -> None:
        self.said(f"head -c 3000000 /dev/zero > {self.base}/big")
        kept = self.place.options.copy_limit_mb
        self.place.options.copy_limit_mb = 1
        try:
            with self.assertRaises((PlaceError, ValueError)):
                self.go(self.place.download_file(f"{self.base}/big", self.mac / "big"))
        finally:
            self.place.options.copy_limit_mb = kept
        self.assertFalse((self.mac / "big").exists())

    def test_harbors_own_helpers(self) -> None:
        """The methods of the base class that are built on this place's."""
        self.go(self.place.ensure_dirs([f"{self.base}/made"]))
        self.assertTrue(self.go(self.place.is_dir(f"{self.base}/made")))
        self.assertFalse(self.go(self.place.is_file(f"{self.base}/made")))
        self.said(f"cd {self.base}/made && echo a > a.txt && echo b > b.log")
        more = {"source_dir": f"{self.base}/made"}
        self.go(
            self.place.download_dir_with_exclusions(
                target_dir=self.mac / "e", exclude=["*.log"], **more
            )
        )
        self.go(
            self.place.download_dir_filtered(target_dir=self.mac / "f", include=["*.log"], **more)
        )
        self.assertEqual([p.name for p in (self.mac / "e").iterdir()], ["a.txt"])
        self.assertEqual([p.name for p in (self.mac / "f").iterdir()], ["b.log"])
        self.go(self.place.empty_dirs([f"{self.base}/made"]))
        self.assertEqual(self.said(f"ls {self.base}/made"), "")

    def test_a_second_start(self) -> None:
        with self.assertRaises(PlaceError):
            self.go(self.place.start(force_build=False))
        self.said("true")
