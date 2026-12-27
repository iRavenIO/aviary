# Aviary

The Mac app: the window, the menu bar item and the first-launch setup. It shows the runs, their
events, their changes and the settings. It does no work of its own on a run; the daemon does.

## What is here

| Path | Content |
|---|---|
| [`App/`](App/README.md) | Entry point, menu bar item, notifications |
| [`Core/`](Core/Sources/README.md) | `AviaryAppCore`: models and daemon calls, no views |
| `DesignSystem/` | [`AviaryDesignSystem`](DesignSystem/README.md): colours, type and shared views |
| `Features/` | The screens, one folder per part of the window |
| `Resources/` | Files that go into the app bundle |
| `Tests/AviaryAppTests/` | Render tests that draw screens to pictures |
| `Info.plist` | Bundle information, including the `aviary://` URL scheme |

The screens: [Shell](Features/Shell/README.md), [Sidebar](Features/Sidebar/README.md),
[Dashboard](Features/Dashboard/README.md), [Runs](Features/Runs/README.md),
[Review](Features/Review/README.md), [Activity](Features/Activity/README.md),
[Network](Features/AllNetwork/README.md), [Context](Features/Context/README.md),
[Memory](Features/Memory/README.md), [Images](Features/Images/README.md),
[Settings](Features/Settings/README.md), [Setup](Features/Setup/README.md),
[Menu bar](Features/MenuBar/README.md), [parts they share](Features/Shared/README.md).

## How it reaches the daemon

The app keeps its own two folders, by default `~/.aviary-preview` and
`~/Library/Application Support/Aviary Preview`. `AVIARY_ROOT` and `AVIARY_DATA_ROOT` replace them;
both must be full paths. It refuses the real `~/.aviary` and `~/Library/Application Support/Aviary`.

`DaemonSupervisor` in Core writes a launchd job (launchd is the service manager of macOS) into the
configuration root and loads it. The service name comes from that root. `LiveDaemonClient` then
calls the daemon over XPC. The app also writes a wrapper for the `aviary` command to
`<root>/bin/aviary`.

## How to use it

```sh
make app
AVIARY_ROOT="$PWD/.build/trial/config" AVIARY_DATA_ROOT="$PWD/.build/trial/data" \
  .build/xcode/Build/Products/Debug/Aviary.app/Contents/MacOS/Aviary
```

This starts the app against trial folders. It loads a launchd job for them.
`make install-preview` instead replaces `/Applications/Aviary.app`.

## What is bundled

| In the bundle | Source |
|---|---|
| `Contents/MacOS/aviaryd` | [`daemon/aviaryd`](../../daemon/aviaryd/README.md) |
| `Contents/Helpers/aviary` | [`cli/aviary`](../../cli/aviary/README.md) |
| `Contents/Helpers/avx-imagebuilder` | `imagebuilder/`, built by `make build-go` |
| `Contents/Helpers/av-*` (network, diff, registry) | `gateway/`, `helpers/`, via `make build-go` |
| `Contents/Resources/guest/` | `guest/linux` binary and its service file |
| `Contents/Resources/cloud-init/`, `sandbox/` | `imagebuilder/templates/`, `sandbox/` |
| `Contents/Resources/agents/` | [`Resources/agents`](Resources/agents/README.md) |
| `Contents/Resources/hook-sets/` | [`hook-sets`](Resources/hook-sets/claude-code/README.md) |
| `Contents/Resources/rules/` | [`Resources/rules`](Resources/rules/README.md) |
| `Contents/Resources/built-in-rules/` | [`built-in-rules`](Resources/built-in-rules/README.md) |
| `Contents/Resources/geoip.bin` | Country table from the design system's asset catalog |
| `Contents/Library/LaunchAgents/` | `packaging/com.iraven.aviary.daemon.plist` |
| `Contents/Resources/LICENSE`, `NOTICE` | The repository root |

The copy step is the script "Copy Go products and templates" in [`project.yml`](../../project.yml).
The city map file `geocity.bin` is bundled only after `make geo-data`; see
[`tools/geo`](../../tools/geo/README.md).

## Rules here

- Text from a run, a VM or a file is shown as plain text.
- No test reads or writes the real Aviary folders.

## Tests

```sh
swift test --filter 'AviaryAppCoreTests|AviaryDesignSystemTests'
make test-xcode
```

`make test-xcode` runs the render tests. They compile the screens into a test bundle, open no
window, and write one PNG per screen and colour scheme to `.build/render/`. A test only checks
that a picture was drawn; a person judges how it looks. To run one suite after `make app`:

```sh
xcodebuild -project Aviary.xcodeproj -scheme Aviary -derivedDataPath .build/xcode \
  CODE_SIGN_IDENTITY=- -skipPackagePluginValidation -destination platform=macOS \
  -only-testing:AviaryAppTests/ShellRenderTests test
```
