# go

Go libraries of Aviary that programs in this repository and in other repositories can use. The programs of
the product do not live here: the network gateway is in [`gateway/`](../gateway/README.md), the guest program in
[`guest/`](../guest/README.md).

## What is here

| Path | Content |
|---|---|
| [`core/`](core/README.md) | The core of a cluster: takes the records of all runs from their keepers, seals them, and keeps their files encrypted |
| [`client/`](client/README.md) | The client of the run API, with the program `aviary-run` |
| [`kinds/`](kinds/README.md) | The Kubernetes kinds of Aviary: `Run`, `RunAccess`, `ClusterPolicy` |
| [`operator/`](operator/README.md) | The programs of Aviary's own namespace on a cluster: operator, relay, check of the network |
| [`defaults/`](defaults/README.md) | Reads the built-in values a run is held to: the default tree, the profiles, the rules and the country table |
| [`events/`](events/README.md) | Makes the event rows of a run from what the gateway helpers send |
| [`agentdef/`](agentdef/README.md) | The types of an agent definition, generated from its schema |
| [`link/`](link/README.md) | The connection between a run's guest program and its keeper |
| [`record/`](record/README.md) | Reads, writes and checks the records of an Aviary log, with the program `aviary-verify` |
| [`recordsqlite/`](recordsqlite/README.md) | Keeps such a log in one SQLite file, with a program that measures a disk |
| [`run/`](run/README.md) | A run on a cluster: the types of the run API, its states, and the driver of one command |
| [`keeper/`](keeper/README.md) | The program of the keeper pod: joins the driver, the link and the helpers of the gateway |
| [`together/`](together/README.md) | Tests only: the programs of a run on a cluster as processes, together |
| [`policy/`](policy/README.md) | Reads an Aviary policy, merges several, folds the settings of a run, and answers whether a change is allowed |

## How to use it

Each directory is a Go module of its own, so that a user of one does not get the others. They stand
outside the `go.work` of the repository, so set `GOWORK=off` for work here.

```sh
cd go/record && GOWORK=off go doc -all .
```

## Depends on / used by

- `GO_ALONE` in the [`Makefile`](../Makefile) lists the modules. `make build-go`, `make test-go` and
  `make lint-go` go through all of them.
- [`guest/linux`](../guest/linux/README.md) uses `link`, for its pod mode.

## Rules here

- A module path is `github.com/iRavenIO/aviary/go/<name>`: the place where others fetch it from.
- A module names the Go version it needs in its own `go.mod`. It never raises the one of the product.
- A module gets its own tag, `go/<name>/vN.N.N`, because Go looks for that form.

## Tests

```sh
make test-go
```

## Not finished

- `run` drives commands only. Agents come.
