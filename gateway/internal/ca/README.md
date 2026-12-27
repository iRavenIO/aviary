# ca

Makes and loads the run CA: the certificate authority that signs the certificates the guest sees
while `av-proxy` ends TLS. Each run has its own.

## What is here

| Path | Content |
|---|---|
| `ca.go` | The `CA` type, its key types, `New` and `Load` |
| `ca_test.go` | Tests |

## How to use it

```sh
cd gateway && go doc ./internal/ca
```

`New(runID, now, nil)` makes the CA of one run; `av-proxy` calls it when it starts.

## Depends on / used by

- Uses the Go standard library only.
- Used by `internal/proxy` and `internal/tlsmint`.

## Rules here

- The key types never print their value: `fmt`, `slog` and errors show a fixed redaction text.
- The key stays in the memory of `av-proxy` and is never written to disk.

## Tests

```sh
cd gateway && go test ./internal/ca
```
