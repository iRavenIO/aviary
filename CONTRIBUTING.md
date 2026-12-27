# Contributing to Aviary

## What you need

A Mac with Apple silicon and macOS 26 or later, Xcode 27.3, Go 1.27, `xcodegen`, `golangci-lint` 2.13 and Python 3.
The `Makefile` looks for Go in `/opt/homebrew/bin/go`; set `GO=go` if yours is elsewhere.

## Build and test

```sh
make build-go       # the Go programs, in .build/go
swift build         # the Swift packages
make app            # the app, signed for your Mac only
make test           # Go, build files, Swift and app tests; boots no virtual machine
make lint           # format, linters, READMEs and the command reference
make schemas        # the generated configuration types
make vectors        # the records that Swift and Go must write alike
```

To try one part, run its tests only:

```sh
swift test --filter '^AviaryRunsTests\.'
cd gateway && go test ./internal/fold
```

Tests that boot virtual machines need `AVIARY_ALLOW_VM=1`; see [tests/README.md](tests/README.md). A test never reads or
changes your own `~/.aviary` or `~/Library/Application Support/Aviary`.

## What a change needs

- An issue first, for anything larger than a fix.
- Tests for what changed. `make test`, `make lint`, `make schemas` and `make vectors` pass.
- A `README.md` of a folder changes in the same commit as the code it describes.
- A line in `CHANGELOG.md` when a person who uses Aviary would notice the change.
- A change to what a run may reach or read says so in the pull request. It gets a closer review.

Report a security fault as [SECURITY.md](SECURITY.md) says, not in an issue.

## Licence

Aviary is under the [Apache License 2.0](LICENSE). What you send is under that licence too.
