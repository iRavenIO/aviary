# Geo

Says which country an IP address is in, from a table made offline.

## What is here

| File | Content |
|---|---|
| `GeoTable.swift` | Reads the table and looks an address up |

## How to use it

```swift
let table = GeoTable(data: data)          // nil when the data is not a table
let address = GeoAddress.parse("192.0.2.1")
```

## Depends on / used by

Used by the daemon (`run.network.blockCountries`) and the app's map. The table comes from
[`tools/geo`](../../../../../tools/geo/README.md).

## Rules here

- The data is DB-IP Lite; see `tools/geo/README.md` for the source and licence.

## Tests

```sh
swift test --filter AviaryKitTests
```
