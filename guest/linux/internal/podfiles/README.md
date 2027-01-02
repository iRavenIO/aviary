# podfiles

Moves files between the keeper and the workspace of a run in a pod: files in, files out, a Git clone, and the
result as changed files or as a patch. The messages are those of section 9 of the
[link's specification](../../../../go/link/SPEC.md).

## What is here

| Path | Content |
|---|---|
| `serve.go` | `Serve`: reads one request, does it, writes the answer. It runs as the program's user |
| `tree.go` | Opens folders step by step without following a link, lists a tree, answers a get |
| `open_linux.go`, `open_other.go` | The flag for a folder that can be entered and not read |
| `put.go` | Takes files into a folder beside their place, and moves them there when all have come |
| `clone.go` | The Git clone, and all that is switched off for it |
| `exclude.go` | The files a clone names since they often hold secrets: the rules of the Mac's copy |
| `base.go` | `Base`: the copy at the start of a run, and the comparison with the tree at the end |
| `podfiles_test.go`, `clone_test.go` | The tests. Those of the clone and the patch use the `git` of the system |

## How to use it

[`pod`](../pod/README.md) starts `aviary-guest pod-files` with the rights of the program for each request, writes the
request to its input, and passes the answer on. For a base and a result that process only reads the tree; `Base`
works in the guest itself:

```sh
cd guest/linux && go doc ./internal/podfiles
```

## Depends on / used by

- Uses [`go/files/patch`](../../../../go/files/patch/README.md) for the patch, [`go/link`](../../../../go/link/README.md), `golang.org/x/sys/unix`, and `/usr/bin/git` for a clone.
- Used by [`pod`](../pod/README.md) and [`cmd/aviary-guest`](../../cmd/aviary-guest/README.md).

## Rules here

- The guest is root and never opens a path in the program's tree. `Serve` does, and it has no more rights than the
  program. So a link that the program made leads only to what the program can reach itself.
- `Serve` follows no link all the same: each part of a path is opened from the folder before it with
  `O_NOFOLLOW`. This is what `openat2` with `RESOLVE_BENEATH` gives, and it works where that call is missing.
- A put changes nothing before the last byte came and the digest was right. Then each file is moved to its place.
  A put that fails while it moves them leaves those that were moved. One that is killed leaves a folder
  `.aviary-put-...`, which the next put removes.
- Git runs only for a clone, before the first program, in an empty folder. It fetches over `https` from one host.
  Hooks, filters, submodules, the file monitor, credential helpers, redirects and other protocols are off, each by
  the command line and the environment, which win over every file.
- The volume of a pod belongs to root, and Git works in no folder of another user unless it is named. The clone names
  its own folder as safe. That holds since the folder was empty and no program has run.
- A clone that fails, or that nobody waits for any more, removes what it made and nothing else.
- What Git would refuse is left out of a result and named in a note, or one such name would make the whole patch
  useless. In the changed files the same goes for a path that differs from another in case only.
- While a program runs, a file that grows is sent as long as it was in the list. One that shrinks or goes away ends the
  answer with `changed`.
- Two files differ when their bytes do. The hash of Git is only written, never compared: a program can make two files
  with one SHA-1.
- A result needs no Git. The base is a copy that the program cannot reach, and what is named `.git` is left out of
  it. So nothing the program writes there changes the result or starts anything.

## Tests

```sh
cd guest/linux && go test -race ./internal/podfiles
```

## Not finished

- A clone has no credentials: a private repository needs the gateway to add them.
- A repository with SHA-256 names that came by a put gets a patch with SHA-1 names. Git takes it for text and not for
  binary files.
- The base takes as much disk as the workspace without `.git`.
