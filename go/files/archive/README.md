# archive

Turns the archives of the [run interface](../../../api/run/v1/README.md) into files for the machine, and files of the
machine into such archives. An archive is a tar in gzip; `UnpackTar` reads a tar alone. The keeper uses it for an upload, and for the changed files
and the outputs at the end of a run.

## What is here

| Path | Content |
|---|---|
| `archive.go` | `Spool` keeps the bytes, `Unpack` and `UnpackTar` read an archive, `Writer` writes one |
| `archive_test.go` | Hostile archives, each limit, and a fuzz test |

## How to use it

```go
most := archive.DefaultMost()
spool, err := archive.NewSpool(dir, most.Bytes)
if err != nil {
	return err
}
defer spool.Close()
tree, err := archive.Unpack(ctx, r, spool, most) // tree is the list, spool.Open(path) gives the bytes of a file
```

## Depends on / used by

- Uses [`go/link`](../../link/README.md) for the list and for the rules of paths, links and names.
- [`machine_files.go`](../../keeper/README.md) in the keeper uses it.

## Rules here

- **The archive is hostile, and it is taken whole or not at all.** It is refused for a name that is absolute, has `..`
  or an empty part, a link that can lead out, a hard link, a device, a pipe, a path that comes twice or stands below a
  file or a link, and two paths that differ in case only.
- **Limits count while it unpacks:** the bytes of the files, the entries of any kind, the bytes of the names, and
  everything that comes out of gzip. What a header says is not enough. A path has at most 4096 bytes, 255 in a part and
  128 parts.
- **No file is ever made under a name of the archive.** All bytes go into one file of the spool.
- **The spool has no name on the disk.** It is removed as soon as it is open, so nothing is left on any way out, also
  when the keeper is killed.
- An error names no path of the archive, since a path is the caller's text. Why it was refused can be asked:
  `ErrPath`, `ErrLink`, `ErrHardLink`, `ErrKind`, `ErrTwice`, `ErrCase`, `ErrUnread` and `ErrUnreadTar` are all
  `ErrArchive`; `ErrTooLarge` is not.
- A tar without gzip has no check sum, so it is taken only with the mark at its end.

## Tests

```sh
cd go/files && GOWORK=off go test -race ./archive
```

## Not finished

- Times, owners and rights other than "executable" are not kept.
