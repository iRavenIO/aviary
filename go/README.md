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
| [`files/`](files/README.md) | Reads hostile archives, writes them, and writes a patch that `git apply` takes |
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

### In another project

```sh
go get github.com/iRavenIO/aviary/go/record@latest
```

Every module but `together` is for others. All are v0: a new minor version may change what a program uses. `policy`
and `record` also follow contracts that other languages keep: [the policy contract](../docs/policy-contract.md) and
[the record contract](../docs/record-contract.md).

Until the next tags only `go/record` and `go/policy` can be fetched, each as v0.1.0.

## Depends on / used by

- `GO_ALONE` in the [`Makefile`](../Makefile) lists the modules. `make build-go`, `make test-go` and
  `make lint-go` go through all of them.
- [`guest/linux`](../guest/linux/README.md) uses `link`, for its pod mode.

## Rules here

- A module path is `github.com/iRavenIO/aviary/go/<name>`: the place where others fetch it from.
- A module names the Go version it needs in its own `go.mod`. It never raises the one of the product.
- A module gets its own tag, `go/<name>/vN.N.N`, because Go looks for that form. So does `gateway/vN.N.N`, which the
  keeper needs. All of them get one version: [`scripts/go-tags.sh`](../scripts/README.md) writes it into each `go.mod`
  and prints the tags. They all name one commit and are pushed together.
- The tag of a module starts no release of the app. That needs a tag of three numbers with nothing before them.

## Tests

```sh
make test-go
scripts/test-go-tags.sh # each module in an empty project outside the repository, from a copy with tags
```

## Not finished

- `run` drives commands only. Agents come.
