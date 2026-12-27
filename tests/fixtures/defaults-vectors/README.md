# defaults-vectors

What the Swift code reads from [`shared/defaults`](../../../shared/defaults/README.md) and the country
table: the built-in trees for three sizes of memory, the profiles, the file lists, some lookups and the
blocked ranges. [`go/defaults`](../../../go/defaults/README.md) must give the same.

## What is here

`built-in.json`, written by `DefaultsVectorTests` in `daemon/aviaryd/Config/Tests`.

## How to use it

```sh
AVIARY_WRITE_VECTORS=1 swift test --filter '^AviaryConfigTests\.DefaultsVectorTests/'
```

## Rules here

- Never edit the file by hand. A change of a value shows here; review it.
