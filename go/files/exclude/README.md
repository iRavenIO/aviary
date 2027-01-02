# exclude

Which files of a project a run never gets: files that often hold a secret, and those that the person leaves out.

| File | Content |
|---|---|
| `exclude.go` | `New` reads the patterns of the person, `Name` judges a name, `Reason` looks into the three files that count only with a token inside |

```go
list, err := exclude.New([]string{"node_modules", "/build/out"})
why := list.Reason("web/.npmrc", open) // "" means that the file may go
```

It uses the standard library alone. The [guest](../../../guest/linux/internal/podfiles/README.md) names such files of a clone, and
[`live`](../live/README.md) leaves them out.

The names and rules are those of `daemon/aviaryd/Workspace/Exclusions.swift`. Change both together. When a file cannot be read, it counts
as one with a token.

```sh
cd go/files && GOWORK=off go test ./exclude
```
