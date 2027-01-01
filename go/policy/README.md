# policy

A Go library that reads an Aviary policy and says what it means for a run. A policy limits what a run
may do. The rules are in [the policy contract](../../docs/policy-contract.md), and for several policies
in [ADR 0014](../../docs/adr/0014-policy-merge.md). The Mac's daemon does the same work in Swift. This
library shares no code with it, and both give the same answers to the same
[vectors](../../tests/fixtures/policy-vectors/README.md).

**A policy that could not be read is never "no policy".** `Read` then gives an error and a nil policy, and
a nil policy closes everything. Only `NoPolicy()` stands for a place without one.

## What is here

| File | Content | Source |
|---|---|---|
| `doc.go` | The package comment | |
| `document.go` | `Read`, `ReadSettings`, `Policy`: the three steps of a file and its warnings | Contract 1, 2 |
| `values.go`, `network.go` | The values this version refuses, and what a profile sets | 2 |
| `yaml.go`, `yaml_inline.go` | The strict reader of YAML 1.2 and JSON | 2 |
| `value.go`, `path.go`, `fault.go` | `Value`, `Path`, `Fault`, `InvalidError` | 1 |
| `text.go`, `unicode_gen.go` | When two spellings are one text | 1, 3 |
| `limit.go`, `pattern.go` | `Limit`, `Matches` | 3 |
| `fold.go` | `Fold`: the settings of a run from the levels and the policy, and the arguments refused | 4 |
| `lock.go` | `Policy.Lock`: what the policy says about one key | 5 |
| `gate.go` | `MaySet`, `MayWrite`, `MayAddRule` and the other questions of a living run | 6 |
| `keys.go`, `schema.go`, `schema_gen.go` | `Keys`: the key table; the check of a value against the schemas | 7 |
| `order.go` | `Key.Stricter`: the stricter one of two values | 7 |
| `merge.go` | `MergeLayers`, `MergeOptions`, `ConflictError` | ADR 0014, 0020 |
| `table.go` | `NewTable`, `Table.Read`: documents of another kind, with keys of another product | ADR 0021 |
| `vectors_test.go`, `gate_test.go`, `merge_test.go` | Every vector with its whole answer | 8 |
| `table_test.go`, `example_test.go` | A second kind of document, and tables that are refused | ADR 0021 |
| `strict_test.go`, `yaml_test.go` | Attacks, silent places, the cost of large files, the fuzz test | |
| `schema_test.go` | Makes `schema_gen.go` from `schemas/`, and fails when they differ | |
| `make_unicode.py` | Makes `unicode_gen.go` | |

## How to use it

```go
p, err := policy.Read(file)
if err != nil {
	return err // no new run starts; the error names each key, its value and what is allowed
}
all, err := policy.MergeLayers(
	policy.Layer{Source: "cluster", Policy: p},
	policy.Layer{Source: "mac", Policy: sent, Sent: true}, // a client sent it
)
if err != nil {
	return err // the policies cannot hold together; the error names the key and both sources
}
run, err := policy.Fold(all, policy.Input{Levels: levels})
if err != nil {
	return err
}
if faults := run.Unusable(); len(faults) > 0 {
	return fmt.Errorf("the run cannot start: %v", faults)
}
// run.Tree has the settings. For a change while the run lives:
if err := all.MaySet(policy.KeyPath("run", "network", "mode"), value); err != nil {
	return err
}
```

After a change of a living run fold again and use only the outcome: the gate judges the key that is
set, and not what a profile then sets.

Another product reads documents of its own kind: `ExampleNewTable` in `example_test.go` shows a table, two documents and their merge.

## Depends on / used by

- The standard library only. It does not use `go/record`: a policy is YAML, the order of its members
  counts.
- The keeper of a cluster run uses it ([`go/keeper`](../keeper/README.md)).

## Rules here

- Where the contract is silent, the reading that opens nothing holds. A comment says so.
- A file that readers of YAML could take in two ways is refused: tabs as indentation, line ends of YAML
  1.1, `?x` in brackets, keys over two lines, numbers beyond 2^53.
- Never edit `schema_gen.go` or `unicode_gen.go`. After a change of a schema:
  `GOWORK=off go test -run TestSchemaIsMadeFromSchemas -update .`
- A word in a schema that the generator does not know fails its test. Teach it the word.
- No global state that changes, no panic, and no cost that grows with the square of a file.

## Tests

```sh
cd go/policy
GOWORK=off go test -race .
GOWORK=off go test -run '^$' -fuzz FuzzRead -fuzztime 60s .
```

The comparison of the Unicode table needs `python3` with the same edition of Unicode, and is skipped
without one.

## Not finished

- Where a policy file lies and who may own it are rules of the place, and not here. So is following links
  before `MayWriteFile`.
