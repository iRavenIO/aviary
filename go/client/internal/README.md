# internal

Packages that only [`go/client`](../README.md) can use: [`stand/`](stand/README.md), a place in memory for its tests, and
[`remote/`](remote/README.md), the work of `av-remote`. They are tested with `cd go/client && GOWORK=off go test ./...`.
