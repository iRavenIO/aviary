# agentdef

The Go types of an agent definition: the JSON file that tells Aviary how a coding agent is installed,
started and signed in. The Mac's daemon reads the same files with Swift types from the same schema.

## What is here

| File | Content |
|---|---|
| `definition_gen.go` | The types, generated from [`agent-definition-v1.schema.json`](../../schemas/agent-definition-v1.schema.json) |
| `agentdef.go` | `Read`: one definition |
| `check.go` | What `Read` refuses: the checks of the schema, on the JSON as it is written |
| `session.go` | `Resumes`: whether the agent can go on with a session. `SessionOf`: the session that a file belongs to |
| `signinfile.go` | The form of a file in which an agent keeps its sign-in, out of `sign-in-files.json` |
| `start.go` | `Start`: the command and the variables of a run of the agent. `Way`: a way to sign in. `Form`: what the guest must know of the agent: its home, its hooks, its subagents |
| `managed.go` | `ManagedFile`: the settings of root that stand above those of a project. `RootFolders`: where the files of root lie |
| `guide.go`, `texts/` | `Guidance`: the guide, the subagents and the skill that Aviary gives the agent |
| `managed_test.go` | Those files and the form are byte for byte those of the Mac |
| `start_test.go` | The order of the arguments, what is refused, and that every shipped agent starts |
| `agentdef_test.go` | The shipped definitions are read and written again without a loss; faults are refused |

## How to use it

```go
definition, err := agentdef.Read(data)
if err != nil {
	return err
}
fmt.Println(definition.Name, definition.Launch.Argv)
```

`Launch` and every other object that a file may leave out is a pointer.

## Depends on / used by

- Standard library only.
- The definitions are in [`apps/Aviary/Resources/agents/`](../../apps/Aviary/Resources/agents/README.md).
- [`keeper`](../keeper/README.md) starts an agent on a cluster with it. The Mac has its own code for the start
  (`daemon/aviaryd/Runs/RunStartPlan.swift`): a change of the order goes into both.
- The files of root are written on the Mac by `ManagedRunSettings.swift`, `AgentGuide.swift` and `SubagentFiles.swift`. Both are
  held to [`tests/fixtures/agent-files/`](../../tests/fixtures/agent-files/README.md). On a cluster a few words of the guide
  differ, since the box is a container and not a virtual machine on a Mac.

## Rules here

- Never edit `definition_gen.go`. Change the schema, then run `make schemas-write`.
- `Read` refuses what the schema refuses. The rules between keys are checked by the daemon.
- A choice that the agent cannot take is an error. `Start` never leaves one out.
- No error holds a value of the file: a secret may have been put in the wrong place.

## Tests

```sh
cd go/agentdef && GOWORK=off go test ./...
make schemas   # fails when the types are not what the schema gives
```
