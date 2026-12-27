# hidden

Finds and shows hidden characters in file content and names that the agent wrote: bidirectional
controls, control characters and zero-width characters.

## What is here

| Path | Content |
|---|---|
| `hidden.go` | The character sets, and a form that makes them visible |
| `hidden_test.go` | Unit and fuzz tests |

## How to use it

A change that holds such a character is marked, so the person sees it in review.

```sh
cd helpers/av-diff && go doc ./internal/hidden
```

## Depends on / used by

- Used by `cmd/av-diff`, and by the tests of `internal/tree`.

## Rules here

- In text, tab, line feed, carriage return and a byte order mark at the start are allowed.
- In a name, nothing hidden is allowed.

## Tests

```sh
cd helpers/av-diff && go test ./internal/hidden
```

Fuzz one target:

```sh
cd helpers/av-diff && go test ./internal/hidden -run '^$' -fuzz '^FuzzDisplay$' -fuzztime 30s
```
