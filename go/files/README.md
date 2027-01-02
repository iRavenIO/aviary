# files

Files that cross a border where the other side is hostile: archives from a caller, and the changes of a tree as a patch.
The Go module is for programs of this repository and of others.

## What is here

| Path | Content |
|---|---|
| [`archive/`](archive/README.md) | Unpacks a tar safely, with and without gzip, and packs one |
| [`exclude/`](exclude/README.md) | Which files of a project a run never gets |
| [`live/`](live/README.md) | The live copy of a project folder between a Mac and a run |
| [`patch/`](patch/README.md) | Writes what differs between two trees in the form that `git apply` takes, without running Git |

## How to use it

```sh
go get github.com/iRavenIO/aviary/go/files@latest
```

The module has no tag yet; see [`go/`](../README.md).

## Depends on / used by

- Uses [`go/link`](../link/README.md) for the list of files and the rules of paths, and nothing else outside the standard
  library.
- The [keeper](../keeper/README.md) uses `archive`, the [guest](../../guest/linux/internal/podfiles/README.md) uses `patch`.

## Rules here

- No other module: whoever takes this one gets `go/link` with it and nothing more.
- The module stays at the Go version of the guest program (1.26).

## Tests

```sh
cd go/files && GOWORK=off go test -race ./...
```
