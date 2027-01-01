# gateway

The network gateway of Aviary, written in Go. All traffic of a run's VM goes through it. The daemon
(`aviaryd`) starts the programs on the Mac, each under its own sandbox profile.

## What is here

`go.mod` and `go.sum` pin the module. The programs are in [`cmd/`](cmd/README.md) and the
packages in [`internal/`](internal/README.md). [`pod/`](pod/README.md) is what the keeper of a run on a cluster uses. The packages:

| Package | Job |
|---|---|
| `anthropic` | Turns Anthropic Messages traffic into trace events |
| `ca` | Makes and loads the run CA |
| `confine` | The system call filter of a helper in a cluster's keeper pod |
| `dnsgate` | Synthetic DNS |
| `firewall` | Block list by address and country |
| `fold` | Replaces finished turns of a model request with a digest |
| `httpcanon` | Canonical HTTP reading and writing |
| `inject` | The body of `av-injector` |
| `modelcheck` | Request schema and foreign credential checks |
| `netcheck` | The dial guard |
| `netstack` | The body of `av-netstack` |
| `netstack/handoff` | Passes a TCP stream from `av-netstack` to `av-proxy` |
| `netstack/netstacktest` | A test guest for the network stack |
| `openai` | Turns OpenAI Responses traffic into trace events |
| `pairsock` | Named sockets between the parts of a keeper pod |
| `podmode` | The start of a helper in a keeper pod |
| `policy` | The network policy engine |
| `proxy` | The body of `av-proxy` |
| `regcache` | The body of `av-registry` |
| `sniff` | Identifies a stream from its first bytes |
| `standin` | A stand-in model server for the integration runner; in no product build |
| `streamread` | Bounded JSON and server-sent events readers |
| `tlsmint` | Leaf certificates from the run CA |
| `wire` | Frames between `aviaryd` and the helpers |

## How to use it

Three programs make up the gateway of one run:

| Program | Job |
|---|---|
| `av-netstack` | The VM's network: ARP, DHCP, synthetic DNS, TCP hand-off |
| `av-proxy` | Ends TLS, reads HTTP, applies the policy, checks model requests, records |
| `av-injector` | Holds the real credentials; the only one that dials the network |

A fourth program, `av-registry`, is a container image cache that serves all runs.

How a request goes from the VM to the internet:

1. The guest asks DNS for a name. `av-netstack` answers with a synthetic address and sends no
   query anywhere.
2. The guest opens a TCP stream to that address. `av-netstack` hands the stream and the name to
   `av-proxy`.
3. `av-proxy` sniffs the first bytes. For TLS it presents a leaf signed by the run CA.
4. `av-proxy` reads the request into one canonical form and decides it with the policy. A model API
   request is also checked against its schema.
5. An allowed request goes to `av-injector` over a new socket pair.
6. `av-injector` reads and decides it again, puts the secret in, checks the real address, verifies
   the server's certificate and dials.
7. The answer comes back the same way, with every secret of the run masked.

Exceptions: a host on the TLS bypass list is relayed without ending TLS, SSH on
port 22 is relayed unread and recorded as metadata only, and `registry.aviary.internal`
goes to `av-registry` on the Mac.

Build from the repository root (into `.build/go`), and lint:

```sh
make build-go
cd gateway && golangci-lint run
```

The lint settings are in [.golangci.yml](../.golangci.yml).

## Depends on / used by

- Uses `github.com/containers/gvisor-tap-vsock`, `gvisor.dev/gvisor`, `github.com/miekg/dns`,
  `github.com/klauspost/compress`, `github.com/andybalholm/brotli` and
  `golang.org/x/net`; the full list is in `go.mod`.
- Used by the daemon, which starts the programs (see [daemon/aviaryd/Gateway](../daemon/aviaryd/Gateway)),
  and by the app build, which copies them into the bundle (`project.yml`).

## Rules here

These hold in the whole module.

- Every byte from the guest and from an upstream server is untrusted. What a parser cannot read
  exactly, it refuses.
- Secrets reach `av-injector` in a control frame only. They are never on a command line, in the
  environment, in a file, in a log or in a record.
- Only `av-injector` dials the internet for a run. `av-netstack` and `av-proxy` dial nothing.
  `av-registry`, which serves all runs, dials the image registries itself.
- The proxy and the injector decide each request independently with the same policy code; the
  injector refuses when the two differ.
- The run CA key stays in the memory of `av-proxy`.
- A path with an encoded slash passes only when both readings get the same decision.
- A request body is changed only by the turn fold, which is off unless a person turns it on.
- When the daemon cannot write an event it stops reading the helpers' record channels and pauses
  the VMs ([ADR
  0010](../docs/adr/0010-local-log-record-format.md)).
- The sandbox profiles are in [sandbox](../sandbox).

## Tests

```sh
cd gateway && go test ./...
```

`internal/proxy` holds long streaming tests, so this takes a while.
