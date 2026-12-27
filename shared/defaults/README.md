# defaults

The built-in values of Aviary that both the Mac and a cluster need, as data.

## What is here

| File | Content |
|---|---|
| `defaults.json` | `tree`: level 1 of the configuration. `standardMemory`: the memory of the standard VM profile. `profiles`: the security profiles. `v1`: the bundled agents and what the first version changes in the tree. `protected` and `excludes`: the file lists |

The rules an agent definition names are in
[`built-in-rules/rules.json`](../../apps/Aviary/Resources/built-in-rules/README.md), and the country
table in the app's asset catalogue.

## How to use it

- Swift: the daemon, the app and `aviary` do not open this file at run time. Its text is compiled into
  them (`daemon/aviaryd/Config/Generated/DefaultsData.swift`), so it cannot be missing on a Mac. SwiftPM
  resources were not used, because `aviary` in `Contents/Helpers` would not find them. After a change run
  `AVIARY_WRITE_VECTORS=1 swift test --filter '^AviaryConfigTests\.DefaultsVectorTests/'` and build again.
- Go: [`go/defaults`](../../go/defaults/README.md) reads the file.

## Rules here

- Keys keep their order: a value's line in the built-in tree comes from it.
- `vm.profiles.standard.memory` is `computed`: the smaller of the ceiling and the share of the memory.

## Tests

`DefaultsVectorTests` fails when the compiled text differs from this file, and writes the values that
`go/defaults` must give.
