# event-vectors

Frames of the gateway helpers and the event rows the Mac writes for them.
[`go/events`](../../../go/events/README.md) must give the same rows, byte for byte in canonical JSON.

## What is here

| File | Content |
|---|---|
| `cases.json` | Cases, written by hand: the record frames of one run, in order |
| `rows.json` | Each case's rows and the number of captured parts dropped, written by `EventVectorTests` in `daemon/aviaryd/Gateway/Tests` |

## How to use it

```sh
AVIARY_WRITE_VECTORS=1 swift test --filter '^AviaryGatewayTests\.EventVectorTests/'
```

## Rules here

- Never edit `rows.json` by hand.
- The rows of losses that the sink writes on its own timer carry the time of the clock and are left out.
