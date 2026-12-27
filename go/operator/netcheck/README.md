# netcheck

Finds out whether a cluster enforces NetworkPolicy. Used by [`aviary-netcheck`](../cmd/aviary-netcheck/README.md),
which the [chart](../../../chart/README.md) runs before it installs anything.

One pod listens on three ports; the rules are in `chart/templates/netcheck.yaml`.

| Port | Rule | Has to |
|---|---|---|
| 9001 | Open | Answer. It proves that the listener and the network are alive |
| 9002 | Closed for incoming traffic | Not answer |
| 9003 | Closed for outgoing traffic of the checker | Not answer |

The answer has to be right five times in a row within four minutes, because a rule may not hold in the first
seconds of a pod.

```sh
cd go/operator && GOWORK=off go test ./netcheck
```

`Confirm` is another thing: it says on which of some addresses somebody listens, and since when it knows. The operator
asks it before each run, for the addresses that the run's machine must not reach (`runs/walls.go`).

The test uses the ports 9001 to 9003 of this machine. The check says nothing about the seconds after a pod starts;
the keeper proves that for each run.
