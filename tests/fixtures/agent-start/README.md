# agent-start

What a run of each agent starts with, written by the daemon's own code. A change of the code that is
meant to change nothing leaves these files as they are.

## What is here

| Path | Holds |
|---|---|
| `claude-code.json`, `codex.json` | One entry for each start |
| `contents/` | The bytes of the files those starts write, named by the start of their SHA-256 |

The name of an entry says what the run was: the sign-in way, `skip` or `ask` for permission, the level
of Sift, `mcp` with servers of the project and of the Mac, `notebook` with a shared memory, `headless`
for a task with nobody there. An entry that starts with `one.` differs from one plain run in the one
thing its name says, for example an older guest.

| Field | Holds |
|---|---|
| `argv`, `environment` | The program with its arguments, and its variables |
| `files` | Each file: `system` (owned by root, a whole path) or `home` (below the agent's home), its mode and its content |
| `persist`, `readable` | What is kept between runs, and what Aviary may list or read |
| `rules`, `credentials` | The network rules, and the header each placeholder is replaced in |
| `notes` | What the person is told |
| `refused` | The run did not start, and why |

Three things differ in every run and are written as words: the id of the run (`RUN`), the end of a
placeholder (`RANDOM`) and the time in a sign-in file (`NOW`).

## How to use it

```sh
make vectors         # compare; what the code writes now goes to .build/agent-start
make vectors-write   # write the files again after a wanted change, then compare
```

Read the difference in git before a commit of new files: it is what every run will do from then on.

## Depends on / used by

- Written and checked by `daemon/aviaryd/Runs/Tests/AviaryRunsTests/AgentStartGoldenTests.swift`,
  through the run coordinator with a guest that is not real.
- Reads the definitions in `apps/Aviary/Resources/agents` and the hook sets beside them.

## Rules here

- Never edit the files by hand.
- No real secret, path or name: the sign-ins and the servers are test data.
