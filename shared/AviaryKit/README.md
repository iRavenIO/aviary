# AviaryKit

The words both sides of every connection must agree on: the XPC protocol and its types, the guest
messages, the models, the error type and the event records. The guest (Go, in `guest/linux`) does
not link this library; it follows the same rules, bound by shared fixtures.

## What is here

| Path | Content |
|---|---|
| [`Sources/AviaryKit/`](Sources/AviaryKit/README.md) | The library |
| `Sources/AviaryKit/Generated/` | Types generated from `schemas/`; do not edit |
| `Tests/AviaryKitTests/` | Tests, including the protocol fixtures |

## Who uses it

`AviaryConfig`, `AviaryStorage`, `AviaryTelemetry`, `AviaryGateway`, `AviaryCredentials`,
`AviaryVM`, `AviaryImages`, `AviaryWorkspace`, `AviaryChanges`, `AviaryRuns`, `aviaryd`, `aviary`
and `AviaryAppCore` (see [`Package.swift`](../../Package.swift)), and the app target.

## The two protocol numbers

| Number | Defined in | Rule |
|---|---|---|
| XPC (app, `aviary`, daemon) | `ProtocolVersion.current` | Both sides must be equal |
| Guest (host and VM) | `GuestProtocol.current` | Guests from `oldestAccepted` work |

The files are `Sources/AviaryKit/XPC/ProtocolVersion.swift` and
`Sources/AviaryKit/Guest/ControlMessage.swift`. The guest's own number is `ProtocolNumber` in
`guest/linux/internal/proto/limits.go`.

## Add an XPC field or call

1. Put the type or field in the file of its area in `Sources/AviaryKit/XPC/`.
2. A new call also goes into `AviaryDaemonProtocol.swift` and `DaemonConnection.swift`, and is
   served in `daemon/aviaryd/Daemon/Service`.
3. Raise `ProtocolVersion.current`, add a line to its comment, and change the number in
   `Tests/AviaryKitTests/ProtocolVersionTests.swift`.
4. Add the coding test to the `XPC*Tests.swift` or `*TypesTests.swift` file of the area.
5. Extend the fake daemons of `cli/aviary/Tests` and the app's client protocol.

## Add a guest message

1. Write it on the Swift side in `Sources/AviaryKit/Guest/` and on the Go side in
   `guest/linux/internal/proto/`.
2. Add cases to `tests/fixtures/vsock/cases.json` with their `.hex` and `.json` files. Both the
   Swift tests (`Guest*Tests.swift`) and the Go test `fixtures_test.go` read them.
3. Raise `GuestProtocol.current` and Go's `ProtocolNumber`, add a `first...Protocol` constant,
   and let the host send the message only to a guest that has it.

A change of the guest binary makes every base image out of date, because the image key holds its
digest (see the comment at `APP_VERSION` in the [`Makefile`](../../Makefile)).

## Add a setting

There is one source: the JSON schemas in `schemas/`. Title, group and help are `x-aviary-title`,
`x-aviary-group` and `x-aviary-help`.

```sh
make schemas-write
make schemas
```

`make schemas-write` writes `Generated/ConfigTypes.swift` and the daemon's schema checks;
`make schemas` fails while they differ. A key of the run's Settings tab also needs a case in
`RunSettingKey` (`XPC/SettingsTypes.swift`) and its kind and unit in `XPC/SettingKeyTable.swift`.

## Tests

```sh
swift test --filter AviaryKitTests
cd guest/linux && go test ./internal/proto
```
