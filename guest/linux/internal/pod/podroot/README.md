# podroot

Runs the tests of [`pod`](../README.md) that need a real Linux: rights, keys, routes, packet filter, system call
filter, terminals, signals, and the owner of files. They change the network of the place they run in, so they run in
a container.

## What is here

| Path | Content |
|---|---|
| `container.sh` | Runs the tests in containers on a Linux with Podman, as root |
| `vm.sh` | Runs `container.sh` in a small VM on a Mac, then the tests of a whole run in containers ([`go/together`](../../../../../go/together/README.md)) |
| `vm.swift`, `vm.entitlements` | The program that boots the VM: 2 processors, 2 GB, no network |
| `boot.py` | Lets the copy of a built disk run one script at its start and power off |

## How to use it

On a Mac with Xcode's tools, Go, 12 GB of free disk and a base image that Aviary built:

```sh
guest/linux/internal/pod/podroot/vm.sh <folder of the image>/disk.raw .build/podvm
```

The tests run three times:

| Container | What a pass means |
|---|---|
| The four capabilities, the runtime's own system call filter | Everything works as in the pod |
| The same without that filter | The guest's own filter is enough |
| An ordinary container | `TestTheProgramInAPod` expects one thing: making `/dev/net/tun` is refused, and no network is built. The other tests are the same |

It prints a line for each test. The whole console is in `.build/podvm/console.log`. On a Linux, as root:

```sh
cd guest/linux && CGO_ENABLED=0 GOOS=linux go test -c -tags podroot -o pod.test ./internal/pod
sudo internal/pod/podroot/container.sh pod.test
```

## Depends on / used by

- `vm.sh` needs the packages of an Aviary base image: `podman`, `iproute2`, `nftables`, `git`, `ca-certificates`,
  `perl`, `bash`. Nothing is downloaded: the container's image is made of the VM's own programs.
- Used by hand. No gate runs it.

## Rules here

- The disk of an image is only copied. The copy, the seed and the keys of the VM are removed at the end.
- No daemon, no Keychain, no network, no installed Aviary.
- A test that did not run counts as failed.

## Not finished

- The way from a Kata pod to its node over `AF_VSOCK`: here only the refusal to the program is shown.
