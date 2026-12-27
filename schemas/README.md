# schemas

The JSON Schemas of Aviary's configuration files. They are the source: the Swift types and the
schema checks of the daemon are generated from them.

## What is here

| Path | Describes |
|---|---|
| `config-global-v1.schema.json` | The global configuration |
| `config-project-v1.schema.json` | A project's configuration |
| `config-agent-v1.schema.json` | A person's settings for one agent |
| `config-baseimage-v1.schema.json` | A base image definition |
| `config-policy-v1.schema.json` | A policy document |
| `agent-definition-v1.schema.json` | An agent definition of the app: how the agent is installed, started and signed in |
| `rule.schema.json` | One network rule |
| `defs-v1.schema.json` | Definitions the others share: sizes, host and path patterns, the `run` section |

## How to use it

Run from the repository root:

```sh
make schemas        # generate into .build/schemagen and compare with the checked-in files
make schemas-write  # overwrite the checked-in files after a schema change
```

## Depends on / used by

- [`tools/schemagen`](../tools/schemagen/README.md) reads this folder and writes
  `shared/AviaryKit/Sources/AviaryKit/Generated/ConfigTypes.swift`,
  `daemon/aviaryd/Config/Generated/SchemaChecks.swift` and `go/agentdef/definition_gen.go`.
- Tests of the `Config` module read the schemas.

## Rules here

- Objects refuse unknown keys (`additionalProperties: false`).
- Defaults go in `default`, fix hints in `x-aviary-hint`, the levels where a key may be set in
  `x-aviary-levels`.
- A key with `"x-aviary-policy": "policy"` needs `x-aviary-applies`, `x-aviary-part`,
  `x-aviary-order` and `x-aviary-order-why`. The order is a security statement: read
  [the policy contract](../docs/policy-contract.md), section 7, before you write one, and run
  `make vectors-write` after `make schemas-write`.
- Use only the keywords the generator supports. It refuses the others.
- Never edit the generated files by hand.
- Policy documents: [ADR 0011](../docs/adr/0011-policy-document.md).

## Tests

```sh
make schemas
swift test --filter '^AviaryConfigTests\.'
```
