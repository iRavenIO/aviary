# secretfile

Decides whether a package manager file holds an auth token. Such a file is left out of the change
list like other secret files.

## What is here

| Path | Content |
|---|---|
| `secretfile.go` | The decision |
| `secretfile_test.go` | Its cases |

## How to use it

The package looks at the file name and its content.

```sh
cd helpers/av-diff && go doc ./internal/secretfile
```

## Depends on / used by

- Used by `cmd/av-diff`, and by the tests of `internal/tree`.

## Rules here

- The content is untrusted input.
- A secret file is excluded, not shown.

## Tests

```sh
cd helpers/av-diff && go test ./internal/secretfile
```
