# cmd

The programs of [`go/keeper`](../README.md).

| Folder | What |
|---|---|
| [`aviary-keeper/`](aviary-keeper/README.md) | Drives one run in the keeper pod, and is the probe in the probe pod |

Build and test: `cd go/keeper && GOWORK=off go build ./cmd/aviary-keeper && GOWORK=off go test ./cmd/...`
