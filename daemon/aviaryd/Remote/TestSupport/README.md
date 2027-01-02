# TestSupport

A cluster that a test plays, for the tests of [`Remote`](../README.md) and of
[the service for cluster runs](../../Daemon/Service/Cluster/README.md). No product links it.

## What is here

`FakePlace.swift` has:

- `FakePlace`: a helper with a cluster behind it. It answers each request at once and keeps what it was asked.
- `MemoryPlaceKeys`: the keys of the places, in memory and not in the Keychain.
- `writePlaceFile`: a place file with made-up certificates.

## How to use it

```swift
let place = FakePlace()
// … start a run through it …
#expect(place.bodies("create").count == 1)
```

## Depends on / used by

`AviaryRemote`. Used by `AviaryRemoteTests` and `AviarydTests`.

## Rules here

- It has made-up values only and opens no connection.
- It follows [the protocol of `av-remote`](../../../../go/client/internal/remote/SPEC.md). A change there comes here too.
