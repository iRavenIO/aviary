"""The checks of a place in a VM, then whole Harbor jobs. No model and no key.

The scenario `harbor-place` of the integration runner starts this, with an Aviary of its own:
`AVIARY_PLACE` names the place file and `AVIARY_PLACE_TASK` a copy of `tasks/fin-saccr-rwa` of
terminal-bench 4.1.0. Runs start one after the other, never two at a time.
"""

import asyncio
import json
import os
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

from checks import IMAGE, PlaceChecks, make_place
from seeded import VERIFIER

from aviary_harbor.link import Aviary

PLACE = Path(os.environ["AVIARY_PLACE"])
OPTIONS = json.loads(PLACE.read_text())
FETCH = """
import sys, urllib.error, urllib.request
try: print(urllib.request.urlopen(sys.argv[1], timeout=20).status)
except urllib.error.HTTPError as error: print(error.code, error.read()[:300])
except Exception as error: print(repr(error)[:300])
"""


def runs() -> dict[str, str]:
    aviary = Aviary(*(Path(OPTIONS[name]) for name in ("program", "root", "home")))
    return asyncio.run(aviary.active_runs())


class A_InVM(PlaceChecks, unittest.TestCase):
    @classmethod
    def prepare(cls) -> None:
        cls.options = OPTIONS

    async def alive(self, token: str) -> bool:
        # Under translation a command line starts with the translator, so it is not anchored. The
        # brackets keep the look from finding itself.
        look = (
            "for p in /proc/[0-9]*; do tr '\\0' ' ' <$p/cmdline; echo; done 2>/dev/null"
            f" | grep '{token[:-1]}[{token[-1]}]'"
        )
        return (await self.place.exec(look, user="root")).return_code == 0

    def test_users(self) -> None:
        self.assertEqual(self.said("id -un"), "root\n")
        self.assertEqual(self.said("id -un", user="nobody"), "nobody\n")
        self.assertEqual(self.said("id -u", user=1234), "1234\n")
        with self.place.with_default_user("nobody"):
            self.assertEqual(self.said("id -un"), "nobody\n")

    def test_a_user_that_is_not_there(self) -> None:
        done = self.go(self.place.exec("true", user="no-such-user"))
        self.assertNotEqual(done.return_code, 0)

    def test_the_container(self) -> None:
        self.assertEqual(self.said("uname -m"), "x86_64\n")
        said = self.said("cat /sys/fs/cgroup/cpu.max /sys/fs/cgroup/memory.max")
        self.assertEqual(said, "200000 100000\n4294967296\n")
        self.assertIn("timeout", self.said("tr '\\0' ' ' </proc/$PPID/cmdline"))

    def test_https_through_the_gateway(self) -> None:
        url = "https://registry-1.docker.io/v2/"
        fetch = ["python3", "-c", FETCH, url]
        self.assertTrue(self.said(shlex.join(fetch)).startswith("401"), "with the certificate")
        without = self.said("env -u SSL_CERT_FILE " + shlex.join(fetch))
        self.assertIn("CERTIFICATE_VERIFY_FAILED", without)

    def test_hosts_of_models_are_refused(self) -> None:
        for host in ("api.anthropic.com", "api.openai.com"):
            said = self.said(shlex.join(["python3", "-c", FETCH, f"https://{host}/"]))
            print("  refused:", host, said.strip())
            self.assertRegex(said, "^403 .*Aviary")

    def leaves_its_group(self, seconds: int) -> str:
        code = f'import os; os.setsid(); os.execlp("sleep", "sleep", "{seconds}")'
        return shlex.join(["python3", "-c", code])

    def test_limit_reaches_what_left_the_group(self) -> None:
        with self.assertRaisesRegex(RuntimeError, "timed out"):
            self.go(self.place.exec(self.leaves_its_group(7781) + " & sleep 60", timeout_sec=4))
        self.assertFalse(self.go(self.alive("sleep 7781")))

    def test_cancel_reaches_other_users_and_what_left_the_group(self) -> None:
        async def work() -> None:
            command = self.leaves_its_group(7782) + " & trap '' TERM; sleep 7783; sleep 7784"
            task = asyncio.create_task(self.place.exec(command, user="nobody"))
            await asyncio.sleep(6)
            self.assertTrue(await self.alive("sleep 7782"))
            task.cancel()
            await task

        with self.assertRaises(asyncio.CancelledError):
            self.go(work())
        for seconds in (7782, 7783, 7784):
            self.assertFalse(self.go(self.alive(f"sleep {seconds}")), seconds)


class B_Ends(unittest.TestCase):
    """What an interrupted start and a killed Harbor leave behind."""

    def setUp(self) -> None:
        self.folder = Path(tempfile.mkdtemp(prefix="place-ends-"))
        self.addCleanup(shutil.rmtree, self.folder)
        self.assertEqual(runs(), {})

    def test_interrupted_start(self) -> None:
        async def work() -> None:
            async with asyncio.timeout(4):
                await make_place(self.folder, OPTIONS).start(force_build=False)

        with self.assertRaises(TimeoutError):
            asyncio.run(work())
        self.assertEqual(runs(), {})

    def test_killed(self) -> None:
        script = (
            "import asyncio, json, sys; from pathlib import Path; from checks import make_place\n"
            "place = make_place(Path(sys.argv[1]), json.loads(sys.argv[2]))\n"
            "async def go():\n"
            "    await place.start(False); print('up', flush=True); await asyncio.sleep(600)\n"
            "asyncio.run(go())\n"
        )
        words = [sys.executable, "-c", script, str(self.folder), json.dumps(OPTIONS)]
        with subprocess.Popen(words, stdout=subprocess.PIPE) as child:
            self.assertEqual(child.stdout.readline(), b"up\n")
            self.assertEqual(len(runs()), 1)
            child.send_signal(signal.SIGKILL)
        began = time.monotonic()
        while runs() and time.monotonic() - began < 60:
            time.sleep(1)
        print(f"  gone {time.monotonic() - began:.1f} s after Harbor was killed")
        self.assertEqual(runs(), {})


class C_Jobs(unittest.TestCase):
    def test_solution_and_no_op(self) -> None:
        folder = Path(tempfile.mkdtemp(prefix="place-jobs-"))
        self.addCleanup(shutil.rmtree, folder)
        # The release of the benchmark names the published images in this way.
        task = folder / "fin-saccr-rwa"
        shutil.copytree(os.environ["AVIARY_PLACE_TASK"], task)
        text = (task / "task.toml").read_text()
        self.assertEqual(text.count("\n[environment]\n"), 1)
        text = text.replace("\n[environment]\n", f'\n[environment]\ndocker_image = "{IMAGE}"\n')
        text += f'\n[verifier.environment]\ndocker_image = "{VERIFIER}"\n'
        (task / "task.toml").write_text(text)
        place = folder / "place.json"
        place.write_text(json.dumps({**OPTIONS, "host_verifier": True}))
        for agent, reward in (("oracle", 1), ("nop", 0)):
            words = ["--agent", agent, "--name", agent, "--grade", "--place", str(place)]
            words += ["--task", str(task), "--jobs", str(folder / "jobs")]
            if agent == "oracle":
                words += ["--import-path", "seeded:SeededEnvironment"]
            began = time.monotonic()
            done = subprocess.run(
                [sys.executable, "-W", "ignore", "-m", "aviary_harbor", *words],
                capture_output=True,
                text=True,
            )
            lines = done.stdout.splitlines()
            line = next((s for s in lines if s.startswith("AVIARY-HARBOR ")), "")
            print(f"  {agent}: {time.monotonic() - began:.0f} s {line}", flush=True)
            self.assertEqual(done.returncode, 0, done.stdout[-1500:] + done.stderr[-2500:])
            self.assertEqual(runs(), {})
            rewards = json.loads(line.removeprefix("AVIARY-HARBOR "))["rewards"]
            self.assertEqual(rewards["reward"], reward)


if __name__ == "__main__":
    unittest.main(verbosity=2)
