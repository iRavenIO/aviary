# Daemon

The target `aviaryd` itself: the command line, the startup and stop order, and the XPC service.

## What is here

| Path | Job |
|---|---|
| `main.swift` | Signals, then the foreground runner |
| `ForegroundCommands.swift` | Argument parsing, image and base builds, exit statuses |
| [`Service/`](Service/README.md) | `aviaryd serve` and the API |
| [`Tests/`](Tests/README.md) | Tests |

## How to use it

```sh
swift build --product aviaryd
"$(swift build --show-bin-path)/aviaryd" --version
```

The commands are `image build`, `base build`, `serve` and `--version`.

## Depends on / used by

- Sits on all the libraries of `daemon/aviaryd` ([`Package.swift`](../../../Package.swift)).
- Started by launchd, or by hand and by the integration runner for a foreground build. The app and
  the CLI call its XPC service.

## Rules here

- A Release build refuses the Debug options `--root`, `--data-root`, `--guest-binary` and
  `--app-contents`.
- Only one daemon may hold a data folder. A second one exits with status 75.
- SIGINT, SIGTERM and SIGHUP stop cleanly: builds are cancelled and active runs end as Interrupted.

## Tests

From the repository root:

```sh
swift test --filter '^AviarydTests\.'
```
