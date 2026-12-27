# daemon

The background program of Aviary on the Mac. It does the work that the app and the `aviary` command ask
for: it builds images, runs virtual machines and keeps the records of each run.

## What is here

| Path | Content |
|---|---|
| [`aviaryd/`](aviaryd/README.md) | The daemon and the libraries it is built from |
| `README.md` | This page |

## How to use it

Start at [`aviaryd/README.md`](aviaryd/README.md). It explains the path of a run and lists every module.

```sh
swift build --product aviaryd     # from the repository root
```

## Depends on / used by

- The Swift targets are declared in [`Package.swift`](../Package.swift).
- Uses `shared/AviaryKit` for the shared types and the XPC protocol.
- The app and the `aviary` command talk to the daemon. The command also links some of its libraries.

## Rules here

- No test and no trial run may read or change the real `~/.aviary` or the real data folder.
  The daemon README says how to use another root.

## Tests

Each module has its own test target. See [`aviaryd/README.md`](aviaryd/README.md).

```sh
swift test --filter '^AviarydTests\.'   # the daemon target itself
```
