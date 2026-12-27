# sandbox-probe

A small program that tries one act and reports whether the sandbox it runs under allowed it, and
the shell functions that the sandbox tests share.

## What is here

| Path | Content |
|---|---|
| `main.go` | The probe: start, read a path, write a path and further acts |
| `lib.sh` | Scratch folder, `sandbox-exec` calls and checks; sourced, not run |
| `go.mod` | A Go module of its own |

## How to use it

The tests build and call it. Each sets `PROFILE_NAME`, then sources `lib.sh`:

```sh
bash tests/security/sandbox-netstack.sh     # from the repository root
```

## Depends on / used by

- Used by every `tests/security/sandbox-*.sh`.

## Rules here

- The only network use is a loopback listener that a test opens itself.
- A test touches neither `~/.aviary` nor `~/Library/Application Support/Aviary`.

## Tests

It has none of its own; the sandbox tests exercise it.
