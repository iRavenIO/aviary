# policy-vectors

Policies with a known answer. The Swift code writes them, and every program that reads an Aviary
policy must give the same answers, in any language. The rules are in
[the policy contract](../../../docs/policy-contract.md).

## What is here

| File | Holds | Contract |
|---|---|---|
| `documents.json` | 139 files: valid ones with what they say and the keys to warn at, others with the step that refuses them and the keys. Hostile ones too: repeated names, wrong types, unknown keys, sizes, depth, text that is not UTF-8 | 2 |
| `patterns.json` | 28 patterns with an entry, and whether it matches | 3 |
| `fold.json` | 42 folds, with every level, limits, lists and values of the wrong type | 4 |
| `locks.json` | 12 keys, and what a policy says about them | 5 |
| `gate.json` | 61 questions to the gate, allowed and refused | 6 |
| `places.json` | 4 policies, and the forced keys that mean nothing in a place | 7 |
| `keys.json` | The 109 keys with a class: 76 a policy may name, with their facts, and 33 it may not | 7 |
| `orders.json` | 73 pairs of values with the stricter one, and what 41 keys mean when nothing is written. Written by hand | 7 |
| [`merge/`](merge/README.md) | Several policies for one run. Written by hand from ADR 0014 and read by the Go module alone | |

## A case

Each file but `keys.json` has a list `cases`. `name` and `what` say what the case is. `answer` is what
must come out, and the other members are what goes in.

| File | Goes in | Comes out |
|---|---|---|
| `documents.json` | `text`, or `base64` for bytes that are no text and for a file with a byte order mark. `fill_to`: the file goes on with `#` up to that many bytes | `valid`; `policy`, `sha384` and, when there is a warning, `warnings` with its keys; or `step` and `keys` |
| `patterns.json` | `pattern`, `entry`, `hosts` (`true` for host names) | `true` or `false` |
| `fold.json` | `levels`, `policy` (the text of the file), `agent_rule_ids`, `built_in_excludes` | `tree`, `sources` (the level of each value), `locked`, `refused`, `dropped`, `not_disabled` |
| `locks.json` | `policy`, `key` | `id`, `version`, `locked`, and the limits; `null` when the policy says nothing |
| `gate.json` | `ask`, `policy` and what that question needs | `allowed`, and the `key` when one is named; or the plain answer |
| `places.json` | `policy`, `place` | The keys |
| `orders.json` | `key`, `first`, `second`; without `second` that key is not written | `stricter`, in place of `answer`; `null` when neither is |

- Without `policy` there is no policy.
- A path of a `keys`, `sources`, `locked` or `refused` is written as the contract says, with `[0]`
  behind it for an entry of a list.
- The order of a list counts, but not in `keys`, `warnings` and `locked`, which are
  sorted.
- `set` without `value` takes the key out. With `null` it sets null.
- In `keys.json`, `levels` holds the letters of the levels that may set the key: `G` Global, `A` agent,
  `P` project, `R` run. `number` is `true` for a key that takes a range.

The answers are written by hand in the generator, from the contract. An answer of the code that
differs fails the test and is never written. `keys.json` is no answer: it is the table of the schemas.
No message is part of a case.

## How to use it

```sh
make vectors         # compare the Swift and the Go code with the files; new files go to .build/policy-vectors
make vectors-write   # write them again after a wanted change, then compare
```

Both need the Swift build and Go, and no network. `scripts/check-vectors.sh go` runs the Go half alone.
`swift test` and `make test-go` run the comparison too.

## Depends on / used by

- Written and checked by `daemon/aviaryd/Config/Tests/PolicyVectors/`, through the reader, the fold and
  the gate of the daemon.
- Read by the Go module [`go/policy`](../../../go/policy/README.md).

## Rules here

- Do not edit a file by hand, but for `orders.json` and `merge/`. Change the generator and run
  `make vectors-write`.
- `orders.json` is checked by `daemon/aviaryd/Config/Tests/PolicyOrderTests.swift`. A key that gets an
  order needs its pairs there.
- A changed answer changes what a policy does on machines that have one. Change the contract with it.
- Some texts hold odd characters on purpose. Read them with a strict reader.

## Not finished

- The place a policy file is read from, and its owner, are not here. They are rules of a Mac.
