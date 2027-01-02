# runapi

The core's part of the run API ([`api/run/v1`](../../../api/run/v1/README.md)): what a client asks about the log and the result of
a run, while it lives and after its object is gone.

| File | Content |
|---|---|
| `api.go` | Who asks, for which run, with which role; the table of calls; the one form of an error |
| `log.go` | `events`, `events/follow`, `verify`, `export`, `remove`, and the run itself |
| `results.go` | `result/remove`: the creator of a run removes its results, and the records stay |
| `files.go` | `blobs`, `result` and the parts of a result |

## How to use it

```go
api := &runapi.API{Core: c, Directory: directory, Log: log} // directory is a cluster.Directory
server := runapi.NewServer(api, prover, nil)                // prover as for keepers
err := server.ServeTLS(listener, "", "")
```

A client connects with [`session.Client`](../session/README.md) and its own key. The paths have no version in front, for example
`GET /runs/run_01HZ0000000000000000000000/events?after=200`.

## Rules here

- **Who asks is the key of the connection.** The core looks the key up with each request and takes no name from a header, a path
  or a body. A stream and a long download look again every 15 seconds and end when the access is over.
- **A run that the caller may not see is `run_not_found`**, with the same text as for one that never was. `run_removed` is only
  for who could read it before.
- After the object of a run is gone, its creator and the readers of the place can read it. The role `delete` allows
  `remove` and nothing else.
- **The access is looked at once more right before the step that counts:** the removal, and the answer of a check or an export that
  waited for its turn.
- An answer that breaks off closes the connection, so a part never looks like the whole.
- A client that takes nothing for 60 seconds is cut off. At most 16 follow one run, and 256 all runs together. One
  person has at most 64 of these places and 2 checks and exports at one time, with however many keys.
- The result comes from the machine. The run, `from_machine`, the sizes and the digests are the core's own word, and
  `complete` is false until the run has ended.

`GET /runs/{id}/export` is the sealed log that `aviary-run verify` checks. A test in
[`aviary-core`](../cmd/aviary-core/README.md) lets [`go/client`](../../client/README.md) take it and check it.

## What the keeper answers

The calls in `toKeeper` (`api.go`): the sealing key, secrets, the terminal, execs, files, settings, controls and access requests,
stop, extend, and the inputs `prompt` and `environment`. They need the living machine. `live.go` checks the access, opens a proven session to
the keeper that the operator has named, and hands the call on with the name of the caller; [`SPEC.md`](../SPEC.md), section 9, has
the form. It looks at the access every 15 seconds and cuts the call when it is over or another keeper took over. Nothing
of what passes is stored or logged. `API.Dial` makes the connection; without it these calls are `not_offered`.

A stop of a run that is over is answered with the run. `GET /runs`, `POST /runs` and `GET /place` go to the API of Kubernetes: see [`front`](../front/README.md).

## The files of a run that waits

`PUT /runs/{id}/inputs/files` (`input.go`) takes an archive in parts of at most 8 MiB. Its size and digest are those of `files` in
`run.json`, which the operator writes from the request. `core.Upload` stores it encrypted, and the keeper fetches it over
[`intake`](../intake/README.md). It goes when the keeper has confirmed it or the run ends.

## Files of a result

The keeper sends them with `PutFile` and the kind `result`: `result.json` in the form `Result` of the contract, and the parts
`patch`, `changes` and `outputs`. `result.json` comes last, since it says that there is a result.
A checkpoint has the name `checkpoint/` and its time. It is the part `changes` of an ended run that has no other one, and
the answer says so ([ADR 0023](../../../docs/adr/0023-checkpoints-of-a-cluster-run.md)).
After the days of the place (`aviary-core --result-days`) they go, and the calls answer `content_expired`.

## Tests

```sh
cd go/core && GOWORK=off go test ./runapi/
```

## Not finished

- A stream that the core cuts ends without the frame `error` of `streams.md`: the core does not read the frames.

- `GET /runs/{id}` needs the description that the operator writes into `run.json` as `run`. Without it the call is
  `not_offered`.
