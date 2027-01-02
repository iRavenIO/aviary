# run

The run VM's part of the guest: it mounts the share, binds the project and the VM-local folders,
writes the agent's home files, starts the agent as the unprivileged user and relays its terminal.

## What is here

| Path | Content |
|---|---|
| `run.go`, `configure.go`, `env.go`, `process.go` | The runner, setup, environment and agent process |
| `homefiles.go`, `homemerge.go`, `homeseed.go`, `systemfiles.go`, `walk.go` | Files the host writes into the home and `/etc` |
| `hub.go`, `input.go`, `pty_linux.go`, `shell*.go` | Terminals of the agent and of shells |
| `protect*.go`, `desktopwatch.go` | Protected paths of a Direct mount run |
| `root*.go`, `accessrequests.go` | Requests for access and root |
| `containers*.go`, `usermanager.go` | Rootless Podman, and containers off |
| `forward.go`, `flush*.go`, `session.go` | Port forwarding, checkpoint flush, killing a session |
| `agentstate.go`, `catrust.go`, `mcp*.go` | Saved state, CA variables, MCP token scrub |
| `context*.go`, `modereport.go`, `siftreport*.go` | Context reads and reports from hooks |
| `gitconfig.go` | The rewrite of GitHub's SSH remotes to HTTPS in `/etc/gitconfig`, only in a run without the SSH agent socket |
| `sshlisten.go` | The same socket in a pod, where a request waits without a limit while the one who asked is there |
| `sshagent.go` | The SSH agent socket, which carries agent messages to the host |
| `*_linux.go`, `*_other.go`, `*_darwin.go` | Kernel work and its stand-ins |

## How to use it

```sh
cd guest/linux && go doc ./internal/run
```

Everything that touches the kernel sits behind `Host`, `Terminals` and `Spawner`.

## Depends on / used by

- Uses `proto`, `hook`, `clean`, `siftreport`, `sshgate` and `golang.org/x/sys/unix`.
- Used by `agent` and `cmd/aviary-guest`.

## Rules here

- This code runs as root and starts a program that is not trusted.
- The agent inherits descriptors 0, 1 and 2 and no other.
- Paths the host chooses for the home never leave the home.
- Nothing on the share changes its owner or mode.
- A disk can boot again: VM-local folders are named after their path, and system
  files of an earlier run that are no longer sent are removed.
- The SSH agent socket `/run/aviary/ssh-agent.sock` exists only when `configureRun` sets `sshAgent`.
  Only the agent's user may use it. It forwards only "list keys" and "sign", at most four at a time,
  and holds no key.
- Containers off takes away the container programs and the user id ranges.

## Tests

```sh
cd guest/linux && go test ./internal/run
```

The tests of the `*_linux.go` files run only on Linux.
