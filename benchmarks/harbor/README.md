# benchmarks/harbor

A place for [Harbor](https://github.com/harbor-framework/harbor), the runner of Terminal-Bench. A
place (Harbor says environment) is where a task's commands run. With `AviaryEnvironment` that is a
container inside an Aviary run: side B of the benchmark.

## What is here

| Path | Content |
|---|---|
| [`aviary_harbor/`](aviary_harbor/README.md) | The class, and a command that runs one job without a model |
| [`tests/`](tests/README.md) | The checks of a place, with stand-in programs and in a VM |
| `pyproject.toml`, `uv.lock` | Harbor 0.31.0 and all its packages, with their hashes |

## How it works

1. `start` runs `aviary run --ssh` with a shell in place of an agent, then `podman pull` and
   `podman run` in the VM, over SSH.
2. A command becomes `podman exec main timeout <limit> bash -c <command>`. Files go as a stream.
3. `stop` removes the container, stops the run and asks `aviary ps` whether it is gone.

| Question | Answer |
|---|---|
| Which Aviary? | Only the one that the place file names. Never the installed one, never one from the `PATH` |
| When does a command end? | At its limit, inside the container; 9 hours when Harbor gives none |
| What if Harbor cancels it, or the connection is cut? | Its processes in the container are found by a variable and ended, whatever user they have. If that fails, the run is stopped. A process that removes the variable on purpose lives until the run stops |
| What if Harbor is killed? | The shell of the run loses its input and ends, and the run with it |
| Does the container trust the run's certificate? | Yes. The VM's bundle is mounted read-only, and the five variables that Aviary gives an agent name it |

## How to use it

It needs macOS with [`uv`](https://docs.astral.sh/uv/), Python 3.12, a development build of Aviary
whose daemon runs, and a project with `image.rosetta: true` and a built image. The agent of the run
must be a shell; today only the integration runner has such an Aviary (see "Not finished").

```sh
export UV_PROJECT_ENVIRONMENT=$PWD/.build/b1/venv
uv sync --locked --project benchmarks/harbor

cat > place.json <<'END'
{"program": "/full/path/to/aviary", "root": "/full/path/to/its/root",
 "home": "/full/path/to/its/home", "project": "/full/path/to/a/project"}
END
cd benchmarks/harbor
../../.build/b1/venv/bin/python -m aviary_harbor --agent oracle --task <task folder> \
  --place <place file> --jobs <folder> --name first
```

`oracle` runs the task's own reference solution and `nop` does nothing. No other agent can be named.
Harbor's own command takes the class with
`-e aviary_harbor.environment:AviaryEnvironment --ek program=...`; the refusals below hold there too.

## The verifier runs elsewhere

Harbor makes the verifier's place from the same class as the agent's. This class hosts the agent's
container only. The option `verifier` names the class for the other place, and Harbor then grades as
always, after the agent's run has ended:

```json
{"verifier": {"import_path": "module.path:SideA", "kwargs": {}}}
```

Without it a job with a verifier is refused. `host_verifier: true` puts the verifier into a second
Aviary run; that is for the checks here, not for a measurement.

Harbor's `job regrade` is no replacement: it refuses a trial in which the agent did not write one of
the files that the task names. Such a trial has to count as failed.

## What it refuses

| What | Why |
|---|---|
| A variable that looks like a sign-in, such as `ANTHROPIC_API_KEY` | No paid model. The run also refuses the hosts of model services |
| Harbor's telemetry | Turned off when the class loads and before each start. If Harbor does not take it, nothing starts |
| A program in an app bundle, and a release build | Both would use the person's own Aviary |
| A task with Compose (11 of the 63) | One container only, for now |
| An image without a digest, and a task without a published image | A tag can move |
| Folders of the Mac as mounts, and a list of allowed hosts | Not built |

## Rules here

- A task's name, path, command and variable is untrusted. Each goes into a script through
  `environment.words`, never by hand.
- Scripts go to the VM over standard input, so the Mac's process list shows none of them.
- What comes out of a container is unpacked with Python's `data` filter and up to a size.
- Harbor's version is exact. Its interface is internal, so a new version is a change of
  `pyproject.toml`, `uv.lock` and the tests together.

## Depends on / used by

- Depends on the `aviary` command: `run --ssh` (a hidden option), `ssh-config`, `ps --json`, `stop`,
  and `config path --root`, which only development builds have. The name of a run comes from its
  certificate in the VM, else from `ps`.
- Used by the scenario `harbor-place` of the
  [integration runner](../../tests/integration/runner/README.md).

## Tests

See [`tests/`](tests/README.md).

## Not finished

- **A run without an agent.** Aviary always starts an agent program. The place needs a shell there, which
  only the test definition of the integration runner gives. With Claude Code or Codex the start fails.
- Compose. Harbor's own Podman place does all of it, but hands Compose files and folders of the Mac
  to a local `podman`. A class on top of it would have to copy those into the VM first.
- Side A, and the gateway's rules for each task.
- A run takes four SSH connections at once. The place uses three and keeps one for the clean-up, so a
  fourth command waits.
- Each run pulls its image again. In one try that took over eight minutes of the ten that the task
  allows for a start.
- The Mac asleep, and a command of several hours over one connection: not tried.
