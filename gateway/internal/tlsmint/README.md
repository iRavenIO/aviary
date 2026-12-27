# tlsmint

Mints leaf certificates from the run CA, one per host name, and gives `av-proxy` the server side
TLS settings.

## What is here

| Path | Content |
|---|---|
| `tlsmint.go` | `Minter`: the leaf cache and `ServerConfig` |
| `hostname.go` | Canonical form of a host name |
| `tlsmint_test.go` | Tests |

## How to use it

```sh
cd gateway && go doc ./internal/tlsmint
```

`New(ca)` gives a `Minter`; `ServerConfig(name)` is the TLS setting for one guest connection.

## Depends on / used by

- Uses `internal/ca`.
- Used by `internal/proxy` and `internal/sniff`.

## Rules here

- The handshake fails unless the client sends a server name equal to the name the stack handed out.
- TLS 1.2 is the minimum. Session tickets are off, so every handshake passes the name check.

## Tests

```sh
cd gateway && go test ./internal/tlsmint
```
