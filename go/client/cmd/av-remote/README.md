# av-remote

The helper with which the daemon on a Mac uses the runs of a cluster: it creates and follows them, connects a terminal, seals
secrets, takes the result and checks the log. A person has [`aviary-run`](../aviary-run/README.md) for this.

`main.go` reads the two arguments and opens the inherited socket. The work is in
[`internal/remote`](../../internal/remote/README.md), the protocol in its [`SPEC.md`](../../internal/remote/SPEC.md).

## How to use it

`make build-go` builds it into `.build/go/av-remote`. The daemon starts it under
[`sandbox/remote.sb`](../../../../sandbox/README.md):

```sh
sandbox-exec -D HELPER=<av-remote> -D HELPER_DIR=<its folder> -D FOLDER=<folder> [-D RELAY=localhost:<port>] -f remote.sb \
  <av-remote> --socket-fd 3 --folder <folder>
```

It cannot be used from a shell, since it needs the socket.

## Rules

- No key, token or secret in an argument, the environment or the log.
- It reads no kubeconfig and no file but those in its folder. The daemon gives it the place as text.

## Tests

```sh
cd go/client && GOWORK=off go test ./internal/remote
bash tests/security/sandbox-remote.sh
cd go/together && GOWORK=off go test -run HelperOfTheMac .
```

## Not finished

`project.yml` puts it into the app, and [`daemon/aviaryd/Remote`](../../../../daemon/aviaryd/Remote/README.md) can start it. No
command of the daemon does so yet.
