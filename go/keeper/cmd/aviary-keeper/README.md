# aviary-keeper

The program of the keeper pod and of the probe pod. The work is in [`go/keeper`](../../README.md); here are the
arguments and the exit status.

```
aviary-keeper run --file /etc/aviary/run.json --message /dev/termination-log
aviary-keeper health ready
aviary-keeper probe --keeper 10.42.1.17:7445 --pin <hex> --certificate tls.crt --key tls.key \
  --every 10s --node host-ip:10250 -- 10.42.1.17:7444 10.43.0.1:443 1.1.1.1:443
```

`run` reads the file (example: [`run.example.json`](../../../../deploy/pod/run.example.json)) and drives the run to
its end. `POD_IP` in the environment is the pod's address; it takes the place of `pod-ip` in the file. The end is
written to `--message` in JSON.

With a `number` above 1 in the file the run had a keeper before that is lost. Then `run` starts nothing: it fetches
the files of the run from the machine, if that still waits, writes the end into the log and exits with 4.

`health started` exits with 0 when the keeper beside it listens, and `health ready` when everything that the run named
has arrived too; otherwise with 1. `run` keeps the answer in `/var/lib/aviary/health` (`--state`).

| Status | Meaning |
|---|---|
| 0 | The program ended by itself, with any status of its own |
| 1 | A fault of the keeper: the run did not begin. For `health`: no |
| 2 | Bad arguments |
| 3 | The run failed |
| 4 | The run was interrupted |
| 5 | The run is over and its log is not whole. The message says in `end` how the run ended, and in `log` that it is `broken` |

`probe` tries the addresses again and again and reports each round to the keeper, with the key of `--certificate`.
Before the first round it waits until its own network rule is there: `--canary` is the keeper's port that only that
rule closes. `--node` is an address on the node it stands on; `host-ip` there stands for `HOST_IP` in the environment. It ends
with 1 when the keeper answers that the rule does not hold. A report that does not get through is only logged: the
keeper counts what is missing.

Build it for a pod: `cd go/keeper && GOWORK=off CGO_ENABLED=0 GOOS=linux go build ./cmd/aviary-keeper`. Test it:
`cd go/keeper && GOWORK=off go test ./cmd/...`. No image holds it yet.
