# run

A Go library with what a run on a cluster is, without the cluster: the types of the
[run API](../../api/run/v1/README.md), the states of a run, the create that can be sent twice, and the
driver that takes one run of a command or an agent from its first state to its last.

It does no input or output. The keeper ([`go/keeper`](../keeper/README.md)) gives it the time, the
machine, the gateway, the store and the policy.

## What is here

| Path | Content |
|---|---|
| `doc.go` | The overview that `go doc` shows |
| `api.json`, `make_api.py`, `api.go` | The contract as JSON, the script that makes it from `openapi.yaml`, and its reader |
| `types.go`, `fault.go` | The types of the contract, and its errors |
| `states.go` | Every state and, in the table `Moves`, every allowed change |
| `validate.go` | Strict JSON, and the check of a value against a schema of the contract |
| `request.go` | `ParseRequest`, and `CheckOffer`: what a place lacks is refused by name |
| `create.go` | `Creator`: createRun with its idempotency key; `MemoryRuns` |
| `parts.go` | The interfaces `Clock`, `Guest`, `Gateway`, `Store` and `Policy`, and `Limits` |
| `intake.go` | What the client still has to send, piece by piece |
| `report.go` | `EndReport`: what a keeper leaves for the operator when it ends, with `Visit` (who reached a closed listener), and its exit statuses |
| `driver.go`, `end.go` | `Driver`: the way of a run, and its end |
| `*_test.go` | Tests with a clock that does not wait, and one fuzz target |

## How to use it

```go
d, err := run.New(run.Config{
	Clock: run.SystemClock{}, Guest: guest, Gateway: gateway, Store: store, Policy: policy,
	Limits: run.DefaultLimits(), Request: request, Run: created,
})
go func() { ended, err := d.Drive(ctx) }()

now, changed := d.Run()       // the run, and a channel that closes at the next change
now = d.Stop(ctx, caller)     // from any goroutine, at any time
now, err = d.Extend(ctx, caller, 90)
```

After a change of `openapi.yaml`, make the copy again. It needs PyYAML:

```sh
python3 go/run/make_api.py
```

## Rules here

- **A Stop wins.** It is looked at before everything else, no part of the keeper can hold it back, and it
  needs no log. Until a run is `ending`, a Stop that was taken decides how the run ended.
- **What cannot be recorded does not run.** The start marker is safe before the program starts.
- **Fail closed.** A helper that dies, a cut that fails and a program nobody can follow each end the run,
  as `keeper_lost`: the contract has no reason of its own for them.
- A state changes only by a row of `Moves`. Another change is a fault that ends the keeper.
- The end has one order: the program, the network, the result, the log, the machine.
- A request is checked against the contract itself. There is no second list of rules to keep equal.
- `Failure` and `Error` hold words of Aviary. What the parts say is in the error of `Drive`.
- Every wait of a test is in a `testing/synctest` bubble, so no test depends on the load of the machine.

## Depends on / used by

- Uses the standard library only.
- Used by [`go/keeper`](../keeper/README.md).

## Tests

```sh
cd go/run && GOWORK=off go test -race ./...
GOWORK=off go test -run '^$' -fuzz '^FuzzParseRequest$' -fuzztime 30s .
```

## Not finished

- `New` refuses saved states, an agent without `Config.Agents`, and a text of the environment from a Kubernetes Secret. They come. A secret
  from a Kubernetes Secret passes only with `Config.Given`, for a keeper that takes the value itself; the run does not
  wait for it.
- A new keeper that collects what a lost one left is not built.
- `Runs` has only the form in memory. On a cluster the object of the kind `Run` is the claim.
- With more than one policy the start marker names none, because the record contract has room for one.
