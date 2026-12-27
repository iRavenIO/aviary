# disk

Grows the root partition and its file system when the disk is larger than the partition, which
happens after a clone.

## What is here

| Path | Content |
|---|---|
| `disk.go` | `Grow`: `growpart`, then `resize2fs` or `xfs_growfs` |
| `disk_test.go` | Tests with a fake runner |

## How to use it

```sh
cd guest/linux && go doc ./internal/disk
```

`Grow(ctx, runner)` runs at start-up, before the channels open.

## Depends on / used by

- Uses the standard library only.
- Used by `provision` and `cmd/aviary-guest`.

## Rules here

- The guest grows the disk itself.
- A disk that is not larger is left alone: `growpart` answers NOCHANGE.
- A failure is logged and the guest goes on.

## Tests

```sh
cd guest/linux && go test ./internal/disk
```
