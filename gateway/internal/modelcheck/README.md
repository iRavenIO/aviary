# modelcheck

Checks a request to a model API against the request schema of its endpoint, and its credential
headers against the run's placeholder.

## What is here

| Path | Content |
|---|---|
| `check.go`, `schema.go` | Entry points and loading of the schema files |
| `stream.go`, `json.go`, `shapes.go` | Reading the body and bounded shapes |
| `responses.go`, `flat.go`, `metadata.go`, `names.go` | Checks for the OpenAI Responses schema |
| `*_test.go` | Unit and fuzz tests |
| `testdata/` | Fuzz corpus, and requests captured from the pinned Codex with an API key and a stand-in model (`codex-<version>-*.json`, long texts shortened) |

## How to use it

```sh
cd gateway && go doc ./internal/modelcheck
```

`LoadDir(dir)` reads the schemas; `Set.Check(schemaID, header, credentials, body)` gives the result.
The schemas are in [apps/Aviary/Resources/rules](../../../apps/Aviary/Resources/rules).

## Depends on / used by

- Uses the Go standard library only.
- Used by `internal/proxy` and `cmd/av-proxy`.

## Rules here

- Pure: it reads no file after loading, keeps no state and writes no log.
- A header value is never put into a result or an error.
- The file name of a schema is its id followed by the schema suffix. Lists are data in the schema;
  the logic is here.

## Tests

```sh
cd gateway && go test ./internal/modelcheck
```

Fuzz one target:

```sh
cd gateway && go test ./internal/modelcheck -run '^$' -fuzz '^FuzzCheck$' -fuzztime 30s
```
