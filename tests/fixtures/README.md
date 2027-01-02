# fixtures

Test data shared by the Swift and Go tests and by the integration runner.

## What is here

| Path | What it is | What makes it |
|---|---|---|
| [`agent-files/`](agent-files/README.md) | The files of root that come with an agent | `make vectors-write` |
| [`agent-form/`](agent-form/README.md) | What a run's VM is told of each agent | By hand; a Swift test compares it |
| [`agent-start/`](agent-start/README.md) | The arguments, variables and files of a run of each agent | `make vectors-write` |
| [`hostile-agent/`](hostile-agent/README.md) | A project that wants more for its agent than the rules allow | By hand |
| [`start-plan/`](start-plan/README.md) | The inputs and results of the start plan, one function | `make vectors-write` |
| `config/examples/` | Example configuration files of each kind | Kept in git; no generator |
| `config/key-reference-13.4.txt` | Every configuration key with its levels | Written by hand |
| `config/loader/` | Loader cases, each with its `.expected` output | Kept in git; no generator |
| `config/schema/`, `config/meaning/`, `config/yaml/` | Cases of the schema, meaning and YAML checks | Kept in git; no generator |
| `config/mcp-allow/`, `config/version-gate/` | Accepted and refused cases | Kept in git; no generator |
| [`defaults-vectors/`](defaults-vectors/README.md) | What the Swift code reads from the built-in values, for `go/defaults` | `make vectors-write` |
| [`event-vectors/`](event-vectors/README.md) | Frames of the gateway helpers and the event rows they make, for `go/events` | `cases.json` by hand, `rows.json` by `make vectors-write` |
| `db/tables-13.10.txt` | The database tables and columns | Generated from `Migration0001.swift`, then reviewed |
| `gateway/` | Block ranges, a context event, a start message | Kept in git; no generator |
| `images/` | Project files, manifests, key document, probe service, `smoke-user-data`, a Rosetta test program | Kept in git; no generator |
| `mcp/` | Claude Code and Codex MCP files | Kept in git; no generator |
| [`policy-vectors/`](policy-vectors/README.md) | Policies, folds, locks and questions to the gate with their answers | `make vectors-write` |
| [`record-vectors-go/`](record-vectors-go/README.md) | The same for logs that only the Go code writes: of a service, and with a runtime | `make vectors-write` |
| [`record-vectors/`](record-vectors/README.md) | Logs, seals and export files with the answer a verifier must give | `make vectors-write` |
| [`remote-vectors/`](remote-vectors/README.md) | Frames between the daemon and `av-remote` | `go test -write`, see its README |
| [`terminal-filter/`](terminal-filter/README.md) | What of a program's output may reach a terminal, for the filter of the Mac and the one of `go/client` | By hand |
| `vsock/` | Frames between host and guest: `.hex` bytes and `.json` cases | By hand and by the scripts in `vsock/tools/` |

The scripts in `vsock/tools/` each ran once and are kept as the record of how the files were made.
New cases are added by hand or by a new script.

## How to use it

Tests read the files by path. For example the guest and the Mac sides read the same `vsock` cases,
so both agree on the wire format.

```sh
swift test --filter '^AviaryKitTests\.'
```

## Depends on / used by

- `shared/AviaryKit` tests, the tests of the `aviary` command (`record-vectors/`), the daemon's `Config`, `Storage`, `Images`, `Runs`, `Gateway` and
  `Daemon` tests, `AviaryTestSupport` and the integration runner.
- The Go tests of `gateway/internal/wire` and `guest/linux/internal/proto`.

## Rules here

- No real secret and no real person's data in a fixture.
- `defaults-vectors/` and `event-vectors/rows.json` are generated: never edit them by hand.
- `agent-start/`, `start-plan/`, `record-vectors/`, `record-vectors-go/` and `policy-vectors/` are generated: never edit them by hand. The keys in
  `record-vectors/` are test keys.
- Changing a `vsock` case changes the protocol both sides must follow.
