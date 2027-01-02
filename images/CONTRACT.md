# The image contract, version 1

What the image of a run on a cluster must hold and must not hold. [`check.py`](check.py) reads an
image as an OCI layout folder and says each thing that breaks it. A company that builds on the
base image keeps to this contract.

The guest program does not check the contract at start yet. That is not part
of these files.

## Platform and configuration

| Item | Rule |
|---|---|
| Platform | `linux/arm64` or `linux/amd64` |
| Starts as | root; the guest program drops to `agent` |
| Entry point | `/usr/local/libexec/aviary-guest` |
| Label `com.iraven.aviary.image.contract` | `1` |
| Label `com.iraven.aviary.image.kind` | `base` or `agents` |
| Label `com.iraven.aviary.image.agents` | With kind `agents`: the program names, with commas |
| Labels `org.opencontainers.image.version`, `.licenses` | Set |

## Users

- `agent`: uid 1000, gid 1000, home `/home/agent`, shell `/bin/bash`.
- No other user has uid 0 (except root) or uid 1000.
- No account has a usable password.
- `agent` has no standing sudo rights: not in `sudo`, `admin`, `wheel` or `root`, no sudoers rule.

## What it holds

| Path | What |
|---|---|
| `/bin/sh`, `/bin/bash` | A shell |
| `/usr/bin/sudo` | The real sudo |
| `/usr/local/bin/sudo` | The sudo front, which asks the person first |
| `/usr/local/libexec/aviary-guest` | The guest program |
| `/usr/local/bin/aviary-request`, `aviary-sift` | Links to the guest program |
| `/etc/ssl/certs/ca-certificates.crt` | The certificate store |
| `/etc/aviary/image.json` | `{"imageId": "..."}` |
| `/usr/local/bin/<agent>` | With kind `agents`, one program for each name in the label |
| `/usr/share/licenses/<agent id>/` | With kind `agents`, in an image for everybody: the licence of each program |

Every program above, and each folder over it, belongs to root and nobody else can write it.

## What it must not hold

- A setuid or setgid file other than the real sudo. No file capabilities.
- A device, a pipe or a socket.
- A secret: SSH host keys or private keys, sign-in files in a home folder, a private key in
  `/etc`, `/root`, `/home` or `/usr/local`, a secret in the environment or in the history.
- Package manager state: the lists and caches of `apt`. The list of installed packages stays.
- A path that is absolute or has `..`, a relative link that leaves the tree, a file written
  through a link.

## What a run may have, by level

One image serves every level. What the program may do is given by the operator, not by the image: an image that needs more
than its level gives does not work there, and nothing is added for it.

| | `container` | `sandbox` | `vm` | `vm`, with `root: allow` and a run that asks for root |
|---|---|---|---|---|
| What stands between the program and the node | The kernel of the node, shared | Not built yet | A kernel of its own | A kernel of its own |
| User of the program | `agent` | | `agent` | root |
| Capabilities of the program | None | | None | `CHOWN`, `DAC_OVERRIDE`, `FOWNER`, `FSETID`, `SETFCAP`, `KILL`, `SETUID`, `SETGID` |
| File system of the image | Read only | | Read only | Writable |
| Writable folders | `/workspace`, `/home/agent`, `/tmp`, `/run` | | The same | All |
| Installing packages with `apt` | No | | No | Yes |
| Building a container image | No | | No | Only with a tool that mounts nothing and makes no namespace |

- **Root is the choice of the installation.** `root` in the ClusterPolicy is `never` unless somebody writes `allow`.
- **No level gives a privileged pod**, `SYS_ADMIN`, a mount, a device of the node, a folder of the node, or its network, and
  none switches off the filter of system calls. So Docker, BuildKit and `buildah` do not work as they are. At `container` this
  stays so: there they would need the kernel that other pods share.
- **The network is the same at every level.** Before a program starts as root, the guest program gives up `NET_ADMIN`, `MKNOD` and
  `SETPCAP` for the whole pod, so root cannot change the filter or the tunnel of its machine. Outside it, the rules of the
  cluster let the machine reach its keeper and nothing else.
- The level `vm` was not tested on a cluster yet. `TestClusterRootInAMachine` in
  [`go/together`](../go/together/README.md) is the test for it.

## Size

| Limit | Value |
|---|---|
| One file | 1 GiB |
| All layers unpacked | 4 GiB |
| Entries | 500 000 |

## Limits of the check

- Secrets are found by path, name and the header of a private key in files up to 64 KiB. A
  secret written another way is not found.
- Layers must be `tar` or `tar+gzip`. A `zstd` layer is refused.
