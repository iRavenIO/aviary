# schemagen

`aviary-schemagen` generates code from the schemas in
[`schemas/`](../../schemas/README.md): the Swift types the programs decode into, the schema checks
of the daemon, and the Go types of an agent definition.

## What is here

| Path | Content |
|---|---|
| `main.swift` | Command line |
| `SchemaJSON.swift`, `SchemaLoader.swift`, `SchemaModel.swift` | Read the files into one model |
| `PolicyFacts.swift` | Checks the facts of each key a policy may name; a key without them is an error |
| `SwiftTypeEmitter.swift`, `SwiftNaming.swift` | Write the Swift types |
| `SwiftCheckEmitter.swift` | Writes the schema checks from the same model |
| `GoTypeEmitter.swift` | Writes the Go types of an agent definition |

## How to use it

Run from the repository root:

```sh
make schemas        # fails when a checked-in file differs from what the schemas generate
make schemas-write  # writes the checked-in files
```

The program takes `--schemas DIR`, `--types-out FILE`, `--checks-out FILE` and `--go-out FILE`.
Exit status: 0 done, 1 error, 2 wrong usage.

## Depends on / used by

- Uses Foundation only.
- Writes `shared/AviaryKit/Sources/AviaryKit/Generated/ConfigTypes.swift`,
  `daemon/aviaryd/Config/Generated/SchemaChecks.swift` and `go/agentdef/definition_gen.go`.

## Rules here

- It supports a subset of JSON Schema. Any other keyword or an unknown `x-aviary-*` annotation is
  an error, so a schema cannot hold a rule that is silently not checked.
- The output is linted like other Swift files.

## Tests

`make schemas` is the check. The generated code is tested by the `AviaryKitTests` and
`AviaryConfigTests` targets and by the Go module `go/agentdef`.
