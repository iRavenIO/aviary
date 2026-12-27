# e2e

A place kept for end to end tests. It holds no test today, only an empty placeholder file.

## What is here

| Path | Content |
|---|---|
| `.gitkeep` | Keeps the folder in git |

## How to use it

There is nothing to run here. The tests that drive the built `aviary` command and daemon through a
real VM are the `run-*` scenarios of the
[integration runner](../integration/runner/README.md):

```sh
AVIARY_ALLOW_VM=1 make test-integration SCENARIO=run-version
```

Build `aviary` and `aviaryd` first (`swift build --product aviary --product aviaryd`).

## Depends on / used by

- No target in [`Package.swift`](../../Package.swift) points here.

## Rules here

- The rules of [`tests/`](../README.md) apply to anything added here.

## Not finished

- There are no end to end tests in this folder.
