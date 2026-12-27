# files

The keeper's side of the requests about files: it asks the guest to take files in, give files back, clone a Git
repository, keep the base, and send the result as changed files or as a patch. The messages are in section 9 of
the [link's specification](../../link/SPEC.md).

## What is here

| Path | Content |
|---|---|
| `files.go` | One function for each request: `Put`, `Get`, `Clone`, `Base`, `Changes`, `Patch` |
| `files_test.go` | A guest of the test that answers right, refuses, stops, and breaks each rule |

## How to use it

Every request gets an id that was not used on this link before.

```go
var patch bytes.Buffer
err := files.Patch(ctx, l, "f-7", 64<<20, &patch)
```

What came counts only when the call returned nil. Give every call a context with a time limit: a machine that
says nothing would hold it for ever, and the program can stop the process that answers.

## Depends on / used by

- Uses [`go/link`](../../link/README.md). The other end is
  [`pod`](../../../guest/linux/internal/pod/README.md) in the guest.
- [`machine_files.go`](../README.md) in the keeper uses it.

## Rules here

- The guest is not trusted. A wrong answer ends the link: a path in `.git` where it was to be left out, another
  commit than the pinned one, a link into `.git`, a name that Git refuses, two changed paths that differ in case
  only, a deleted path in a get, a list that does not fit its number.
- The text of a refusal and the names in the notes come from the machine. They are shown to a person as the
  machine's word and decide nothing.
- A checked list has no path and no link that leads out. Who writes the files to a disk must still follow no link that
  is there already. A `Get` can hold two paths that are one on a Mac.

## Tests

```sh
cd go/keeper && GOWORK=off go test -race ./files
```

## Not finished

- No list is kept in the record of the run yet.
