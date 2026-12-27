"""Runs one Harbor job in the Aviary place, with an agent that calls no model.

    python -m aviary_harbor --agent oracle|nop --task <folder> --place <file> --jobs <folder> \
        --name <job> [--grade]

The place file is JSON with the options of `AviaryOptions`. Without `--grade` the job ends after the
agent's part and keeps the files the task names.
There is no way to name another agent here: a job that calls a paid model is not built,
and only a person starts one.
"""

import argparse
import asyncio
import json
import os
import sys
from pathlib import Path

from aviary_harbor import guard

IMPORT_PATH = "aviary_harbor.environment:AviaryEnvironment"
FREE_AGENTS = ("oracle", "nop")
_KEPT = ("HOME", "PATH", "TMPDIR", "LANG", "TERM", "USER", "LOGNAME")


def clean_environment() -> None:
    """Leaves nothing in this process that a task could ask for: its files may name variables of
    the Mac, and Harbor would put their values into the container."""
    kept = {name: os.environ[name] for name in _KEPT if name in os.environ}
    os.environ.clear()
    os.environ.update(kept)
    guard.turn_telemetry_off()


def arguments(given: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(prog="aviary_harbor", allow_abbrev=False)
    parser.add_argument("--agent", choices=FREE_AGENTS, required=True)
    parser.add_argument("--grade", action="store_true", help="also run the task's verifier")
    parser.add_argument("--name", required=True, help="the name of the job's folder")
    for name in ("--task", "--place", "--jobs"):
        parser.add_argument(name, type=Path, required=True)
    # For the checks of this folder, which put a class of their own around the place.
    parser.add_argument("--import-path", default=IMPORT_PATH)
    read = parser.parse_args(given)
    read.options = json.loads(read.place.read_text())
    if read.grade and not (read.options.get("verifier") or read.options.get("host_verifier")):
        parser.error("--grade needs the option `verifier` in the place file")
    return read


async def job(given: argparse.Namespace) -> int:
    # Harbor is imported after the environment is clean.
    from harbor.job import Job
    from harbor.models.job.config import JobConfig
    from harbor.models.trial.config import (
        AgentConfig,
        EnvironmentConfig,
        TaskConfig,
        VerifierConfig,
    )

    guard.require_telemetry_off()
    config = JobConfig(
        job_name=given.name,
        jobs_dir=given.jobs.resolve(),
        n_concurrent_trials=1,
        quiet=True,
        environment=EnvironmentConfig(import_path=given.import_path, kwargs=given.options),
        verifier=VerifierConfig(disable=not given.grade),
        agents=[AgentConfig(name=given.agent)],
        tasks=[TaskConfig(path=given.task.resolve())],
    )
    result = await (await Job.create(config)).run()
    failed = 0
    for trial in result.trial_results:
        error = trial.exception_info
        failed += error is not None
        said = {
            "trial": trial.trial_name,
            "error": error and f"{error.exception_type}: {error.exception_message}"[:400],
            "rewards": trial.verifier_result and trial.verifier_result.rewards,
        }
        print("AVIARY-HARBOR " + json.dumps(said, default=str))
    return 1 if failed or not result.trial_results else 0


def main() -> int:
    given = arguments(sys.argv[1:])
    clean_environment()
    return asyncio.run(job(given))


if __name__ == "__main__":
    sys.exit(main())
