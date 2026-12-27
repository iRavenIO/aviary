# Config

Reads the YAML configuration of Aviary, checks it, merges its levels with the policy and returns the
frozen
settings of a run. It is the library `AviaryConfig`.

## What is here

| Files | Job |
|---|---|
| [`Loader/`](Loader/README.md) | Entry point: read files, check, resolve a run |
| [`YAML/`](YAML/README.md), `SchemaPass.swift`, [`Meaning/`](Meaning/README.md) | The three checking passes |
| [`Document/`](Document/README.md) | A parsed file with line and column of each value |
| [`Precedence/`](Precedence/README.md), [`Effective/`](Effective/README.md) | Merge the levels and freeze the result |
| [`Defaults/`](Defaults/README.md) | Built-in values and profiles |
| [`Policy/`](Policy/README.md) | What an organisation forces or limits |
| [`Store/`](Store/README.md) | Read and save a file safely |
| [`Server/`](Server/README.md) | Which server is in force, and a required sign-in |
| `Generated/` | Checks made from the schemas, and the text of `shared/defaults`; do not edit |
| [`Tests/`](Tests/README.md) | Tests |

## How to use it

The entry point is `ConfigLoader` in `Loader/Loader.swift`; the daemon builds it with the home folder,
the
configuration root, a file system and the memory of the Mac:

```swift
let loader = ConfigLoader(
    homeDirectory: environment.homeDirectory, root: root,
    fileSystem: LocalConfigFileSystem(), physicalMemory: environment.physicalMemory,
    // ...
)
```

## Depends on / used by

- Uses `AviaryKit` and Yams.
- Used by `AviaryImages`, `AviaryWorkspace`, `AviaryRuns`, the daemon, the `aviary` command and the
  integration runner.

## Rules here

- Code reads configuration only from the effective configuration of a run.
- The schemas are in `schemas/`. After a change run `make schemas-write`; `make schemas` checks.
- Policy: [ADR 0011](../../../docs/adr/0011-policy-document.md) and [the policy
  guide](../../../docs/policy.md).

## Tests

From the repository root:

```sh
swift test --filter '^AviaryConfigTests\.'
```
