# admitted

Asks the three rules of the [chart](../../../../chart/README.md) about one write, with the API server's own code and its
limits on cost. No API server runs.

```go
server := admitted.Server(t, admitted.Rights{"ann get secrets team/work": true})
err := admitted.Request{User: "ann", Op: "CREATE", Resource: "runs", Namespace: "team", Name: "r", Object: text}.Send(t, server)
```

Used by [`charttest`](../../charttest/README.md) and [`runs`](../../runs/README.md), which sends the real pods.
