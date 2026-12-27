# hook-sets

Hook settings that Aviary can add to an agent in a run, one folder per agent. A hook is a command
the agent runs before or after a tool call.

## What is here

| Folder | Content |
|---|---|
| [`claude-code/`](claude-code/README.md) | Hooks that cut long output and gate large reads |

## Rules here

- One folder per agent, one JSON file per hook set.
- The daemon reads a set from the app bundle, when an agent definition names it.

## Tests

```sh
swift test --filter LeanHookSetTests
```
