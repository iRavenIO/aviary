# rules

The rules of Sift's `smart` level. Each file is one program's rule, as data, embedded in the guest
binary.

## What is here

| File | Program it matches |
|---|---|
| `cargo-build.json` | `cargo build` |
| `cargo-test.json` | `cargo test` |
| `find.json` | `find` |
| `git-commit.json` | `git commit` |
| `git-pull.json` | `git pull` |
| `go-test.json` | `go test` |
| `grep.json` | `grep` |
| `ls.json` | `ls` |
| `pip-install.json` | `pip install` |
| `pytest.json` | `pytest` |
| `rg.json` | `rg` |
| `ruff.json` | `ruff` |
| `tree.json` | `tree` |
| `tsc.json` | `tsc` |

## How to use it

```sh
cd guest/linux && go test ./internal/sift -run TestLoadBuiltinRules
```

To add a rule, follow [the steps in the package README](../README.md).

## Depends on / used by

`rules.go` embeds `rules/*.json` with `go:embed`.

## Rules here

- A rule only leaves out lines. `group` rewrites repeated paths and loses no text.
- An unknown key or operation, or a pattern that does not compile, fails the tests.
- Every rule is our own work, written from a real run
  ([ADR 0012](../../../../../docs/adr/0012-sift-rules.md)).

## Tests

```sh
cd guest/linux && go test ./internal/sift
```
