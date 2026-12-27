# cmd

The programs of the Go module [`record`](../README.md).

## What is here

| Folder | Content |
|---|---|
| [`aviary-verify/`](aviary-verify/README.md) | Checks an export file of a run, without Aviary |

## How to use it

```sh
make build-go      # builds it into .build/go/aviary-verify
```

## Depends on / used by

Uses the package one directory up and the standard library. Nothing in the product starts these programs.

## Tests

```sh
cd go/record && GOWORK=off go test ./cmd/...
```
