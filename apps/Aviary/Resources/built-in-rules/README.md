# built-in-rules

The network rule groups that agent definitions name. A rule says which host, port, methods and
paths a run may reach, and which credential the gateway adds.

## What is here

| File | Content |
|---|---|
| `rules.json` | Named groups of rules, for example `anthropic-messages` |

## How to use it

The build copies the file to `Contents/Resources/built-in-rules/rules.json`. To read it:

```sh
python3 -m json.tool apps/Aviary/Resources/built-in-rules/rules.json
```

## Depends on / used by

The daemon reads it (`daemon/aviaryd/Runs/BuiltInRules.swift`). Agent definitions in
[`../agents`](../agents/README.md) name the groups.

## Rules here

- The file stays out of `Resources/rules/`, which holds only request schemas (see the copy script
  in [`project.yml`](../../../../project.yml)).

## Tests

```sh
swift test --filter BuiltInRulesTests
```
