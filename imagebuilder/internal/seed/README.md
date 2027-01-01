# seed

Renders the cloud-init NoCloud seed of a base image build and writes it as an ISO file.

## What is here

| Path | Content |
|---|---|
| `render.go` | Renders the templates |
| `iso.go` | Writes and reads the ISO |
| `pins.go` | Pinned downloads: Node.js, Claude Code, Codex with its `codex-code-mode-host`, and the browser |
| `pinsfile.go` | The pins as the bytes of `templates/pins.json` |
| `*_test.go` | Tests of the rendered seed, the ISO, the pins, sudo, the containers and the browser user agent |

## How to use it

The templates come from [`imagebuilder/templates`](../../templates/README.md); the render reads
them from the file system it is given, so the program and the tests use the same files.

```sh
cd imagebuilder && go doc ./internal/seed
```

## Depends on / used by

- Uses `iso9660`.
- Used by `cmd/avx-imagebuilder`.

## Rules here

- A pinned download changes only by a commit.
- `make update-pins` finds the newest versions, checks them and writes them here and in the agent
  definitions; `make check-pins` only compares, and `make release` refuses old ones; on GitHub the release
  workflow checks before it asks for a Mac. Build an image and test it before the commit.
- After a change of `pins.go` by hand run `go test ./internal/seed -update`: it writes
  [`templates/pins.json`](../../templates/README.md), and a test fails until it is done. The daemon
  puts that file into the image key, so a new checksum alone marks an installed image as out of
  date. The pins of one agent do not touch the images of the other.
- Every install script downloads with the template `download`: a broken transfer is tried again up
  to 4 times within 25 minutes. A final HTTP error and a wrong SHA-256 are not.
- Every value a template asks for is required.

## Tests

```sh
cd imagebuilder && go test ./internal/seed
```

Fuzz one target:

```sh
cd imagebuilder && go test ./internal/seed -run '^$' -fuzz '^FuzzReadISO$' -fuzztime 30s
```
