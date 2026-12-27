# Tests

The tests of the `aviary` command.

## What is here

| Folder | Content |
|---|---|
| `AviaryCLITests/` | Arguments, output text and terminal handling of the commands |
| `AviaryCLITests/RecordVectors/` | The generator and the check of the [vectors of the log](../../../tests/fixtures/record-vectors/README.md). They stand here because only this target reaches the store, the verifier and the export file together |

In `RecordVectors/`, `VectorWorld.swift` has the fixed ids and times and builds a log,
`VectorKeys.swift` the test keys and the kept signatures, `VectorFormat.swift` the form of a case. The
other `Vector*.swift` files hold the vectors with their expected answers, and
`RecordVectorTests.swift` the check.

## How to use it

```sh
swift test --filter '^AviaryCLITests\.'
make vectors        # only the vectors of the log and the policy, in Swift and in Go
```

## Depends on / used by

The test target of [the command](../README.md) ([`Package.swift`](../../../Package.swift)). It uses
shared test code from [`tests/support`](../../../tests/support/README.md).

## Rules here

No test reads or changes the real `~/.aviary` or `~/Library/Application Support/Aviary`.

An expected answer of a vector is written by hand from the record contract, never copied from what the
code answered.
