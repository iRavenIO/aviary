# front

Makes a run on a cluster that a client reaches directly, with the rights of the person at the client. There is no service of
ours in between: `Front` writes the objects `Run` and `RunAccess`.

| Call | What it does |
|---|---|
| `Create` | A `Run` from the body of `createRun`, once for each idempotency key |
| `Access` | A `RunAccess` that lets the holder of a key use the run |
| `Find` | The id and the state that the operator wrote |
| `Withdraw` | Takes a run back that has not begun: it sets `spec.stop` on the object that was read, with its uid and version, at most 5 times when it changes meanwhile. The object stays, so a repeat of `Create` finds it. The caller needs `patch` on `runs` |
| `Place` | The levels and the fingerprint of the core from the `ClusterPolicy` |
| `Who` | The name of the caller, from the API server |
| `SetSecret` | A key for requests to one host, in a new Secret (`secrets.go`). It writes over nothing |
| `ReplaceSecret`, `RemoveSecret` | Another value, or no Secret any more; only for a Secret that `SetSecret` made |

## How to use it

```go
f := front.Front{API: api, Namespace: "team"} // api sends one request with the client's own kubeconfig
made, err := f.Create(ctx, key, body)
err = f.Access(ctx, made, publicKey, 60)
```

Then the client opens a session with the core and with the keeper. Before it seals a secret it gives `made.Request` and
`made.Creator` to `runkey.Open`.

## Rules here

- **The name of the object comes from the caller and the key**, as a hash. So the API server itself makes sure that one key makes
  one run, also when an answer was lost. Another body, byte by byte, is `idempotency_conflict`.
- `createdBy` is the name that the API server gives, and the admission rule of the chart holds it against the caller.
- The names of members change from `idle_minutes` to `idleMinutes`. The keys below `labels` and `settings` stay.
- **A Secret is ours when it has the label `aviary.iraven.io/allow: use` and the annotation `aviary.iraven.io/made-by: aviary-run`.**
  Any other one is neither written over nor removed. The value is in no error, and no word of the server is, since it can quote what it refused.
- A run that has begun is stopped by its keeper, which first collects the result.
- A key is kept as long as the object is there. When it is gone, the same key makes a new run.

Depends on [`runkey`](../runkey/README.md) and [`go/run`](../../run/README.md), which reads the request. [`go/client`](../../client/README.md) uses it.

```sh
cd go/core && GOWORK=off go test ./front/
```

The tests use an API server in memory. It was not run against a real one.
