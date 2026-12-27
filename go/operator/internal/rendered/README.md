# rendered

Gives tests the objects of the [chart](../../../../chart/README.md). It runs `helm template` with an empty
configuration, so it needs `helm` and reaches no cluster.

```go
roles := rendered.All[rbacv1.ClusterRole](t, rendered.Chart(t), "ClusterRole")
```

`testdata/chart` is a link to the chart. Go runs a test again only when a file inside its module changed, so the files are
read through the link.

Used by [`admitted`](../admitted/README.md), [`runs`](../../runs/README.md) and [`charttest`](../../charttest/README.md).
