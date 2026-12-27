# runkey

What a core says about the public keys of a run, and the identity of a core that a client pins. A client uses it
before it seals a secret to a run: without it a relay could put its own key in between. The form is in section 7 of
[`../SPEC.md`](../SPEC.md).

## What is here

| Name | Content |
|---|---|
| `Identity`, `ReadIdentity`, `Identity.Fingerprint` | The seal keys of a core, and the one text that stands for them |
| `Statement`, `Sign`, `Open` | The signed statement: run, number of the keeper, end, keys |
| `Key` | One key, for secrets or for the session |

## How to use it

```go
identity, err := runkey.ReadIdentity(text, pinned) // pinned: from the configuration of the place
statement, err := runkey.Open(signed, runkey.Want{Run: run, Keys: record.KeysOf(identity.Keys...), Now: time.Now()})
```

## Depends on / used by

- [`go/record`](../../record/README.md) for the signatures and the strict reader.
- [`go/core`](../README.md) signs. A client of a run opens.

## Rules here

- Both signatures are asked for, always.
- An identity without the pinned fingerprint is refused, and so is an empty fingerprint.
- A key has one use, and each use has one algorithm.

## Tests

```sh
cd go/core && GOWORK=off go test ./runkey/
```
