# cmd

| Program | Does |
|---|---|
| [`aviary-operator`](aviary-operator/README.md) | Makes, follows and removes runs |
| [`aviary-relay`](aviary-relay/README.md) | Passes sessions to keepers and the core |
| [`aviary-netcheck`](aviary-netcheck/README.md) | Checks at install that the cluster enforces NetworkPolicy |

One image holds all three in `/usr/local/bin`.

```sh
cd go/operator && GOWORK=off go build -o ../../.build/go/ ./cmd/...
```
