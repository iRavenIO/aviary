# session

The connection to a core: TLS 1.3 with a hybrid group, in which both ends prove a key. A keeper and a client of a run
use it. `doc.go` says how the two ends know each other.

| File | Content |
|---|---|
| `session.go` | `NewKey`, `PinOf`, and the one set-up of TLS |
| `server.go` | `Prover`: the core's side, with the signed proof as the first answer. `Limit`: a listener with a ceiling |
| `client.go` | `Client`: the other side. It sends nothing before the core has proved itself |

```sh
cd go/core && GOWORK=off go test ./session/
```
