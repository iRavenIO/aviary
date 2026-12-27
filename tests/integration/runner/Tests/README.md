# Tests

The checks of the integration runner as Swift tests, so they run with the other tests. None boots
a VM.

## What is here

| Path | Content |
|---|---|
| `SelfTestTests.swift` | The runner's self test |
| `HelperListTests.swift` | The runner copies every helper that `project.yml` bundles into the app; the stand-in model stays out of the bundle |

## How to use it

```sh
swift test --filter '^AviaryIntegrationRunnerTests\.'
```

The same self test runs from the command line with `swift run aviary-integration --self-test`.

## Depends on / used by

- Target `AviaryIntegrationRunnerTests` in [`Package.swift`](../../../../Package.swift), which uses
  `aviary-integration`.

## Rules here

- These tests never set `AVIARY_ALLOW_VM` and never start a VM.
- They do not touch the real Aviary folders.

## Tests

The command above.
