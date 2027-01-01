# merge

Several policies for one run, with the known outcome. The rules are in
[ADR 0014](../../../../docs/adr/0014-policy-merge.md), and `what` of a case names the rule it shows.

## What is here

| File | Holds |
|---|---|
| `merge.json` | `cases`: 62 merges. `closing`: 11 merges with the option of [ADR 0020](../../../../docs/adr/0020-a-conflict-closes-one-key.md), in every order of the layers. `orders`: for each key with an order, two values and which one is stricter |

| Member of a case | Content |
|---|---|
| `layers` | The policies, the strongest first: `source`, `policy` (the text of the file; without it there is none) and `sent` (`true` when the client of the run sent it) |
| `tree` | In some cases: what a fold of the merged policy gives when no level sets anything |
| `answer` | The merged `force`, `defaults` and `allow`, and the keys of the `warnings`; or `refused` with each `key` and the two sources |

A case of `closing` has the answer `force` and the keys that were `closed`, or `refused` with the keys alone.

`refused` is sorted by key. A conflict of two limits has the key below `allow`, such as
`allow["run.vm.cpus"]`.

## How to use it

```sh
cd go/policy && GOWORK=off go test -run 'TestMergeVectors|TestEveryOrder' .
```

## Depends on / used by

- Read by the Go module [`go/policy`](../../../../go/policy/README.md) and by the Swift merge in
  [`Config/Policy`](../../../../daemon/aviaryd/Config/Policy/README.md). It is a directory of its own
  because the Swift vector tests allow no other file beside their own ones.

## Rules here

- The answers are written by hand from the ADR, in this file itself. No program writes them.
- A changed answer changes which runs start. Change the ADR with it.
- A key that gets an order in the schemas needs a pair in `orders`. A test fails without one.
