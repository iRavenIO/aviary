# policy

The network policy engine. It decides whether one request may go out. `av-proxy` runs it on every
request and `av-injector` runs it again before it connects.

## What is here

| Path | Content |
|---|---|
| `policy.go` | `Policy`, `Rule`, `Decide`, reserved names and rule ids |
| `host.go`, `path.go`, `addr.go` | Canonical hosts, canonical paths and direct addresses |
| `*_test.go` | Unit, property and fuzz tests, grouped by topic |

## How to use it

```sh
cd gateway && go doc ./internal/policy
```

`Decide(policy, request)` is the one entry point.

## Depends on / used by

- Uses `internal/netcheck`.
- Used by `proxy`, `inject`, `httpcanon`, `wire`, `dnsgate`, `netstack/handoff`, `regcache` and
  `cmd/av-netstack`.

## Rules here

- `Decide` is pure: no I/O, no clock, no state. It fails closed.
- It does not resolve names and does not know the Mac's own addresses; the injector checks the real
  address before it connects.
- An encoded slash in a path is judged in both readings.
- Rules come from the run's policy ([ADR 0011](../../../docs/adr/0011-policy-document.md)).

## Tests

```sh
cd gateway && go test ./internal/policy
```

Fuzz one target:

```sh
cd gateway && go test ./internal/policy -run '^$' -fuzz '^FuzzDecide$' -fuzztime 30s
```
