# helpers

Small programs that the daemon starts to do one job in a process of its own, under a sandbox
profile, because their input is written by the agent and is not trusted.

## What is here

| Path | Content |
|---|---|
| [`av-diff/`](av-diff/README.md) | Compares two folder trees and makes line diffs |

The other helpers of the app live elsewhere: the network ones in [`gateway/`](../gateway) and the
image builder in [`imagebuilder/`](../imagebuilder/README.md).

## How to use it

```sh
cd helpers/av-diff && go test ./...
```

## Depends on / used by

- `av-diff` is a Go module of its own. `make build-go` builds it into `.build/go/`.
- [`project.yml`](../project.yml) copies it into `Contents/Helpers` of the app and signs it.
- The daemon's [`Changes`](../daemon/aviaryd/Changes/README.md) module runs it.

## Rules here

- A helper runs only under its profile in [`sandbox/`](../sandbox/README.md).
