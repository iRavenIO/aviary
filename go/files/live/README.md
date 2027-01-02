# live

Keeps the project folder on a Mac and the one in a run on a cluster the same while both change. Why it is a copy and no mount, and what
a run cannot do with it, is in [ADR 0026](../../../docs/adr/0026-a-live-copy-of-the-project-folder.md).

| File | Content |
|---|---|
| `sync.go` | `Sync`, the side on the Mac: compares three lists and decides |
| `starters.txt` | The names of files that can start a program on the Mac. A change of them waits for the person |
| `take.go` | How the Mac takes what the run changed, what it keeps of the person before that, and `Undo` |
| `state.go` | The files of the state folder, `Status` for the person, and `Choose` for a conflict |
| `serve.go` | `Box`, the side in the run: does what the Mac asks |
| `tree.go` | A folder on either side: looks, and each change in one step that checks what it replaces |
| `git.go`, `config.go` | A folder `.git` as one thing, and the settings of Git that may go over |
| `wire.go` | The messages, and the content of files in pieces |
| `lock.go` | One live copy for a folder at a time, and the names that stay on their side |
| `entry.go` | What an entry is, and which paths and links are taken |
| `swap_darwin.go`, `swap_linux.go` | The exchange of two names in one step |

```go
s := live.Sync{Dir: project, State: state, Exclude: []string{"node_modules"}}
err := s.Open(ctx)       // then for each new stream:
err = s.Run(ctx, stream) // nil: the run has ended and its last changes are here
```

It uses [`exclude`](../exclude/README.md) and the standard library. The [guest](../../../guest/linux/README.md) and the command
`aviary-run` use it.

## Rules here

- The Mac checks each thing that it hears: the form of a path, where a link leads, the size, the sum. An error in a message ends the stream.
- No path is opened as a text with folders in it. `Tree.parent` enters one folder after the other and follows no link.
- A change names what it expects to replace. When another thing is there, nothing is changed, and the next look finds it.
- What somebody wrote wins over a deletion. Two different versions wait for the person.
- Questions go over without waiting for answers, so a way of 20 ms to the cluster costs once and not for each file. So one side always
  has to hear while it asks (`both`).

## How fast it is

On a Mac with an M chip and both folders on its disk, 50,000 files of 2 kB go over in 21 seconds. A look at all of them takes 0.3
seconds, and happens every two to four seconds.

## How to test it

```sh
cd go/files && GOWORK=off go test -race ./live
```

The test of two names that are one runs on a Mac alone.
