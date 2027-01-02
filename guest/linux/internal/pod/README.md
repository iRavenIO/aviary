# pod

The guest program in a pod of a cluster. It is the first process of the agent's container. It connects out to
the keeper of its run, builds the program's network, and starts the program as an ordinary user. The VM mode of
[`aviary-guest`](../../cmd/aviary-guest/README.md) does not use it.

What goes
over the link is in section 8 of [its specification](../../../../go/link/SPEC.md).

## What is here

| Path | Content |
|---|---|
| `pod.go` | The overview, and what a session needs from a machine: `Machine`, `Device`, `Process` |
| `session.go` | `Guest`: one link after another, the keeper's messages, stop, standing still, reports |
| `programs.go` | One program: its streams, what comes before it runs, the end of its output |
| `files.go` | Requests about files: when each is allowed, the process that does it, the base |
| `tunnel.go` | Packets between the device and the link; off at each break |
| `hint.go` | The answers to the kubelet's probes |
| `keys.go` | Reads the link's key and address, and refuses a file that others may read |
| `network.go` | The device's addresses, the routes, the packet filter, the resolver |
| `machine_linux.go` | The real machine: tap device, terminals, signals |
| `launch_linux.go` | Gives up every right and becomes the program |
| `folders.go` | Takes the folders of root out of everybody's hands |
| `agentfiles.go` | What belongs to root and comes with an agent, and the reports of its hook |
| `walls.go` | The system call filter of the program, as a table |
| `init_linux.go` | Process 1, and the start of the guest |
| `pod_other.go` | Says that Linux is needed |
| `*_test.go` | A keeper of the test against a guest with a made-up machine, and the commands of the network |
| `machine_linux_test.go`, `clone_linux_test.go` | The real machine. Needs a container |
| [`podroot/`](podroot/README.md) | Runs those two, on a Linux or in a VM on a Mac |

## How to use it

The container starts `aviary-guest --pod`. What it needs:

| Thing | Value |
|---|---|
| User | Root, as process 1 |
| Capabilities | `NET_ADMIN`, `MKNOD`, `SETUID`, `SETGID`, and no other |
| Device rule | The runtime lets the container open the character device 10:200 (`/dev/net/tun`). Podman needs `--device-cgroup-rule` for it |
| `/run/aviary/link/tls.crt`, `tls.key` | The guest's certificate and key for this run, PEM |
| `/run/aviary/link/keeper-pin` | The pin of the keeper's key, 96 hex digits |
| `/run/aviary/link/keeper-address` | `ip:port` of the keeper. A name does not work |
| Mode of these four | 0400, owner root. Anything more open is refused |
| `/usr/sbin/ip`, `/usr/sbin/nft` | In the image |
| `/usr/bin/git` | In the image, if a run begins with a clone |
| `/run/aviary/state` | The guest makes it, for root alone. It holds the base: as much as the workspace without `.git` |
| The workspace | A folder that user 1000 can write to. The guest makes no folder as root in it |
| `update-ca-certificates` | In the image, if the run has a certificate authority |
| `/usr/local/share/ca-certificates`, `/etc/ssl/certs` | Root can write to them, if the run has a certificate authority. With a read-only root file system they are empty volumes, which `update-ca-certificates` fills |
| `/run`, and every folder below `/etc` | Nobody but root can write there once the guest has begun. It takes the right away from a volume that everybody can write to |
| `/etc/claude-code`, for Claude Code | With a read-only root file system a volume, for the files of root that come with the agent |
| `/etc/resolv.conf` | Can be written, or names only 192.168.127.1 already |
| User and group 1000 | The program's. They need no entry in `/etc/passwd` |

The program must be built without cgo (`CGO_ENABLED=0`).

## The order

1. Process 1 starts the guest, passes SIGTERM on, reaps every process, and ends with the guest.
2. The guest connects, says `hello` and gets `configure`. It first waits, 30 seconds at most, until the keeper's canary and the
   addresses away from the keeper are closed, so that its network rule is there. Then it tries the addresses that must not answer.
3. It makes the device, loads the filter and sets the routes. It says `configured` once the tunnel stands.
4. For each `start` it starts itself again as `pod-launch`. That gives up all rights, checks that they are gone,
   and becomes the program.
5. At a break of either connection it throws away every packet and pulls out the device. When both are back it
   opens a new tunnel.
6. A broken link may take 20 seconds to come back, or `resume_seconds` of the keeper's file. A keeper that vanishes
   without a word is missed after 15 seconds more. The program has no network in that time.
7. When the link ends it ends the program: SIGTERM, 10 seconds, SIGKILL. It then waits up to 10 minutes and 20
   links for another keeper, which can start nothing.

## For the kubelet

`aviary-guest probe started` ends with 0 when the guest has spoken to its keeper, and `aviary-guest probe ready` while the
program of the run runs. Otherwise they end with 1. **It is a hint for a person who looks at the pod, and nothing may be
decided by it.** The keeper goes by the link alone. The answer stands in a file that only root can make, so the program
cannot make a yes. It could hide the file, and then the answer is no.

## Depends on / used by

- Uses [`go/link`](../../../../go/link/README.md), [`podfiles`](../podfiles/README.md), `run` for one function, `provision` for the certificate and
  `golang.org/x/sys/unix`.
- Used by `cmd/aviary-guest`.

## Rules here

- The program is hostile. It must not read the link's key, get one of the guest's descriptors, reach the
  keeper's port, or change a route, the device or the filter. A test shows each.
- The pod has no `CAP_KILL`, `CAP_CHOWN` or `CAP_DAC_OVERRIDE`, although the guest is root. `signalAs` sends a
  signal from a thread with the program's user, and `asProgram` makes pipes and terminals that belong to it.
- The packet filter and the routes hold only what goes through the pod's own network. A socket of the family
  `AF_VSOCK` does not: it leads to the node, and in a Kata pod to its agent. So `Launch` loads a system call
  filter. Sockets are of the families `UNIX`, `INET`, `INET6` and `NETLINK` only, `io_uring` is off, and a call in the form of
  another processor ends the process. Without the filter the program does not start.
- Nothing may hold up a stop. The reader of the control stream never waits for a program.
- The log of the container gets no output, argument or variable of a program.
- When something is not certain, the network stays off and the program ends. If its processes cannot be ended,
  the guest ends, and the kernel then ends the pod.
- `sudo` does not work, since no new privileges are allowed. The grant of root at the level `vm` needs a change here.

## Limits

| Limit | Value |
|---|---|
| Programs | 32 at one time, 65536 in one run |
| Requests about files at one time | 4, of which 1 that writes or compares |
| Output after a program ended | 2 seconds of silence, 30 seconds of reading or 64 MiB in all; time in which the keeper takes nothing does not count |
| The last report before `stopped` | 2 seconds |
| Processes, memory and disk of the program | None here: only those of the pod |

A program that starts processes without end reaches the limit of the pod. The guest may then fail to start a thread
of its own, and it ends, and the kernel ends the pod with it. That is accepted, since nothing gets out: the network
ends with the guest. What is lost is every program of the run, the output that was not sent yet, the last count of
dropped packets, and all changed files that were not fetched before. The run ends as interrupted.

## Tests

```sh
cd guest/linux && go test -race ./internal/pod
```

The tests of the real machine (build tag `podroot`) change the network of the place they run in, so they run in a
container, as root with the four capabilities. On a Mac this starts a small VM without a network for it, from the
disk of a base image that Aviary built:

```sh
guest/linux/internal/pod/podroot/vm.sh <folder of the image>/disk.raw .build/podvm
```

[`podroot/`](podroot/README.md) says what it needs, and how to run them on a Linux. They cover the rights of the
program, the keys, the device, the routes, the packet filter, the system call filter (also that `AF_VSOCK` is
refused), terminals, signals, the owner of files, and a clone into a folder of root.

## Not finished

- What only a Kata pod can show: that its way to the node over `AF_VSOCK` is there, and closed to the program.
- The program has the same user as the process that moves files. It can stop that process, and the request then
  fails or waits until the keeper gives it up. It cannot reach the base.
- The number of dropped packets is a little too high at times: the kernel answers for closed connections of the
  link in nobody's name, and those packets count too.

## A run as root

Root can change every file of the image. So before such a program starts (`rights.go`), the guest gives up `NET_ADMIN`,
`MKNOD` and `SETPCAP` on every thread and refuses the start if any thread of the pod still has one; process 1 gives up
every right at its own start. After that the guest starts no tool of the image (`nft` is not run, so there is no packet
count) and signals go out as root. The calls are tested with a stand-in; they have not run in a container as root.
