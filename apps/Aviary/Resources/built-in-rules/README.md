# built-in-rules

The network rule groups that agent definitions name. A rule says which host, port, methods and
paths a run may reach, and which credential the gateway adds.

## What is here

| File | Content |
|---|---|
| `rules.json` | Named groups of rules, for example `anthropic-messages` |
| `sign-in-files.json` | The form of a file in which an agent keeps its sign-in, with placeholders, and the field of a call that names the account |

## How to use it

The build copies both files to `Contents/Resources/built-in-rules/`. To read one:

```sh
python3 -m json.tool apps/Aviary/Resources/built-in-rules/rules.json
```

## Depends on / used by

The daemon reads the rules (`daemon/aviaryd/Runs/BuiltInRules.swift`). The keeper of a run on a cluster and `aviary-run` read
both; the daemon still has the form of the file in `daemon/aviaryd/Runs/RunSignInFile.swift`. Agent definitions in
[`../agents`](../agents/README.md) name the groups.

## Rules here

- The file stays out of `Resources/rules/`, which holds only request schemas (see the copy script
  in [`project.yml`](../../../../project.yml)).

## Tests

```sh
swift test --filter BuiltInRulesTests
```
