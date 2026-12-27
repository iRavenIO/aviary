# regcache

The body of `av-registry`: a folder on the Mac that answers the read side of the OCI distribution API
and fetches a missing manifest or blob from Docker Hub.

## What is here

| Path | Content |
|---|---|
| `handler.go` | The HTTP handler and path parsing |
| `cache.go`, `disk.go` | The store and free space |
| `upstream.go` | Docker Hub requests and token challenge |
| `names.go` | Grammar of names, tags and digests |
| `*_test.go` | Unit and fuzz tests |

## How to use it

```sh
cd gateway && go doc ./internal/regcache
```

`OpenStore(root)` opens the cache; `NewServer` makes the handler.

## Depends on / used by

- Uses `internal/policy`.
- Used by `cmd/av-registry`.

## Rules here

- A name, tag or digest is checked against its grammar before any path is built from it.
- A blob or manifest is stored only after its SHA-256 matched the digest.
- The upstream is fixed to Docker Hub with anonymous tokens; only tests change it.

## Tests

```sh
cd gateway && go test ./internal/regcache
```

Fuzz one target:

```sh
cd gateway && go test ./internal/regcache -run '^$' -fuzz '^FuzzParse$' -fuzztime 30s
```
