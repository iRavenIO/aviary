# Tests

Tests of loading, checking, merging and policy. They test [`Config`](../README.md).

## What is here

| Files | What they cover |
|---|---|
| `YAML*`, `Schema*`, `MeaningPassTests.swift`, `*ConfigTests.swift` | The three passes, fixtures and fuzzing |
| `Precedence*`, `ReferenceFold.swift`, `RandomLevels.swift` | The merge, checked against a second implementation |
| `Policy*` | Policy rules |
| `PolicyVectors/` | Writes and checks [`policy-vectors`](../../../../tests/fixtures/policy-vectors/README.md) (`make vectors`) |
| `LoaderTests.swift`, `ConfigStore*`, `DefaultsTests.swift`, `ProfileTests.swift` | Loading, saving, defaults |
| Other `*Tests.swift` | Agent model schema, tree and key paths, limits, old and retired keys, version gate, V1 defaults |
| `AviaryConfigTests/` | A small further test file |
| `TestSupport/` | Helper that builds trees without a parser |

## Depends on / used by

- The test target `AviaryConfigTests` in [`Package.swift`](../../../../Package.swift).

## Rules here

- Tests use temporary folders. They never use the real `~/.aviary` or data folder.
- A failing property test names its seed.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryConfigTests\.'
```

More scenarios, or one seed again: set `AVIARY_PROPERTY_ITERATIONS` (default 500) and
`AVIARY_PROPERTY_SEED`.
