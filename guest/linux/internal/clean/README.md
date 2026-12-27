# clean

Cleans a build VM before its disk is sealed as an image, and checks an image
session for what it left behind.

## What is here

| Path | Content |
|---|---|
| `clean.go` | `Cleaner.Clean` |
| `session.go` | `Cleaner.CheckSession`, the check of an image session |
| `*_test.go` | Tests, the root grant cases among them |

## How to use it

```sh
cd guest/linux && go doc ./internal/clean
```

`Clean(ctx, projectPath)` removes what must not be in an image.

## Depends on / used by

- Uses the standard library only.
- Used by `agent`, `provision`, `run` and `cmd/aviary-guest`.

## Rules here

- `Root` stands for `/`, so a test points it at a temporary folder and never touches the real system.
- Commands run through the `Runner` interface, so tests replace them.

## Tests

```sh
cd guest/linux && go test ./internal/clean
```
