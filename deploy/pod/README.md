# The pods of one run

Each run has a namespace of its own with three pods. These files show them whole, with example values. The operator
(`go/operator/runs`) makes the same, and its tests run the rules of `check.py` over what it makes.

| File | What |
|---|---|
| `namespace.yaml` | The namespace, with Aviary's label |
| `agent-pod.yaml` | The machine: the guest program and the program of the run |
| `keeper-pod.yaml` | The keeper and the three helpers of the gateway, each with its own user |
| `probe-pod.yaml` | Tries during the whole run what the machine must not reach |
| `network-policy.yaml` | The cluster's rule |
| `run.example.json` | What the keeper is told, in the Secret `keeper-run` with its key |
| `check.py` | Holds all of them to the rules below |

## Three walls

1. The tunnel: the program's packets go through a tap device to the keeper. The guest program makes it.
2. The pod's own filter: only the link to the keeper passes the real network device. The guest program sets it, which
   is what `NET_ADMIN` is for. `agent-pod.yaml` gives the right to do so and nothing more.
3. `network-policy.yaml`: the cluster lets the machine reach the keeper's port 7443 and nothing else.

A cluster can ignore wall 3, so it is proven. The keeper listens on port 7444. Its own rule lets the machine in there on
purpose, so only the machine's rule can stop a try. Before the start the machine tries this port, the addresses in
`walls.others` and the kubelet of its own node (`HOST_IP`, port 10250). One that answers fails the run, but for the own node.

A rule can come a moment after a pod started. So the keeper also answers on port 7446, the canary (`walls.canary`),
which only that rule closes and where a visit counts for nothing. The machine and the probe first try it until three
tries in a row were closed. A machine that still reaches it after 30 seconds tries nothing, and the run fails.

A try that fails where nobody listens proves nothing. So the operator connects to each target before it makes the pods,
and writes it into `run.json` with `name`, `address` and `confirmed_at`. The keeper refuses a target without that, and one
confirmed more than ten minutes before. It cannot look itself: its helpers would have the same way to the API
server and to the nodes. `walls.nodes` has the kubelet of each node that the machine can be on, in the same form.

The probe has the machine's wall label, stands on the same node and tries all of it too, during the whole run. It
reports each round to port 7445 of the keeper with a key made for this run (Secret `probe-link`). Without a report the
run does not start. When two are missing, or the probe came through, the keeper ends the run.

Most networks let a pod always reach its own node, whatever a rule says. Refusing them would shut out most clusters.
So such a run starts: wall 2 still closes that way, and the program has no right to change it. The record says "Wall 3
does not cover the machine's own node.", and no root is granted in that run, because root can undo wall 2.
A target that stands on that node, such as the API server of a cluster with one node, counts as the node. For a service
`endpoints` in `run.json` says where it is, and all of them must be on that node.
The same holds when the node does not answer and `walls.nodes` does not name it.

## Rules

- No service account token, no `hostPath`, no namespace of the node, no privileged container.
- `NET_ADMIN`, `MKNOD`, `SETUID` and `SETGID` for the guest program alone. They are all it
  needs. Every other container has no capability.
- Every root file system is read-only, and every container and every volume has a limit.
- `volume_bytes` in `run.json` is the limit of the keeper's volume `data`, and the grace period of its pod is
  `KeeperGrace` of `go/run`.
- Two containers of the keeper share a folder only if they talk to each other. No helper sees `run.json` or a key.
- Images are named by their digest.

## Check

```
python3 deploy/pod/check.py              # needs PyYAML
python3 deploy/pod/check.py --self-test  # damages copies and sees that each fault is found
```

A word that the check does not know in a pod is a fault, so a new field must be added to the check too. The check
reads files. It does not ask a cluster.

The kubelet asks two containers how far they are, and no other: `aviary-keeper health` and `aviary-guest probe`, each with
`started` and `ready`. The check allows these commands and nothing else.

## Not finished

- The guest program does not try `HOST_IP` yet. The probe does.
- The guest program ends the start by itself as soon as one address answers. Until it leaves that to the keeper, a run on
  a network that opens the own node does not start.
- Names of images, addresses, the run and the digests are examples.
- `sudo` cannot work: the pod forbids more privileges. At the level `vm` a run can start as root when the
  `ClusterPolicy` allows it; the operator then changes the pod ([`go/operator/runs`](../../go/operator/runs/README.md)).
- `/home/agent` starts empty, whatever the image has there.
- Below the level `vm` the machine must not share a node with a keeper. The files do not say so.
