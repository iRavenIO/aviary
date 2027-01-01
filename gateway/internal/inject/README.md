# inject

The body of `av-injector`: the only gateway process that holds real credentials and the only one that
dials the real network. One process serves one run.

## What is here

| Path | Content |
|---|---|
| `inject.go` | `Config`, `Server`, limits, control messages |
| `exchange.go`, `slots.go` | One request and its upstream connection; credential slots |
| `keyask.go` | The question to the person before a key of theirs is used |
| `given.go` | The slots whose values come from files of the keeper pod, on a cluster |
| `clone.go` | The login of the run's own clone of a private repository, on a cluster |
| `mask.go` | Masks secrets in answers |
| `firewall.go`, `bypass.go`, `loopback.go` | Address checks, relay of bypass and SSH streams, forward to the Mac |
| `browser.go`, `site.go` | Cookie and password swap of the agent browser |
| `*_test.go` | Unit tests, grouped by topic |

## How to use it

```sh
cd gateway && go doc ./internal/inject
```

`New(cfg)` and `Server.Run(control, streams)`; `cmd/av-injector` is the caller.

## Depends on / used by

- Uses `proxy` (header and channel), `httpcanon`, `policy`, `netcheck`, `firewall`, `wire` and
  `golang.org/x/net/publicsuffix`.
- Used by `cmd/av-injector`.

## Rules here

- It trusts nothing from `av-proxy`: it decodes the header strictly, reads the request again,
  decides it again and refuses any difference.
- An SSH stream is decided again and relayed unread; no key or other secret is added.
- A secret goes into a request only when its own decision names the slot, the scheme is https and
  the host equals the slot's host.
- The login of a clone is the one secret that a request does not ask for with a placeholder. It goes only into a
  `GET …/info/refs?service=git-upload-pack` and a `POST …/git-upload-pack` that a rule of the clone allows by itself,
  and is wiped when that rule is taken away.
- A given slot of the config frame has its value in `Config.Given`. A missing, extra or bad value stops the start;
  after that it is a slot like any other. A Mac has none.
- It dials through the address guard and verifies the server certificate against the system roots.
- What the VM sees of an answer never tells how much of a guessed key is right. When the first 8 bytes of a secret show,
  in any form, `mask.go` stars on to the end of that token, whether the rest matches or not, across reads and frames and
  in headers. A secret with other than token bytes, such as a password with a comma, is starred for a fixed length. What
  a read holds back depends on the kind of its last bytes, not on the secret, and is sent after 100 ms at most
  (`maskPause`). So a key that comes with a pause in it can show up to 7 of its first 8 bytes, as one split over WebSocket
  frames can. A program in the run can bring such a pause about by reading slowly. Two things wait past the pause: a value
  of the agent browser, until it is whole or cannot be one, and, while the run holds a card number, 8 or more digits at the
  end, until another byte follows or the card is complete.
  In a WebSocket the stars go on over messages, so text at the start of the next message may be starred.
  Only a whole value of the agent browser
  gives itself away, since it becomes what the VM holds for it. A change here needs `mask_oracle_test.go` and
  `mask_pause_test.go`.
- Secrets never reach a log line, an error, a record or a byte written back
  ([ADR 0009](../../../docs/adr/0009-agent-browser-cookies-in-gateway.md) for the
  browser).

## Tests

```sh
cd gateway && go test ./internal/inject
```
