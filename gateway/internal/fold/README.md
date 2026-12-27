# fold

Replaces the finished turns of a model request with one digest message, to keep the context small.

## What is here

| Path | Content |
|---|---|
| `fold.go` | `Scan`, `Boundaries`, `Apply` |
| `digest.go` | The digest, by rules or from the model's own summary |
| `*_test.go` | Unit, fuzz and benchmark tests |

## How to use it

```sh
cd gateway && go doc ./internal/fold
```

`Scan(body)` finds the layout, `Boundaries` the turn starts where it may cut, `Apply` returns the new body.

## Depends on / used by

- Uses `internal/anthropic` and `internal/streamread`.
- Used by `internal/proxy`.

## Rules here

- Pure: no state. The body is untrusted; on any doubt it answers false and the original is sent.
- A text in a user message that also holds tool results stays in its turn's request, marked as said
  later; reminders are left out.
- Exactly one byte range is replaced; every other byte stays.

## Tests

```sh
cd gateway && go test ./internal/fold
```

Fuzz one target:

```sh
cd gateway && go test ./internal/fold -run '^$' -fuzz '^FuzzFold$' -fuzztime 30s
```

## Not finished

- The fold is not yet seen in a real run. It is off unless a
  person turns it on.
