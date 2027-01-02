# texts

`aviary-work.md` is the skill that Claude Code gets with its subagents on a cluster. `go/agentdef/guide.go` embeds it and puts a
sentence in the place of `{saved}`.

The Mac has the same text in `daemon/aviaryd/Runs/SubagentFiles.swift`. Change it there, run `make vectors-write`, and change this
file until the test passes:

```sh
cd go/agentdef && GOWORK=off go test ./...
```
