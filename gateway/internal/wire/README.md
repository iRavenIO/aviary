# wire

The format of the control and record channels between `aviaryd` and the gateway programs. A frame is
a 4-byte big-endian length followed by one JSON envelope: version, type, body.

## What is here

| Path | Content |
|---|---|
| `frame.go`, `message.go`, `strict.go`, `limits.go` | Frames, envelopes, strict decoding, bounds |
| `control.go`, `bypass.go`, `block.go`, `browser.go` | Control messages |
| `record.go`, `event.go` | Records (with `ssh-stream` and `ssh-session`, the open SSH streams and their server's proof) and trace events |
| `secret.go` | The type that masks a secret when printed |
| `*_test.go` | Unit, fixture and fuzz tests |

## How to use it

```sh
cd gateway && go doc ./internal/wire
```

`Encode(message)`, `DecodeControl(payload)` and `DecodeRecord(payload)`. The other side of the channel
is in [daemon/aviaryd/Gateway](../../../daemon/aviaryd/Gateway).

## Depends on / used by

- Uses `internal/policy` and `internal/netcheck`.
- Used by the programs and most packages that report events or records.

## Rules here

- Decoding is strict: unknown fields, duplicate keys, wrong types, missing fields, trailing bytes
  and invalid UTF-8 are refused.
- Each side treats what it reads as untrusted; a helper that parses guest bytes may be compromised.
- A `given` slot of `injector-config` names a header and a placeholder, never a value: `av-injector`
  reads the value from a file of its pod. A frame without one is as before, which is every frame of a Mac.
- Errors never quote the bytes of a frame, so a secret cannot reach a log through them.
- Event kinds follow the [trace contract](../../../docs/trace-contract.md).

## Tests

```sh
cd gateway && go test ./internal/wire
```

Fuzz one target:

```sh
cd gateway && go test ./internal/wire -run '^$' -fuzz '^FuzzFrame$' -fuzztime 30s
```
