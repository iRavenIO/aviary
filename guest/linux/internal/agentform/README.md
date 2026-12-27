# agentform

What the guest must know of a run's agent: the part of its definition that the host sends in
`configureRun.agentForm` (guest protocol 19). With it the guest needs no code for one agent.

## What is here

| File | Content |
|---|---|
| `agentform.go` | The form, its checks, and the file the hook program reads |
| `home.go` | Files in the agent's home: the seeds of the first start, and how two versions are joined |
| `agentform_test.go` | The shipped forms are read; faults are refused |

## How to use it

```go
form, err := agentform.Load(agentform.File)
if err != nil {
	return // no form: a hook says nothing
}
fmt.Println(form.Hooks.Tools.Shell)
```

## Depends on / used by

- Uses [`filejoin`](../filejoin/README.md).
- [`run`](../run/README.md) writes the file at a run's start and seeds the home files;
  [`hook`](../hook/README.md) reads it.
- The Mac makes the form in `daemon/aviaryd/Images/GuestAgentForm.swift`. A new key goes into both, and
  needs a new guest protocol: a key the guest does not know is refused.

## Rules here

- The file belongs to root, in a folder of root: the agent reads it and cannot change it.
- A path has no `..` part. The guest agent writes the home files as root.
- No form means no run: the guest refuses it in plain words, as the hooks protect the person.

## Tests

```sh
cd guest/linux && go test ./internal/agentform ./internal/hook ./internal/run
```

They read [`tests/fixtures/agent-form`](../../../../tests/fixtures/agent-form/README.md).
