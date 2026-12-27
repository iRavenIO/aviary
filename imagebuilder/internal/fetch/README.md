# fetch

Downloads the OS image over HTTPS and accepts it only when its checks pass.

## What is here

| Path | Content |
|---|---|
| `fetch.go` | Download to a temporary file, resume, rename |
| `image.go` | The image fetch: signature, then checksum |
| `source.go` | The pinned release it downloads |
| `fetch_test.go, image_test.go` | Tests |

## How to use it

A download goes to a temporary file beside its target, resumes with a `Range` request after a cut,
is checked, and only then is renamed into place.

```sh
cd imagebuilder && go doc ./internal/fetch
```

## Depends on / used by

- Uses `internal/sums` and the Go standard library. The caller injects the dialer; the tests use
  `internal/netcheck`.
- Used by `cmd/avx-imagebuilder`.

## Rules here

- Every connection goes through an injected dialer; in the product it is the network guard.
- Nothing unchecked appears under the final name.

## Tests

```sh
cd imagebuilder && go test ./internal/fetch
```
