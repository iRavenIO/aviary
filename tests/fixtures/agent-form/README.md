# agent-form

The form of each shipped agent as the Mac sends it to a run's VM: one JSON line per agent.

`GuestAgentFormTests` (Swift) compares each file with what the definition in
`apps/Aviary/Resources/agents/` gives. The Go tests of `guest/linux/internal/hook`, `run` and `agentform`
run with the same files, so both sides are tested with the same bytes.

When a definition changes, the Swift test fails and shows the new line; put it into the file.

```sh
swift test --filter GuestAgentFormTests
cd guest/linux && go test ./internal/agentform ./internal/hook
```
