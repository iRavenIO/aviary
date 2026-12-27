# manifest

Collects the facts the host stores in an image manifest: the installed packages and the files with
setuid or setgid bits.

## What is here

| Path | Content |
|---|---|
| `manifest.go` | `Collector`: packages and special files |
| `device_unix.go` | Device numbers, on Unix builds |
| `manifest_test.go` | Tests with a fake runner and tree |

## How to use it

```sh
cd guest/linux && go doc ./internal/manifest
```

`Collect(ctx)` returns a `Manifest`; `agent.ManifestFrom` turns it into the wire form.

## Depends on / used by

- Uses the standard library only.
- Used by `agent` and `cmd/aviary-guest`.

## Rules here

- `Root` stands for `/`, so tests use a temporary tree.
- Commands run through the `Runner` interface.

## Tests

```sh
cd guest/linux && go test ./internal/manifest
```
