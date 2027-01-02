# agent-files

The files that belong to root and come with an agent: its managed settings, its guide, its subagents and the skill.
`claude-code.json` has one case for each set of settings, with every path and its text.

`AgentFilesVectorTests` (Swift) makes them with the code of the Mac's daemon. `go/agentdef`, which a cluster uses, has to
give the same bytes. Codex has no such file: its guide lies in its home.

```sh
make vectors         # fails when one of the two differs
make vectors-write   # writes the files again with the Swift code
cd go/agentdef && GOWORK=off go test ./...
```
