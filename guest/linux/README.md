# linux

`aviary-guest` is the guest agent of a Linux VM. It runs as root under systemd. In a build VM it runs
the provisioning steps of an image; in a run VM it mounts the share and starts the coding agent as an
unprivileged user. In a pod of a cluster it is the first process, with a mode of its own
([`internal/pod`](internal/pod/README.md)); the rest of this page is about VMs.

## From boot to the end of a run

1. systemd starts the binary ([`packaging`](packaging/README.md)). It grows the root disk, registers
   Rosetta when the VM has its share, and links `aviary-request` and `aviary-sift` in `/usr/local/bin`.
2. It listens on its vsock ports. `aviaryd` connects in; only the host's CID is accepted.
3. It says hello with its protocol number, then sends a heartbeat every 2 seconds.
4. The first message decides the kind of VM: `configureBuild` or `configureRun`.
5. A build VM runs `provisionStep` messages, collects the manifest, cleans the disk and powers off.
6. A run VM sets up the project, the home files and the CA, then starts the agent and relays its terminal.
7. At the end of a run the host asks for a flush and may collect the agent's saved state.

## How it talks to the daemon

Over vsock, in frames: a length, a type byte and a payload. The control and events channels carry one
JSON message per frame. The protocol number is `ProtocolNumber` in
[`internal/proto/limits.go`](internal/proto/limits.go), 17 today. The ports are in the same file.

## Subcommands

The binary takes these; with no argument it is the guest agent.

| Subcommand | Job |
|---|---|
| `--version` | Prints the name and version |
| `--pod` | The guest in a pod, as process 1. It starts `--pod-guest`, `pod-launch` and `pod-files` itself |
| `hook cap-output` | Saves a long command output to a file and returns a short form |
| `hook cap-effort` | Lowers the effort of a subagent call to medium |
| `hook read-gate` | Refuses a whole-file read of a large text file |
| `hook sift --level cap\|smart` | Shortens a command's output after it ran (Claude Code) |
| `hook sift-rewrite` | Rewrites a command before it runs so Sift can shorten it (Codex) |
| `hook report-mode` | Reports the agent's permission mode to the guest agent |
| `request` | Asks the person for access; installed as `aviary-request` |
| `context-read` | The unprivileged child that lists or reads context files |
| `sift recall <id>` | Prints output that Sift stored; installed as `aviary-sift` |
| `sift run -- program args` | Runs a program and shortens its output |

## Packages

| Package | Job |
|---|---|
| [`cmd/aviary-guest`](cmd/aviary-guest/README.md) | The program |
| [`cmd/aviary-a1probe`](cmd/aviary-a1probe/README.md) | A security test program |
| [`internal/`](internal/README.md) | All other packages, one line each there |
| [`packaging/`](packaging/README.md) | The systemd unit and its test |

`tools.go` has the build tag `tools` and only pins modules in `go.mod`.

## How to use it

```sh
make build-go                     # from the repository root; target Linux Arm64
cd guest/linux && go test ./...   # runs on a Mac
```

Files with a `linux` build tag (named `*_linux.go`, and `cmd/aviary-a1probe/main.go`) build only for
Linux. Their tests do not run on a Mac. Files tagged `!linux` or `unix` stand in for them there.

## Depends on / used by

- [`go/link`](../../go/link/README.md) of this repository, through a `replace` in `go.mod`.
- `github.com/mdlayher/vsock`, `golang.org/x/net` and `golang.org/x/sys` (`go.mod`).
- The image builder installs the binary; `aviaryd` talks to it.

## Rules here

- Everything from the host is read as hostile input.
- The guest listens; the host connects in. Every channel port is below 1024, so only root can bind it.
- Hooks, `request`, `sift` and `context-read` run as the agent's user. They are matched before any setup
  that needs root.
- Nothing on the share changes its owner or mode.
