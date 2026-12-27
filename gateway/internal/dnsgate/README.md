# dnsgate

The DNS of `av-netstack`. It gives each name a synthetic address from a private pool and keeps the
table that maps the address back to the name.

## What is here

| Path | Content |
|---|---|
| `dnsgate.go` | The table, the rate limiter and the `Gate` that answers queries |
| `dnsgate_test.go`, `blocked_test.go`, `blocklist_open_test.go` | Tests, one set per network mode |

## How to use it

```sh
cd gateway && go doc ./internal/dnsgate
```

`New(now)` gives the `Gate`; `cmd/av-netstack` installs it in the stack.

## Depends on / used by

- Uses `internal/policy` and `github.com/miekg/dns`.
- Used by `internal/netstack` and `cmd/av-netstack`.

## Rules here

- No query ever leaves the Mac. The package has no resolver and no network access.
- An A query for a valid name gets an address, also for a blocked name; `av-proxy` refuses later.
    In mode `blocked` only the agent's own names are answered.
- AAAA gets an empty answer: the VM has no IPv6. Other types get an empty answer and are recorded.
- The table is bounded. When full, a new name gets SERVFAIL, and no address is reused.
- A name that is not a valid host name, and `localhost`, get NXDOMAIN.

## Tests

```sh
cd gateway && go test ./internal/dnsgate
```

Fuzz one target:

```sh
cd gateway && go test ./internal/dnsgate -run '^$' -fuzz '^FuzzAnswer$' -fuzztime 30s
```
