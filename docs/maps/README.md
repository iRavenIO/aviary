# Area maps

One map per area, so a builder finds the right file without searching. A map states only what
the files on disk show. Sources: `Package.swift`, `go.work`, `Makefile`, `project.yml`.

| Area | Folder | Targets | Test target | Test command | Map |
|------|--------|---------|-------------|--------------|-----|
| Shared kit | `shared/AviaryKit` | AviaryKit | AviaryKitTests | `swift test --filter AviaryKitTests` | `aviarykit.md` |
| Daemon: Config | `daemon/aviaryd/Config` | AviaryConfig | AviaryConfigTests | `swift test --filter AviaryConfigTests` | `daemon.md` |
| Daemon: Storage | `daemon/aviaryd/Storage` | AviaryStorage | AviaryStorageTests | `swift test --filter AviaryStorageTests` | `daemon.md` |
| Daemon: Telemetry | `daemon/aviaryd/Telemetry` | AviaryTelemetry | AviaryTelemetryTests | `swift test --filter AviaryTelemetryTests` | `daemon.md` |
| Daemon: Gateway | `daemon/aviaryd/Gateway` | AviaryGateway | AviaryGatewayTests | `swift test --filter AviaryGatewayTests` | `daemon.md` |
| Daemon: Credentials | `daemon/aviaryd/Credentials` | AviaryCredentials | AviaryCredentialsTests | `swift test --filter AviaryCredentialsTests` | `daemon.md` |
| Daemon: VM | `daemon/aviaryd/VM` | AviaryVM | AviaryVMTests | `swift test --filter AviaryVMTests` | `daemon.md` |
| Daemon: Images | `daemon/aviaryd/Images` | AviaryImages | AviaryImagesTests | `swift test --filter AviaryImagesTests` | `daemon.md` |
| Daemon: Workspace | `daemon/aviaryd/Workspace` | AviaryWorkspace | AviaryWorkspaceTests | `swift test --filter AviaryWorkspaceTests` | `daemon.md` |
| Daemon: Changes | `daemon/aviaryd/Changes` | AviaryChanges | AviaryChangesTests | `swift test --filter AviaryChangesTests` | `daemon.md` |
| Daemon: Runs | `daemon/aviaryd/Runs` | AviaryRuns | AviaryRunsTests | `swift test --filter AviaryRunsTests` | `daemon.md` |
| Daemon: Daemon | `daemon/aviaryd/Daemon` | aviaryd | AviarydTests | `swift test --filter AviarydTests` | `daemon.md` |
| CLI | `cli/aviary` | aviary | AviaryCLITests | `swift test --filter AviaryCLITests` | `cli.md` |
| App core | `apps/Aviary/Core` | AviaryAppCore | AviaryAppCoreTests | `swift test --filter AviaryAppCoreTests` | `app.md` |
| App design | `apps/Aviary/DesignSystem` | AviaryDesignSystem | AviaryDesignSystemTests | `swift test --filter AviaryDesignSystemTests` | `app.md` |
| App views | `apps/Aviary/App`, `Features` | Xcode: Aviary | AviaryAppTests (Xcode) | `make test-xcode` | `app.md` |
| Gateway (Go) | `gateway` | av-injector, av-netstack, av-proxy | go test | `cd gateway && go test ./...` | `gateway-guest.md` |
| Guest (Go) | `guest/linux` | aviary-guest, aviary-a1probe | go test | `cd guest/linux && go test ./...` | `gateway-guest.md` |
| Image builder (Go) | `imagebuilder` | avx-imagebuilder | go test | `cd imagebuilder && go test ./...` | `gateway-guest.md` |
| av-diff (Go) | `helpers/av-diff` | av-diff | go test | `cd helpers/av-diff && go test ./...` | `gateway-guest.md` |
| Sandbox profiles | `sandbox` | none (`.sb` files) | none | `tests/security/sandbox-*.sh` | `gateway-guest.md` |

Other Swift targets in `Package.swift`: `aviary-integration` (`tests/integration/runner`, test
target AviaryIntegrationRunnerTests), `AviaryTestSupport` (`tests/support`), `aviary-schemagen`
(`tools/schemagen`), `aviary-tokengen` (`tools/tokengen`).

## Whole-repo commands (from the Makefile)

- `make test-swift` runs `swift test`; `make test-go` runs `go test ./...` in each Go module
  (`gateway`, `guest/linux`, `imagebuilder`, `helpers/av-diff`, listed in `go.work`).
- `make test-xcode` runs `xcodegen generate` and `xcodebuild test` for the app's view tests.
- `make lint` runs swift format, golangci-lint and `cli-reference-check`.
- `make schemas` checks the generated config files; `make schemas-write` rewrites them.
- `make cli-reference` rewrites `docs/cli-reference.md`.
