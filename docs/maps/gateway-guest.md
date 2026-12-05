# Gateway, guest, image builder, helpers, sandbox map

Go modules listed in `go.work`: `gateway`, `guest/linux`, `imagebuilder`, `helpers/av-diff`
(`GO_MODULES` in the `Makefile`). `sandbox/` holds macOS sandbox profiles. The Swift side of
the gateway is `daemon/aviaryd/Gateway` (see `daemon.md`).

## Folders

| Folder | Holds |
|--------|-------|
| `gateway/cmd` | Three programs: `av-injector`, `av-netstack`, `av-proxy` |
| `gateway/internal` | `anthropic`, `ca`, `dnsgate`, `firewall`, `httpcanon`, `inject`, ... |
| `guest/linux/cmd` | `aviary-guest` (runs in the VM), `aviary-a1probe` |
| `guest/linux/internal` | `agent`, `clean`, `disk`, `health`, `manifest`, `proto`, ... |
| `guest/linux/packaging` | `aviary-guest.service` |
| `imagebuilder/cmd` | `avx-imagebuilder` |
| `imagebuilder/internal` | `fetch`, `netcheck`, `qcow`, `seed`, `sums`, `verify` |
| `imagebuilder/templates`, `keys` | Cloud-init templates, signing keys |
| `helpers/av-diff` | `cmd/av-diff`, `internal` (the diff helper) |
| `sandbox` | `diff.sb`, `imagebuilder.sb`, `injector.sb`, `netstack.sb`, `proxy.sb` |

The other `gateway/internal` folders: `modelcheck`, `netcheck`, `netstack`, `policy`, `proxy`,
`sniff`, `tlsmint`, `wire`. The other `guest/linux/internal` folders: `provision`, `rosetta`,
`run`, `vsock`.

## Where things are

- `gateway/internal/proxy`: the proxy (`budget.go`, `bypass.go` and others).
- `gateway/internal/policy`: `addr.go`, `host.go`, `path.go`: allow rules.
- `gateway/internal/wire`: the wire to the host. Swift side:
  `daemon/aviaryd/Gateway/GatewayWire.swift`.
- `gateway/internal/inject`, `ca`, `tlsmint`: credential injection and the CA.
- `guest/linux/internal/proto`: `bulk.go`, `control.go`: frames. Swift side:
  `shared/AviaryKit/Sources/AviaryKit/Guest`.
- `guest/linux/internal/vsock/vsock.go`: the vsock link (trust boundary).
- `guest/linux/internal/agent/agent.go`, `control.go`, `info.go`: the agent process in the VM.
- `imagebuilder/templates`: files copied into the app (the `project.yml` build script).
- `sandbox/*.sb`: copied to the app's Resources by `project.yml`; probes in
  `tests/security/sandbox-*.sh` and `tests/security/sandbox-probe`.

## How to add

A Go change in a module: edit under that module, run its tests (below), run `make build-go`
for the cross builds. A new sandbox profile: add `sandbox/<name>.sb` (the `project.yml`
script copies `sandbox/*.sb`) and a script `tests/security/sandbox-<name>.sh`.
A new guest frame: add it in `guest/linux/internal/proto` and in
`shared/AviaryKit/Sources/AviaryKit/Guest`.

## Tests

| Module | Command |
|--------|---------|
| `gateway` | `cd gateway && go test ./...` |
| `guest/linux` | `cd guest/linux && go test ./...` |
| `imagebuilder` | `cd imagebuilder && go test ./...` |
| `helpers/av-diff` | `cd helpers/av-diff && go test ./...` |
| all | `make test-go` (Go is `/opt/homebrew/bin/go`, `GOTOOLCHAIN=local`) |

Sandbox profiles: `tests/security/sandbox-diff.sh`, `sandbox-imagebuilder.sh`,
`sandbox-injector.sh`, `sandbox-netstack.sh`, `sandbox-proxy.sh`.
