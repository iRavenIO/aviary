# claude-code hook sets

Hook settings Aviary can add to Claude Code in a run. A hook is a command that the agent runs
before or after a tool call. These commands call `aviary-guest`, the program inside the VM.

## What is here

| File | Content |
|---|---|
| `aviary-context.json` | Hooks `cap-output`, `cap-effort` and `read-gate` |

## How to use it

The build copies the folder to `Contents/Resources/hook-sets/claude-code/`. To read the set:

```sh
python3 -m json.tool apps/Aviary/Resources/hook-sets/claude-code/aviary-context.json
```

## Depends on / used by

The agent definition [`claude-code.json`](../../agents/claude-code.json) names the set. The daemon
reads it from the bundle (`daemon/aviaryd/Images/BaseImages.swift`, at most 16 KiB per file).
The hook commands are in `guest/linux`.

## Rules here

- One folder per agent, one `<set>.json` file per hook set.
- A hook set is never read as an agent definition.

## Tests

```sh
swift test --filter LeanHookSetTests
```
