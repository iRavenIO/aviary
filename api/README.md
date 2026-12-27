# api

The contracts by which a program outside this repository talks to Aviary. A contract here is text and data,
not code. Server and client are made to fit it, not the other way round.

## What is here

| Path | Content |
|---|---|
| [`run/`](run/README.md) | The run API: start a program in an isolated machine on a cluster, work with it, take its result and its log |

The daemon on the Mac and the app talk over XPC. That is not a contract for others and is not here.

## How to use it

Read [`run/v1/README.md`](run/v1/README.md), then check the file and its examples:

```sh
python3 api/run/v1/check.py
```

It needs PyYAML and jsonschema in that Python.

## Depends on / used by

- Depends on the [record contract](../docs/record-contract.md) and the
  [policy contract](../docs/policy-contract.md). It repeats neither.
- [`go/core`](../go/core/runapi/README.md) serves a part of the run API, and [`go/client`](../go/client/README.md) calls it.

## Rules here

- One file for each API, `openapi.yaml`. What it cannot describe stands beside it in words.
- An example is checked by a program, or it is not in the directory.
- No example holds a real secret, a real host or a real person.

## Not finished

- A preview: no server serves every call yet.
