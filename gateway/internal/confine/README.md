# confine

The system call filter a helper puts on itself in a cluster run's keeper pod. It lists what is allowed
and refuses the rest, so `av-netstack` and `av-proxy` cannot open a network connection.

## What is here

| Path | Content |
|---|---|
| `lists.go` | The list of each helper, every call with its reason, and the call numbers |
| `program.go` | Turns a list into a filter program for amd64 or arm64 |
| `apply_linux.go`, `apply_other.go` | Puts the filter on every thread; refuses on another system |
| `cgo_on_linux.go`, `cgo_off_linux.go` | Whether the build uses the C library, which the lists do not cover |
| `confine_test.go` | Runs the filters in an interpreter, for both processors, on any machine |
| `confine_linux_test.go` | A program that closes itself in and tries each forbidden thing |

## How to use it

```sh
cd gateway && go doc ./internal/confine
```

A helper calls `Apply` once, after it has opened its sockets and read its files.

## Depends on / used by

- Uses `golang.org/x/net/bpf` and `golang.org/x/sys/unix`.
- Used by [podmode](../podmode/README.md). Not used on a Mac, where the
  [sandbox profiles](../../../sandbox/README.md) do this work.

## Rules here

- A call that is not listed fails with EPERM. A call of another processor mode ends the process.
- `SECCOMP_FILTER_FLAG_TSYNC` sets the filter on all threads or on none. The kernel gives each later
  thread the filter of the one that starts it.
- No list holds `seccomp`, `prctl`, `execve`, a new process or `io_uring`.
- `av-netstack` has no `recvmsg`, so nobody can hand it a socket that leads outside.
- A new entry needs a reason. The lists come from reading the source of Go 1.27 and of the helpers;
  look at them again when the Go version changes.
- Helpers for a pod are built with `CGO_ENABLED=0`.

## Tests

```sh
cd gateway && go test ./internal/confine
```

The Linux tests have not run yet. Build them on any machine, copy the file to a Linux VM or pod, and
run it as an ordinary user:

```sh
cd gateway && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go test -c -o ../.build/confine.test ./internal/confine
./confine.test -test.v
```

Not finished: no helper has run under its own list with real traffic, so a list may lack a call.
