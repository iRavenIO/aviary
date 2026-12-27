# apitest

The chart against a real API server with etcd on this machine (`envtest`), without a kubelet and without any cluster.

| File | What it checks |
|---|---|
| `api_test.go` | The server takes the kinds of `chart/files/crds`; a forged or changed creator, a changed request, a status by a person and files over their limits are refused; only the creator of a run, or who has `stopothers`, takes it back; the accounts of the operator, the core and the relay, and a person with the Role of the chart's README, may do what they need and not the things listed as refused |

The operator's loop with its own account against such a server is `../runs/envtest_test.go`.

## How to run it

```sh
make envtest    # once: the programs, about 51 MB
make test-api   # says SKIPPED when the programs are not there
```

The tests have the build tag `envtest`, so `go test ./...` leaves them out. They never read a kubeconfig.

## The whole run

[`../../together/api_test.go`](../../together/api_test.go) makes a run with `front.Create` and `front.Access` on such a
server, lets the operator's loop make its pods, runs them with the real keeper and core, and follows and stops it.
`make test-api` runs it too.
