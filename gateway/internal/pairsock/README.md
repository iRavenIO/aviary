# pairsock

Connects the parts of a cluster run's keeper pod over named Unix sockets. Containers do not inherit
descriptors from each other, so each pair of parts that may talk has a folder of its own.

## What is here

| Path | Content |
|---|---|
| `pairsock.go` | The table of pairs, `Open`, and the checks of folder, socket and peer |
| `peer_linux.go`, `peer_darwin.go` | Which user the kernel names at the other end |
| `pairsock_test.go` | One peer talks; every refusal |

| Folder below the base | Listens | Connects | Sockets in `sock/` |
|---|---|---|---|
| `keeper-netstack` | keeper | netstack | `control`, `records`, `frames` |
| `keeper-proxy` | keeper | proxy | `control`, `records` |
| `keeper-injector` | keeper | injector | `control`, `records` |
| `netstack-proxy` | proxy | netstack | `streams` |
| `keeper-line` | keeper | line | `control`, `records`, `streams` |
| `proxy-injector` | injector | proxy | `streams` |
| `injector-line` | injector | line | `streams`, only in a run with a line |

## How to use it

```sh
cd gateway && go doc ./internal/pairsock
```

Each folder is a volume mounted into its two containers and no other. `Open` waits for all peers of a
part; `Take` gives out one connection.

## Depends on / used by

- Uses `golang.org/x/sys/unix`.
- Used by [podmode](../podmode/README.md). The keeper uses it with
  `Self: Keeper`.

## Rules here

- The mounted folder belongs to root or to the listening part. The listening part makes `sock` in it:
  mode 0700 until every socket is there, then 0711. A socket has mode 0666, because no group is common
  to just two containers. The mount and the check of the peer's user keep others out.
- Refused: a wrong owner, a link, a wrong mode or kind of file, a `sock` that was there before, a
  second peer, a peer of another user, and a base that holds the folder of two other parts.
- A socket takes one connection and is then removed. Nothing left by an earlier start is reused, so a
  part that starts twice in one pod ends.
- `frames` keeps message boundaries (`SOCK_SEQPACKET`). macOS does not have it.

## Tests

```sh
cd gateway && go test ./internal/pairsock
```

Not tested yet: `frames`, and two real users. Both need Linux.
