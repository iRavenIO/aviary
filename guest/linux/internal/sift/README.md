# sift

Shortens the output of a command before the agent reads it. One engine runs three passes in order: the
generic pass, the rule of the program and the cap. See [Sift](../../../../docs/sift.md) for what a
person sees.

## What is here

| Path | Content |
|---|---|
| `sift.go`, `generic.go`, `cap.go`, `repeat.go` | The engine and its passes |
| `parse.go`, `hookpoint.go` | Reads a command line into program and arguments |
| `rules.go`, [`rules/`](rules/README.md) | The rule loader and the rule files |
| `store.go`, `recall.go` | Keeps the full output and prints it again |
| `run*.go`, `rewrite.go` | `sift run` and the command rewrite for Codex |
| `*_test.go` | Tests; `testdata` holds the fixtures and their golden files |

## How to use it

```sh
cd guest/linux && go test ./internal/sift -run TestRuleTable -v
```

It prints what each rule saves beyond the generic pass, over its fixtures.

## Add a rule

1. Run the program in a VM. Keep its real output; never write it by hand or copy another tool's text.
2. Make `testdata/<rule>/version` with the program's version, and one folder per case with the files
   `command`, `exit`, `stdout` and `stderr`.
3. Write `rules/<rule>.json`: `name`, `family` (`tests`, `build`, `git` or `files`), `match` and the
   operations. The loader embeds every file there. It refuses an unknown key, a bad pattern and a
   second rule for the same command.
4. Keep the three guards:
   - A line that matches the error set of the family is never dropped.
   - `off` lists the flags that ask for output for programs; any of them switches the rule off.
   - The rule's result is used only when it is at least 20% and 512 bytes smaller than the generic one.
5. Write the golden files (`want`, and `want-one` when both streams have text), then read them:

```sh
cd guest/linux && go test ./internal/sift -run TestFixtureGolden -update
```

6. Run all tests of the package. They check that no error line of a fixture is lost.

A rule that saves too little in measurement is removed
([ADR 0012](../../../../docs/adr/0012-sift-rules.md)).

## Depends on / used by

- Uses `siftreport` and `golang.org/x/sys/unix`; its tests also use `proto`.
- Used by `hook` and `cmd/aviary-guest`.

## Rules here

- The engine does no I/O. Every pass is pure; a pass that panics gives its input back.
- When the full output cannot be kept, nothing is left out.
- A command with a pipe, list, redirect, subshell, here-document or substitution matches no rule.
- The store exists only when the setting allows it.

## Tests

```sh
cd guest/linux && go test ./internal/sift
```
