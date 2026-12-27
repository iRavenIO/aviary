# keys

The public keys that the image builder trusts. They are compiled into the program, so no key server
is asked at run time.

## What is here

| Path | Content |
|---|---|
| `keys.go` | `UbuntuCloudImages` (the key) and `UbuntuCloudImagesFingerprint` |
| `ubuntu-cloud-images.asc` | The armoured public key that signs Ubuntu's cloud image checksums |

## How to use it

```sh
cd imagebuilder && go doc ./keys
```

## Depends on / used by

- Used by `internal/verify`.

## Rules here

- The fingerprint in `keys.go` is the one recorded in
  [ADR 0008](../../docs/adr/0008-openpgp-library.md). A new key changes both.
- Only public keys belong here.

## Tests

The key is exercised by the tests of the package that uses it:

```sh
cd imagebuilder && go test ./internal/verify
```
