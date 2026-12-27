# agents

The agent definitions Aviary ships: one JSON file per agent. A definition says how to install and
start the agent in a run's VM, which network rules and credentials it needs, and its models. Its
`launch.headless` says how the agent takes a task with nobody there, in which form it prints the
result, and with `refusesWithoutAnswer` whether it refuses a tool call that nobody can allow.
Its `sessions` says where the agent keeps its conversations and how the id is read from a file's path;
without it, Aviary cannot tell which conversation a run used. Its `files` says where Aviary writes the
shared memory, the subagents, the skill and the MCP servers of a run, and its `hooks` how the agent
names the moments and the tools that Aviary's hooks ask for.

## What is here

| File | Content |
|---|---|
| `claude-code.json` | Claude Code |
| `codex.json` | Codex |

## How to use it

The build copies the files to `Contents/Resources/agents/` in the app bundle. To read one:

```sh
python3 -m json.tool apps/Aviary/Resources/agents/codex.json
```

## Depends on / used by

The daemon decodes them into `AgentDefinition`
([`daemon/aviaryd/Images`](../../../../daemon/aviaryd/Images/README.md)). The command line reads the
same files for its agent choices. The ids of the bundled agents are also listed in
`daemon/aviaryd/Config/Defaults/V1Defaults.swift`.

## Rules here

- Only bundled definitions are accepted.
- An agent with a `guidePath` lists `~/.aviary/task` in `persist`, so the task files come back on
  resume.

## Tests

```sh
swift test --filter AgentDefinition
```
