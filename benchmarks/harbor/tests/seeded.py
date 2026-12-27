"""The place with one package put in beforehand, for the check with a real task.

The reference solution of `fin-saccr-rwa` installs openpyxl from the package index. The same version
is in the task's verifier image, so it is copied from there and `pip` is told to use no index: the
check then needs nothing from the internet but the two images. Not for a benchmark run, whose
container must stay as published.
"""

from typing import Any

from aviary_harbor.environment import CONTAINER, PLATFORM, AviaryEnvironment, words

VERIFIER = (
    "docker.io/harborframework/terminal-bench"
    "@sha256:57ef298bc312a6b0e2f8aaf31b27fee1b73912c3c04f9eaaa856088ffd0b75ec"
)
_OUT = (
    'd=$(python -c "import openpyxl; print(openpyxl.__path__[0])")/..'
    ' && cd "$d" && tar -cf - openpyxl et_xmlfile openpyxl-*.dist-info et_xmlfile-*.dist-info'
)
_IN = 'cd "$(python3 -c "import site; print(site.getsitepackages()[0])")" && tar -xf -'


class SeededEnvironment(AviaryEnvironment):
    def __init__(self, *args: Any, **kwargs: Any) -> None:
        super().__init__(*args, **kwargs)
        self._persistent_env = {**self._persistent_env, "PIP_NO_INDEX": "1"}

    async def _start(self) -> None:
        await super()._start()
        if not self.session_id.endswith("__env"):
            return
        await self._podman("pull", "-q", "--platform", PLATFORM, VERIFIER, limit=1200)
        out = ["podman", "run", "--rm", "--network", "none", "--pull=never"]
        out += ["--platform", PLATFORM, VERIFIER, "sh", "-c", _OUT]
        into = ["podman", "exec", "-i", "-u", "0", CONTAINER, "sh", "-c", _IN]
        script = f"set -o pipefail; {words(out)} </dev/null | {words(into)}"
        done = await self._run.script(script, limit=300)
        if done.code != 0:
            raise RuntimeError(f"The package could not be put in: {done.err.decode()[-600:]}")
