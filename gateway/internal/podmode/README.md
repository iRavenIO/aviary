# podmode

How `av-netstack`, `av-proxy` and `av-injector` start in the keeper pod of a cluster run: over named
sockets, then closed in by a system call filter.

## What is here

| Path | Content |
|---|---|
| `podmode.go` | The flags, their checks, and the order of the start |
| `podmode_test.go` | Bad flags, no start without a filter, a signal during the start |

## How to use it

`--pair-dir` chooses this mode. The users of the peers go with it:

```sh
av-proxy --pair-dir /pairs --keeper-uid 10000 --netstack-uid 10001 --injector-uid 10003 \
  --rules /rules --run-id <run>
```

| Helper | Users it must be told |
|---|---|
| `av-netstack` | `--keeper-uid`, `--proxy-uid` |
| `av-proxy` | `--keeper-uid`, `--netstack-uid`, `--injector-uid` |
| `av-injector` | `--keeper-uid`, `--proxy-uid`, and `--line-uid` in a run with a line |

## Depends on / used by

- Uses [pairsock](../pairsock/README.md) and [confine](../confine/README.md).
- Used by `av-netstack`, `av-proxy`, `av-injector` and `av-line` in [cmd](../../cmd/README.md).

## Rules here

- The filter is on before the helper reads its first byte from any socket.
- Without a filter the helper does not start, so this mode never starts on a Mac.
- `--pair-dir` and inherited descriptors do not mix. Each part has a user of its own, never root.
- A helper waits two minutes for the other parts, then ends with status 1.

## Tests

```sh
cd gateway && go test ./internal/podmode
```

Not finished: the three helpers have not run together in this mode.
