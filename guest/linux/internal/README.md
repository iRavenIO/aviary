# internal

The packages behind `aviary-guest`. Only this module imports them.

## What is here

| Package | Job |
|---|---|
| [`agentform`](agentform/README.md) | What the guest knows of the run's agent, from its definition |
| [`agent`](agent/README.md) | The session with the host on the vsock ports |
| [`browser`](browser/README.md) | The agent browser in a run VM |
| [`clean`](clean/README.md) | Cleanup before an image is sealed, and the image session check |
| [`clock`](clock/README.md) | Keeps the VM's time equal to the Mac's |
| [`disk`](disk/README.md) | Grows the root disk |
| [`filejoin`](filejoin/README.md) | Joins a file of the host with the one that is there |
| [`health`](health/README.md) | Integrity check of loaded system files |
| [`hook`](hook/README.md) | The agent hooks |
| [`manifest`](manifest/README.md) | Facts for an image manifest |
| [`pod`](pod/README.md) | The guest in a pod of a cluster: first process, link, network, program |
| [`podfiles`](podfiles/README.md) | Files in and out of a run in a pod, the clone and the patch |
| [`proto`](proto/README.md) | The guest side of the wire format |
| [`provision`](provision/README.md) | Build steps of a build VM |
| [`rosetta`](rosetta/README.md) | x86-64 binaries through Rosetta |
| [`run`](run/README.md) | The run VM: project, home, agent process, terminal |
| [`sift`](sift/README.md) | Shortens command output |
| [`siftreport`](siftreport/README.md) | The report of one shortened call |
| [`sshgate`](sshgate/README.md) | SSH into a run over vsock |
| [`vsock`](vsock/README.md) | The vsock transport |

`agent/agenttest` holds stand-in listeners for tests.

## How to use it

```sh
cd guest/linux && go doc ./internal/agent
```

## Depends on / used by

- `agent` sits on top: it uses `run`, `proto`, `provision`, `clean`, `manifest`, `browser` and `sshgate`.
- `proto` is the base that the other packages share for messages and limits.

## Rules here

- Code that touches the kernel sits behind an interface, so the rest is tested on a Mac.

## Tests

```sh
cd guest/linux && go test ./internal/...
```
