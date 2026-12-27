# Access

The book of access requests of the running runs: what the agent asked for and what the person answered.
Part of [`Runs`](../README.md).

## What is here

| File | Job |
|---|---|
| `AccessRequests.swift` | The open requests and the rules to judge them |
| `ProjectAllowedPaths.swift` | Protected paths the person allowed for a whole project, kept in a small JSON file |

## Depends on / used by

- Uses `AviaryKit`, `AviaryTelemetry`, `AviaryWorkspace`.
- Used by `RunCoordinator` and the daemon service.

## Rules here

- A request comes from the VM and is untrusted.
- Only the person grants access.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryRunsTests\.'
```
