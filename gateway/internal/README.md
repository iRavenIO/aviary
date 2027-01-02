# internal

The packages of the gateway. Go lets only code inside `gateway/` import them.

## What is here

| Path | Content |
|---|---|
| `proxy/`, `inject/`, `netstack/`, `regcache/` | The bodies of the four programs |
| `policy/`, `netcheck/`, `firewall/`, `dnsgate/` | What may be reached |
| `httpcanon/`, `sniff/`, `ca/`, `tlsmint/` | Reading streams and ending TLS |
| `modelcheck/`, `anthropic/`, `openai/`, `streamread/`, `fold/` | Model API traffic |
| `passfd/`, `nodump/` | A stream handed on with its descriptor; no memory with a key in a file |
| `podmode/`, `pairsock/`, `confine/` | The start in a cluster's keeper pod: named sockets and a system call filter |
| `wire/` | The channel format between the daemon and the programs |
| `standin/` | A stand-in model server for the integration runner; in no product build |
| `.gitkeep` | Empty placeholder file |

## How to use it

Each directory has its own README. The [gateway README](../README.md) has the map. To read
a package's API:

```sh
cd gateway && go doc ./internal/policy
```

## Depends on / used by

- Used by `cmd/` only. `netstack/netstacktest` is for tests.

## Rules here

- The security rules of the module are in the [gateway README](../README.md).
- `netcheck` is a copy of the image builder's package and must stay identical.

## Tests

```sh
cd gateway && go test ./internal/...
```

`proxy/` holds long streaming tests.
