# Server

Which server is in force and whether a sign-in is required
([the server](../../../../docs/server.md), [ADR 0015](../../../../docs/adr/0015-policy-from-the-server.md)).

## What is here

| File | Job |
|---|---|
| `ServerSetting.swift` | Reads `managed.yaml` and the Global file; says why nothing new may start |

`ConfigLoader.load()` puts the result in the snapshot, and `RunConfigResolver.resolve` refuses a new
run or build when a required sign-in is missing.

## Rules here

- The default address is written here and nowhere else; a test searches the sources.
- Only the daemon and the `aviary` command name the real path of `managed.yaml`. Tests pass their own.
- The file counts only with the same owner and mode checks as the system policy.

## Tests

```sh
swift test --filter '^AviaryConfigTests\.ServerSettingTests'
```
