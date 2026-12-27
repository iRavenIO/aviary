# charttest

Tests of the [chart](../../../chart/README.md). They read what `helm template` gives and use no cluster.

| File | Checks |
|---|---|
| `chart_test.go` | One ClusterRole, no wildcard, no reading of Secrets; every right of the operator is held by a rule; the pods and the network of the system; values that the chart refuses; that runs may name no Secret unless the values say `allow` |
| `admission_test.go` | The three rules of the cluster, evaluated by the API server's own code with its limits on cost |

```sh
cd go/operator && GOWORK=off go test ./charttest
```
