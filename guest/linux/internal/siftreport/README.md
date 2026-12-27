# siftreport

The report of one shortened call. The hook sends it as one datagram to the guest agent, which reads it
with `Parse`. Both sides use this package, so the format lives in one place.

## What is here

| Path | Content |
|---|---|
| `siftreport.go` | `Report`, `Encode`, `Send`, `Parse`, `RuleOf` |
| `siftreport_test.go` | Tests of the round trip and refusals |

## How to use it

```sh
cd guest/linux && go doc ./internal/siftreport
```

`Send(socket, report)` in a hook; `Parse(data)` in the guest agent.

## Depends on / used by

- Uses `proto`.
- Used by `hook`, `run` and `sift`.

## Rules here

- The report carries numbers only, as seen from the agent's side of the VM.
- The agent can change its store and send its own reports, so a saving is a figure, not a record.

## Tests

```sh
cd guest/linux && go test ./internal/siftreport
```
