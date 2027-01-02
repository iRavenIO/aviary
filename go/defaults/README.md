# defaults

A Go library that reads the built-in values of Aviary: the default configuration tree, the security
profiles, the protected and excluded files, the rules an agent definition names and the country table.
It is for the keeper of a cluster run. The Mac's daemon reads the same values, so both hold a run to
the same ones.

## What is here

| File | Content |
|---|---|
| `defaults.go` | `Load`, `Set` and its parts |
| `tree.go` | Helpers for the tree |
| `geo.go` | The country table: lookup and the ranges of countries |
| `defaults_test.go` | The same answers as the Swift code, and each damaged file refused |

## How to use it

`Load` takes a directory with the layout of the app's `Contents/Resources`: `defaults.json`
([`shared/defaults`](../../shared/defaults/README.md)), `built-in-rules/rules.json` and `geoip.bin`.

```go
set, err := defaults.Load(os.DirFS("/usr/share/aviary"))
if err != nil {
	return err // nothing starts
}
tree := set.Tree(16<<30, true) // level 1 of the configuration
```

## Depends on / used by

- The standard library only. [`go/keeper`](../keeper/README.md) uses the country table. Nothing uses `Load` yet.

## Rules here

- A missing or damaged file is an error. It never means "no rules".
- Rules are checked for an id and a host only. The daemon and the gateway check the whole schema.

## Tests

```sh
cd go/defaults && GOWORK=off go test ./...
```

The expected answers are in `tests/fixtures/defaults-vectors`, written by the Swift code
(`AVIARY_WRITE_VECTORS=1 swift test --filter '^AviaryConfigTests\.DefaultsVectorTests/'`).

## Not finished

- No keeper image copies the files yet.
