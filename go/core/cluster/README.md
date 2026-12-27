# cluster

What a core reads and writes outside of its volume: its mark, the ids of its seal keys, which keeper speaks for a run, who
may enter, and since when the place is trusted. [`../SPEC.md`](../SPEC.md), section 8, has the rules.

| File | Content |
|---|---|
| `source.go` | `Source`, the interface, and the names of the ConfigMaps |
| `kube.go` | `Kube`: the form on a cluster |
| `folder.go` | `Folder`: the same in files, for tests and a machine without a cluster |
| `directory.go` | `Directory`: who a key is, from a picture that is a few seconds old at most |

## The rights on a cluster

The account `aviary-core` needs these in its own namespace, and has nothing else:

| Object | Verbs | For |
|---|---|---|
| `configmaps` | `get`, `list`, `create` | `run-<uid>` and `place`; making `core-keys` once |
| `configmaps` `core-keys` | `update` | The mark (`mark.json`) and the ids of the keys (`keys.json`) |
| `runaccesses` | `get`, `list` | Accesses to ended runs |

The chart gives exactly these. When one is missing, the error names it.

## How to use it

```go
source, err := cluster.InCluster("aviary-system") // or cluster.Folder("/tmp/place")
directory := cluster.NewDirectory(source, nil, log)
from, there, err := directory.Keeper(ctx, pin)    // for intake.NewServer
may, err := directory.Accesses(ctx, pin)          // what a client's key may do
```

## Rules here

- **An error is never an empty answer.** "Nobody knows" lets nobody in, and ends no run. A run whose ConfigMap cannot be read
  is named by `Runs`, and `Listing.Gone` is true only when it is certain.
- **A server that hangs holds nobody.** One read runs beside the questions; the last picture answers for a minute.
- **The mark is changed only when it is still the one that was read**, by the version of the ConfigMap. No ConfigMap means that
  no core was ever here. A ConfigMap without the mark means that somebody took it out, and the core does not start.
- The token of the account is read again for each request, and goes only to the API server, whose certificate is checked.

Depends on [`go/core`](../README.md) and [`session`](../session/README.md); [`aviary-core`](../cmd/aviary-core/README.md) uses it.

```sh
cd go/core && GOWORK=off go test ./cluster/
```

The tests run against an API server in the test itself that allows what the chart allows. A real one was not used.
