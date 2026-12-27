"""The checks of a place with the stand-in programs of fake.py. No VM, no network."""

import subprocess
import unittest
from unittest import mock

import fake
from checks import PlaceChecks

from aviary_harbor import link


class WithStandIns(PlaceChecks, unittest.TestCase):
    @classmethod
    def prepare(cls) -> None:
        programs = fake.install(cls.folder / "fake")
        patch = mock.patch.object(link, "SSH", str(programs / "ssh"))
        patch.start()
        cls.addClassCleanup(patch.stop)
        cls.options = {
            "program": str(programs / "aviary"),
            **{name: str(cls.folder / "fake" / name) for name in ("root", "home", "project")},
        }

    async def alive(self, token: str) -> bool:
        found = subprocess.run(["/usr/bin/pgrep", "-f", f"^{token}"], capture_output=True)
        return found.returncode == 0


if __name__ == "__main__":
    unittest.main()
