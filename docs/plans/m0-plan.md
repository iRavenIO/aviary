# Aviary M0 build plan

Date: 14 November 2026. Status: plan of record for M0, kept by the managing session. Tasks 1 to 24 are built and pass (14 November 2026); task 25 (three package downloads) waits for the owner's yes, and tasks 26 to 31 follow it.

The specification text referred to as `spec.txt` is made with `pdftotext -layout docs/agentbox-build-specification-r2.pdf` (handover, section 4).

## Rulings of the managing session on the questions of section 5

Made so the offline tasks can start. Each stays inside what the specification or an accepted decision already allows; the owner can overturn any of them, and the ones marked "owner" are still his to answer.

| Question | Ruling |
|---|---|
| Q1, schema validator | Checks generated from the schemas, which spec 15.2 allows. To be recorded as ADR 0004 with the owner's yes; task 10 goes ahead on that basis. |
| Q2, spec 16.1 against ADR 0006 | ADR 0006 wins: no migrations, file watcher or save history in M0. |
| Q3, deferred keys | Reading (a): the full schema; v1 refuses values of deferred features and refuses `agents.<id>.run` in a Project file. |
| Q4, downloads | Owner. |
| Q5, contrast | Build the specification's colour values; the failing pairs are listed in the token tests as known. Owner decides before M6. |
| Q6, B2 and the default rules | Accepted: those default rules become `/**`. Goes into amendment B2 before M3. |
| Q7, revision-1 replacements | As proposed. |
| Q8, canonical JSON | RFC 8785. |
| Q9, size values | As proposed: binary units, `MB` and `GB`, an optional single space. |
| Q10, YAML anchors | Refused. |
| Q11, CI | Open; M0 ships `make m0-gate` only. |
| Q12, shell wording | Deferred pages and the New Run button are hidden. The separator in run titles is a middle dot, read from one constant. |
| Q13, Q14 | Open; not needed in M0. |

Sources: `docs/HANDOVER.md`, `docs/project-definition.md`, ADR 0001, 0006, 0007, `docs/v1-amendments.md`, and the specification text `spec.txt` (line numbers below refer to it). Spec section and test IDs are the specification's. Names follow ADR 0001.

Two facts were checked on the development Mac while writing this plan (in a scratch folder, removed afterwards):

- `swift build` and `swift test` copy an `.xcassets` folder into the resource bundle without compiling it, so `NSColor(named:bundle:)` returns nil. `xcodebuild test` on the same package compiles the catalog and the named colour resolves. Named-colour and rendering tests therefore run under `xcodebuild`.
- With a `go.work` at the repository root and no Go module at the root, `go build ./...` run at the root fails ("directory prefix . does not contain modules listed in go.work"). It works inside each module folder. `GOOS=linux GOARCH=arm64 CGO_ENABLED=0` builds of the guest work offline.

Also present on the Mac: XcodeGen 2.46.0, `swift format` 6.3.0, `golangci-lint` in `/opt/homebrew/bin`, system SQLite 3.51.0 with FTS5 enabled. No Swift package of spec 15.2 is in the local SwiftPM cache, so each one needs a download.

## 1. What M0 contains, and what v1 trims

Per spec 16.1 (lines 6615-6642), M0 implements sections 4, 13 and 15:

- The repository of 15.3 with `project.yml`, the Makefile and CI.
- AviaryKit: models (Run, Event, VM, Image, ImageBuild, Project, Rule, Credential, ChangeSet, Change, Apply, Connection), the XPC protocol skeleton, `AviaryError`.
- Configuration: schemas of 13.2 for every kind, generated types, the loader with the three validation passes and diagnostics of 13.7, profiles, the precedence fold with origins of 13.3, migrations (13.6) with a schema-0 fixture, the file watcher, atomic saves with history, and `aviary config show | validate | edit | path`.
- The database with every table of 13.10, its migrations and the blob store.
- The design system: tokens, colour assets, the components of 4.6, each with an Xcode preview.
- The app shell: sidebar, empty states, a static menu bar popover.
- Done when `make build` and `make test` pass, the app shows the sidebar and the empty Runs page in dark and light, the database migrates from empty, and suite 17.7 passes for loading, validation, precedence and migration.

v1 trims (ADR 0006, amendments B7, B13, C2):

- Configuration kinds Global and Project only. Agent and BaseImage files are refused in validation; their schemas and types still exist so the data model does not assume one agent.
- Precedence levels in v1: defaults, Global, Project, Run (B13). The fold type keeps all six levels of 13.3; v1 feeds four.
- Migrations, save history, the file watcher and forms that rewrite YAML are deferred. M0 keeps the schema check (a newer schema is refused) and atomic save with a base hash.
- Profiles `strict` and `open-network` only; `direct` and `full-access` stay in the types and are refused in validation, as are `macos`, `root`, declared users, `direct`, `automatic`, tcp rules, QUIC and TLS passthrough.
- Standard VM profile memory is the smaller of 12 GB and 40% of physical memory (B7).
- Components used only by deferred screens (MetricTile, UsageChartCard, LogLineView, BoundaryConfirmation) are deferred. `guest/macos/`, `av-egress`, `av-registry` and `aviary-hook` are not created.

## 2. Repository layout (M0 state, Aviary names)

Folders marked "empty" get a `.gitkeep` only. Additions to the 15.3 tree are marked "added".

```
aviary/
  project.yml                     XcodeGen spec: Aviary app, aviaryd, aviary CLI
  Makefile                        bootstrap, build, test, lint, schemas, package (stub)
  Package.swift                   added: root SwiftPM manifest so swift build/test work at the root
  Package.resolved                after task 25 only
  go.work                         gateway, guest/linux, imagebuilder
  .swift-format  .golangci.yml  .gitignore
  apps/Aviary/
    App/                          AviaryApp.swift, main window scene, MenuBarExtra
    Features/                     Sidebar/, Runs/, Projects/, Settings/, MenuBar/ (M0 placeholders)
    DesignSystem/                 SwiftPM target AviaryDesignSystem: Tokens.swift, Colors.xcassets, Components/
    Resources/                    Assets.xcassets (app icon, menu bar template); agents/, rules/ empty (M2, M3)
    Info.plist
  daemon/aviaryd/
    main.swift                    M0: prints version, exits
    Config/                       SwiftPM target AviaryConfig
    Storage/                      SwiftPM target AviaryStorage
    Runs/ Images/ VM/ Workspace/ Gateway/ Telemetry/   empty
    Credentials/                  empty
  shared/AviaryKit/
    Sources/AviaryKit/            Errors, Diagnostics, CanonicalJSON, IDs, Models/, XPC/, Generated/
    Tests/AviaryKitTests/
  cli/aviary/                     SwiftPM executable target `aviary`
  helpers/av-diff/                empty (M4)
  gateway/                        Go module gitlab.com/koushamad/aviary/gateway
    cmd/av-netstack/ cmd/av-proxy/ cmd/av-injector/
    internal/                     empty
  guest/linux/                    Go module gitlab.com/koushamad/aviary/guest/linux
    cmd/aviary-guest/  internal/  empty
  imagebuilder/                   Go module gitlab.com/koushamad/aviary/imagebuilder
    cmd/avx-imagebuilder/
  sandbox/                        empty (M3)
  schemas/                        defs-v1, rule, config-global-v1, config-project-v1,
                                  config-agent-v1, config-baseimage-v1 (.schema.json)
  tools/                          added: schemagen/ (aviary-schemagen), tokengen/ (aviary-tokengen)
  packaging/                      Aviary.entitlements, aviaryd.entitlements, cli.entitlements,
                                  com.iraven.aviary.daemon.plist
  tests/
    fixtures/config/              YAML fixtures for 17.7
    integration/ e2e/ security/   empty
  docs/                           existing; docs/traceability.md added by task 31
  spikes/                         existing throwaway code; never imported
```

SwiftPM targets in the root `Package.swift` (all declared by task 1, so later tasks do not edit the manifest until task 25):

| Target | Path | Kind |
|---|---|---|
| AviaryKit | shared/AviaryKit/Sources/AviaryKit | library |
| AviaryConfig | daemon/aviaryd/Config | library, depends on AviaryKit |
| AviaryStorage | daemon/aviaryd/Storage | library, depends on AviaryKit |
| AviaryDesignSystem | apps/Aviary/DesignSystem | library, resource Colors.xcassets |
| aviary | cli/aviary | executable |
| aviary-schemagen | tools/schemagen | executable |
| aviary-tokengen | tools/tokengen | executable |
| one test target per library | beside the code (`Tests/` subfolder of each path) | Swift Testing |

Conventions every task follows (spec 15.7, lines 6577-6588): Swift 6 language mode with strict concurrency; deployment target macOS 15.0; actors for ConfigStore and the database; no force unwraps outside tests; every thrown error is an `AviaryError`; `os.Logger` with subsystem `com.iraven.aviary` and one category per module; Go with no cgo and `-trimpath`; Go called as `/opt/homebrew/bin/go` with `GOTOOLCHAIN=local`. No file, type or identifier contains `agentbox` or `ab-`. The spec's `Color.ab.<token>` becomes `Color.av.<token>` by the ADR 0001 pattern. The `ab/cd` in the blob path `blobs/ab/cd/<sha256>.lz4` is the first two byte pairs of the hash, not a name, and stays hash digits.

## 3. Task table

Size: S is about 150 to 300 lines with tests, M about 300 to 450, L about 450 to 600.

| ID | Title | Network | Depends on | Group | Size |
|---|---|---|---|---|---|
| 1 | Repository skeleton | offline | none | G0 | M |
| 2 | XcodeGen project and app bundle | offline | 1 | G1 | M |
| 3 | AviaryKit: errors, diagnostics, canonical JSON | offline | 1 | G1 | M |
| 4 | AviaryKit: identifiers and record models | offline | 1 | G1 | L |
| 5 | AviaryKit: XPC protocol skeleton | offline | 3, 4 | G2 | S |
| 6 | Configuration document tree with source marks | offline | 1, 3 | G2 | M |
| 7 | Schemas: shared definitions and Global | offline | 1 | G1 | L |
| 8 | Schemas: Project, Agent, BaseImage | offline | 7 | G2 | L |
| 9 | Schema generator: configuration types, `make schemas` | offline | 3, 8 | G3 | L |
| 10 | Schema pass: checks generated from the schemas | offline, blocked on ADR 0004 | 6, 9 | G4 | L |
| 11 | Meaning pass: cross-key checks of 13.7 | offline | 6 | G3 | L |
| 12 | Version gate and revision-1 keys | offline | 6 | G3 | M |
| 13 | Built-in defaults and profiles | offline | 6 | G3 | M |
| 14 | Precedence fold with origins | offline | 13 | G4 | L |
| 15 | Precedence reference model and property test | offline | 14 | G5 | M |
| 16 | Effective configuration: freeze, hash, origins | offline | 9, 14 | G5 | M |
| 17 | Database schema, migration 1 | offline | 1 | G1 | L |
| 18 | Data folder and blob store | offline | 3 | G2 | M |
| 19 | Design tokens and colour assets | offline | 2 | G2 | L |
| 20 | Components 1: badges, chips, pills, table | offline | 19 | G3 | L |
| 21 | Components 2: run row, sidebar item, swimlane | offline | 20 | G4 | M |
| 22 | Components 3: posture, effective config, YAML view | offline | 20 | G4 | L |
| 23 | App shell: window, sidebar, empty pages | offline | 2, 20 | G4 | L |
| 24 | Menu bar popover, static | offline | 21, 23 | G5 | S |
| 25 | Fetch and pin the Swift dependencies | needs download | 1 to 24 merged | G6 | S |
| 26 | YAML pass on Yams | needs download (from 25) | 6, 25 | G7 | L |
| 27 | Loader: three passes, file discovery, diagnostics | needs download (from 25) | 10, 11, 12, 16, 26 | G8 | L |
| 28 | Config store: atomic save with base hash | needs download (from 25) | 27 | G9 | S |
| 29 | Database on GRDB: migrator, backup, blob refs | needs download (from 25) | 17, 18, 25 | G7 | L |
| 30 | CLI: `aviary config show, validate, edit, path` | needs download (from 25) | 27, 28 | G10 | L |
| 31 | M0 gate: aggregate test, render check, traceability | needs download (from 25) | all | G11 | M |

Count: 31 tasks. 24 are offline and come first (tasks 1 to 24; task 10 also waits on the ADR 0004 decision). Task 25 is the only task that uses the network. Tasks 26 to 31 use no network themselves but need the packages task 25 fetched.

Parallel groups. Tasks in the same group write disjoint files and may run at the same time:

- G0: 1.
- G1: 2, 3, 4, 7, 17.
- G2: 5, 6, 8, 18, 19.
- G3: 9, 11, 12, 13, 20.
- G4: 10, 14, 21, 22, 23.
- G5: 15, 16, 24.
- G6: 25 (alone; it edits `Package.swift` and creates `Package.resolved`).
- G7: 26, 29. G8: 27. G9: 28. G10: 30. G11: 31.

File ownership rules that keep groups disjoint: only tasks 1, 2 and 9 edit the `Makefile`, and never at the same time; only tasks 1 and 25 edit `Package.swift` (26, 29 and 30 add a target dependency line each and run in different groups, or the manager applies those three lines); only task 2 edits `project.yml`; only task 23 edits `App/AviaryApp.swift`.

A note on running builders after task 25: once `Package.swift` names remote packages, every `swift build` needs their checkouts. Builders should work in the main tree (or a copy that includes `.build/`), and use `swift build --skip-update` and `xcodebuild -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile`. Verify both flags work offline right after task 25.

## 4. Tasks

Every block lists what the builder reads. "spec L" means lines of `spec.txt`. Every task also reads section 2 and the conventions of this plan, ADR 0001, and spec 15.7 (L6577-6588).

### Task 1. Repository skeleton

- Network: offline.
- Goal: the tree of section 2 so that `swift build`, `swift test` and the Go builds work offline on an empty skeleton.
- Read: spec 15.1 to 15.3 (L6321-6513), 15.6 (L6561-6575), 15.7; ADR 0006 (what not to create).
- Creates: `Package.swift` (all targets of section 2, Swift tools version 6.0 or later, `.macOS(.v15)`, Swift 6 language mode, no remote dependencies; test targets `AviaryKitTests`, `AviaryConfigTests`, `AviaryStorageTests`, `AviaryDesignSystemTests`, `AviaryCLITests`, each in a `Tests/` folder beside its code, which the library or executable target excludes); one placeholder source file and one placeholder Swift Testing test per library target; placeholder `main.swift` for `aviary`, `aviary-schemagen`, `aviary-tokengen`; `go.work`; `gateway/go.mod`, `guest/linux/go.mod`, `imagebuilder/go.mod` (directive `go 1.25.0`, no `require`); `cmd/*/main.go` for `av-netstack`, `av-proxy`, `av-injector`, `aviary-guest`, `avx-imagebuilder`, each printing its name and version and exiting 0, each with one `_test.go`; `.gitkeep` in every empty folder of section 2; `.gitignore` (`.build/`, `Aviary.xcodeproj/`, `DerivedData/`, `*.xcresult`); `.swift-format`; `.golangci.yml`; `Makefile`.
- Makefile targets: `GO ?= /opt/homebrew/bin/go`, exported `GOTOOLCHAIN=local`, `CGO_ENABLED=0`. `build-go` loops over the three modules and runs `go build -trimpath ./...` inside each; builds `guest/linux` for `linux/arm64` into `.build/go/`; builds the helpers for `darwin/arm64`. `test-go` runs `go test ./...` inside each module. `build-swift` runs `swift build`. `test-swift` runs `swift test`. `lint` runs `swift format lint --strict --recursive` on the Swift folders and `golangci-lint run` inside each Go module. `build` and `test` call the parts that exist (task 2 adds Xcode). `schemas` prints "not yet available" and exits 0 (task 9 replaces it). `package` exits 1 with "release packaging is milestone M11". `bootstrap` is offline-safe: it runs `xcodegen generate` when `project.yml` exists and fetches nothing while `Package.swift` has no remote dependency.
- Acceptance: from the repository root, `swift build`, `swift test`, `make build`, `make test` and `make lint` all exit 0 with the network off. `grep -rniE 'agentbox|(^|[^a-z0-9])ab-' . --exclude-dir=docs --exclude-dir=spikes --exclude-dir=.git --exclude-dir=.build` finds nothing.
- Spec tests: none; it carries the "make build and make test pass" condition of 16.1 forward.

### Task 2. XcodeGen project and app bundle

- Network: offline.
- Goal: `project.yml` for the three macOS targets, building an `Aviary.app` with `aviaryd` and `aviary` inside, signed ad hoc.
- Read: spec 15.3 (L6414-6513), 15.4 (L6517-6530), 15.5 (L6533-6550), 4.5 (L1217-1225, window size), ADR 0001 rename table.
- Creates: `project.yml`; `apps/Aviary/Info.plist`; `apps/Aviary/App/AviaryApp.swift` (a window with the text "Aviary", replaced by task 23); `daemon/aviaryd/main.swift` (prints version, exits 0); `packaging/Aviary.entitlements`, `packaging/aviaryd.entitlements` (`com.apple.security.virtualization`), `packaging/cli.entitlements` (empty dict); `packaging/com.iraven.aviary.daemon.plist` (label and Mach service `com.iraven.aviary.daemon`, `BundleProgram` `Contents/MacOS/aviaryd`; not registered in M0); a scheme `Aviary` whose test action includes the package test target `AviaryDesignSystemTests`. Makefile: `app` (xcodegen, then `xcodebuild -project Aviary.xcodeproj -scheme Aviary -configuration Debug -derivedDataPath .build/xcode CODE_SIGN_IDENTITY=- build`) and `test-xcode` (same, `test`, destination `platform=macOS`); `build` and `test` call them.
- Bundle identifiers: `com.iraven.aviary` (app), `com.iraven.aviary.daemon`, `com.iraven.aviary.cli`. Hardened runtime on all three. The app target depends on the local package products AviaryKit, AviaryConfig, AviaryStorage, AviaryDesignSystem. A copy phase places `aviaryd` and `aviary` in `Contents/MacOS/` (15.4).
- Acceptance: `make bootstrap && make app` exits 0 offline; `ls .build/xcode/Build/Products/Debug/Aviary.app/Contents/MacOS` lists `Aviary`, `aviaryd`, `aviary`; `codesign -d --entitlements - .../aviaryd` shows the virtualization entitlement; `make test-xcode` exits 0.
- Spec tests: none.

### Task 3. AviaryKit: errors, diagnostics, canonical JSON

- Network: offline.
- Goal: the shared error type, the diagnostic type of 13.7 and the canonical JSON plus SHA-256 used for `configHash`.
- Read: spec 14.1 error codes (L6064-6070), 13.7 message format (L5692-5703), 13.3 (L5239-5241); question Q8 of this plan.
- Creates in `shared/AviaryKit/Sources/AviaryKit/`: `AviaryError.swift` (codes `notFound`, `invalidState`, `capacity`, `imageMissing`, `imageBuildFailed`, `configInvalid`, `credentialMissing`, `shareRefused`, `conflict`, `internal`; a user-facing message; `configInvalid` carries `[Diagnostic]`; Codable, Sendable); `Diagnostic.swift` (file path, line, column, key path, problem, hint, optional related line for "both lines", severity; a `render()` that produces exactly the two-line form of 13.7, home folder shown as `~`); `CanonicalJSON.swift` (deterministic encoder: sorted keys, no insignificant whitespace, UTF-8, numbers and string escaping as in RFC 8785 unless Q8 says otherwise); `ContentHash.swift` (SHA-256 hex via CryptoKit). Tests in `shared/AviaryKit/Tests/AviaryKitTests/`.
- Acceptance: `swift test --filter AviaryKitTests.ErrorTests`, `...DiagnosticRenderTests` (golden strings copied from L5694-5699, with `~/.aviary/` in place of `~/.agentbox/`), `...CanonicalJSONTests` (key order, Unicode, integers, nested, same value gives same bytes and hash) all pass.
- Spec tests: groundwork for CF-3 and CF-12.

### Task 4. AviaryKit: identifiers and record models

- Network: offline.
- Goal: the models named in 16.1, matching the tables of 13.10 and the event fields of 11.5, with enums that keep the deferred values.
- Read: spec 13.10 (L5769-5889), 11.5 (L4809-4861), 16.1 (L6619-6621), 7.2 (L2638-2693), ADR 0006 consequences.
- Creates in `shared/AviaryKit/Sources/AviaryKit/Models/`: `IDs.swift` (ULID generator with an injectable clock and random source; prefixed ids `run_`, `img_`, `base_` + ULID; VM ids in the `vm-018` style as a typed wrapper with the format left to M1 and a TODO comment naming M1), and one file each for Run, Event, VM, Image, ImageBuild, Project, Rule, Credential, ChangeSet, Change, Apply, Connection, plus Exchange. Enums: guest OS `linux`, `macos`; guest user as a value type that can hold `agent`, `root` or a declared name; trust `host`, `guest`, `guest-root`, `agent`; event kind and source lists of 11.5; run states; change status values of 4.3. All Codable, Sendable, Equatable. No validation of v1 scope here (that lives in task 12).
- Acceptance: `swift test --filter AviaryKitTests.ModelCodingTests` (round trip of every model through JSON; raw values equal the spec's strings) and `...ULIDTests` (monotonic within one millisecond, 26 Crockford characters, sortable) pass.
- Spec tests: none directly; the models feed MC-10 and MC-13 later.

### Task 5. AviaryKit: XPC protocol skeleton

- Network: offline.
- Goal: the `@objc` protocol and its JSON envelopes so M2 can fill in the service.
- Read: spec 14.1 (L5973-6070).
- Creates in `shared/AviaryKit/Sources/AviaryKit/XPC/`: `AviaryDaemonProtocol.swift` (one `@objc` protocol; `hello(clientVersion:reply:)` returning `DaemonInfo` as JSON `Data`; the Projects and configuration group as declared methods: `effectiveConfig`, `readConfigFile`, `validateConfig`, `saveConfigFile`); `ProtocolVersion.swift`; `XPCEnvelope.swift` (encode and decode helpers that map failures to `AviaryError`); `XPCInterface.swift` (builds the `NSXPCInterface`); constant `machServiceName = "com.iraven.aviary.daemon"`. Other groups of 14.1 are listed in a comment with their milestone, not declared.
- Acceptance: `swift test --filter AviaryKitTests.XPCSkeletonTests`: the interface builds, envelopes round trip, a version mismatch yields the error text "Restart Aviary to finish updating".
- Spec tests: none.

### Task 6. Configuration document tree with source marks

- Network: offline.
- Goal: a parser-independent tree that every pass works on, so the passes can be built before Yams arrives.
- Read: spec 13.7 (L5666-5733), 13.3 (L5199-5245).
- Creates in `daemon/aviaryd/Config/Document/`: `ConfigNode.swift` (null, bool, int, float, string, sequence, mapping with ordered keys; each node carries file, line, column; mapping keys carry their own mark); `KeyPath.swift` (`run.network.allow[2].host` form, parse and print); `ConfigDocument.swift` (file URL, root node, raw text hash); `DocumentParser.swift` (protocol that task 26 implements); `TestSupport/NodeBuilder.swift` in the test target (build nodes in code with given marks, and from Foundation JSON with synthetic marks). Lookup by key path returns the node and its mark.
- Acceptance: `swift test --filter AviaryConfigTests.ConfigNodeTests` and `...KeyPathTests` pass (lookup, ordered keys, marks preserved, key path round trip).
- Spec tests: groundwork for CF-3 and CF-4.

### Task 7. Schemas: shared definitions and Global

- Network: offline.
- Goal: JSON Schema draft 2020-12 files for the shared types and the Global kind, covering every key of 13.4 that Global may set and every key of 5.16.
- Read: spec 13.2 (L5163-5196), 13.4 (L5248-5440), 13.5 Global example (L5443-5466), 5.16 (L1941-2097), 10.4 rule format (L4258-4298), 8.11 (L3639-3650); amendments A7, B2, B7.
- Creates: `schemas/defs-v1.schema.json` (size such as `16GB` per Q9, host pattern per 10.4, path pattern per B2 where `*` is one segment and `**` the rest, CIDR, sha256 as 64 hex, profile name, dimension enums with all spec values, the `run` section shared by all kinds with a per-level allowed-keys annotation); `schemas/rule.schema.json` (10.4 fields: `id`, `name`, `protocol`, `host`, `port`, `methods`, `paths`, `credential`, `maxRequestBytes`, `websocket`, `schema`); `schemas/config-global-v1.schema.json` (`schema`, `kind`, sections `app`, `run`, `images`, `vm`, `security`, `storage`, `agents`, `integrations`, `advanced`). Every object has `additionalProperties: false`. Defaults go in `default`. Fix hints go in an `x-aviary-hint` annotation (draft 2020-12 allows unknown keywords as annotations). The G/A/P/R columns of 13.4 go in an `x-aviary-levels` annotation. Image keys and run keys are tagged `x-aviary-class: image` or `run`. Fixture `tests/fixtures/config/key-reference-13.4.txt` lists every key of 13.4 with its levels, copied by hand from L5253-5435.
- Tests: `daemon/aviaryd/Config/Tests/SchemaFileTests.swift`: every file parses, declares draft 2020-12 and an `$id`, closes every object, and the Global keys with level G in the fixture all exist in the schema with the same levels and defaults.
- Acceptance: `swift test --filter AviaryConfigTests.SchemaFileTests` passes for Global and defs.
- Spec tests: part of CF-3 (unknown keys are errors, by schema).

### Task 8. Schemas: Project, Agent, BaseImage

- Network: offline.
- Goal: the other three kinds of 13.2, so the data model keeps all four even though v1 refuses two.
- Read: as task 7, plus 13.5 project and base examples (L5493-5646), 12.1 (L4935-5010, the `definition` section of a custom agent is left as an open object with a comment that its schema is `agent-definition.schema.json`, M8).
- Creates: `schemas/config-project-v1.schema.json` (`project`, `image`, `run`, `agents.<agent-id>.run`), `schemas/config-agent-v1.schema.json` (`id`, `run`, `baseImage`, `definition`), `schemas/config-baseimage-v1.schema.json` (`name`, `os`, `from`, `agents`, the provisioning keys of `image`). Extends `SchemaFileTests` (new test functions only, in a new file `SchemaKindTests.swift`).
- Acceptance: `swift test --filter AviaryConfigTests.SchemaKindTests`: every key of the 13.4 fixture appears in each kind whose level allows it, and only there; image-class and run-class key sets are disjoint (13.2, L5194-5196); the 13.5 examples, converted by hand to JSON fixtures under `tests/fixtures/config/examples/` with Aviary paths, contain no key the schema lacks.
- Spec tests: part of CF-3; groundwork for GI-5 and GI-6 (key classes).

### Task 9. Schema generator: configuration types and `make schemas`

- Network: offline.
- Goal: generate the Swift configuration types from `schemas/` (15.6: "make schemas regenerates the Swift configuration types from schemas/ and fails if the checked-in types differ").
- Read: spec 15.3 AviaryKit line (L6465-6468), 15.6 (L6570-6571), 15.7 (L6585-6586), 13.2 to 13.4.
- Creates: `tools/schemagen/` (reads the schema files with Foundation `JSONSerialization`; supports the keyword subset the schemas use: `type`, `properties`, `additionalProperties`, `required`, `enum`, `const`, `items`, `$ref` to `$defs`, `minimum`, `maximum`, `pattern`, `default`, and the `x-aviary-*` annotations; refuses any other keyword with an error, so a schema change cannot be silently ignored); output `shared/AviaryKit/Sources/AviaryKit/Generated/ConfigTypes.swift` (Codable structs for each kind, optional fields, enums with every spec value, a static table of key paths with class, levels and default). Makefile: `schemas` runs the generator into a temp file and fails on any difference; `schemas-write` overwrites.
- Acceptance: `make schemas` exits 0 on a clean tree and 1 after a one-key edit to a schema; `swift test --filter AviaryKitTests.GeneratedTypesTests` decodes the example fixtures of task 8 into the generated types.
- Spec tests: supports CF-3 and 15.7 "a key exists only once".

### Task 10. Schema pass: checks generated from the schemas

- Network: offline. Blocked on ADR 0004 (question Q1). If the owner picks a validator package instead, this task is replaced by "wire the package" and moves after task 25.
- Goal: pass 2 of 13.7, generated from the schemas, working on `ConfigNode` so every error carries line and column.
- Read: spec 13.7 (L5666-5733), 15.2 validator row (L6371-6374), 17.7 CF-3 (L7278-7279).
- Creates: generator extension in `tools/schemagen/` that emits `daemon/aviaryd/Config/Generated/SchemaChecks.swift`; `daemon/aviaryd/Config/SchemaPass.swift` (runs the generated checks; collects every error of the pass, not only the first). Messages: unknown key ("unknown key `x`; did you mean `y`" when an edit distance of 2 or less finds one), wrong type, value not in enum (exact form of L5695: `"deny" is not one of allowlist, open`), out of range, pattern mismatch, missing required key. Hint from `x-aviary-hint`.
- Acceptance: `make schemas` still passes (now covering both generated files); `swift test --filter AviaryConfigTests.SchemaPassTests` passes with fixtures under `tests/fixtures/config/schema/`: an unknown key, a wrong type, a value out of range, an enum miss, each producing file, line, column, key path and a hint.
- Spec tests: CF-3 (schema part; YAML part in task 26).

### Task 11. Meaning pass: cross-key checks of 13.7

- Network: offline.
- Goal: pass 3 of 13.7, the cross-key checks, independent of the v1 scope gate.
- Read: spec 13.7 (L5684-5699), 13.4 notes, 7.3 (L2696-2722), 10.4 private ranges (L4308-4313), amendments A7 and A8 (the identity check itself is M2).
- Creates: `daemon/aviaryd/Config/Meaning/MeaningPass.swift` and one file per rule group: `PathChecks.swift` (`project.path` exists and is a folder; the 9.13 boundary check is a protocol with an M0 implementation that refuses `/`, the home folder and any ancestor of `~/.aviary` lexically, and a comment that A8 replaces it in M2), `ContradictionChecks.swift` (`run.changes.apply` beside `run.filesystem.mode: direct`; `run.network.tlsPassthrough` or `quic` beside `run.network.mode: allowlist`; each error names both lines), `ImageChecks.swift` (`image.base` exists and matches `image.os`, with the built-in base list given as input; `image.files.from` not inside any known project path; every `sha256` is 64 hex), `UserChecks.swift` (`run.guest.user` is `agent`, `root` or in `image.users`), `NetworkChecks.swift` (`allowPrivate` inside RFC 1918, 100.64.0.0/10 or fc00::/7; rule ids unique per file; path patterns valid under B2). Projects list and built-in bases are inputs, not read from disk here.
- Acceptance: `swift test --filter AviaryConfigTests.MeaningPassTests` passes, one fixture per rule under `tests/fixtures/config/meaning/`, each error naming both lines where 13.7 says so.
- Spec tests: CF-4 (unit level; the contradiction cases use values v1 also refuses, see task 12).

### Task 12. Version gate and revision-1 keys

- Network: offline.
- Goal: the checks that make v1 a cut without changing the types: refuse deferred kinds and values, refuse newer schemas, reject revision-1 keys with their replacements.
- Read: ADR 0006 (whole), amendments B13 and part E, spec 13.6 (L5649-5663), 19.3 (L7974-7977), 13.4, 5.16; questions Q2, Q3 and Q7 of this plan.
- Creates: `daemon/aviaryd/Config/Meaning/VersionGate.swift` (a table, one row per refused item, each with its message "not available in this version" and the spec section: kinds Agent and BaseImage; `agents.<id>.run` in a Project file; profiles `direct`, `full-access`; `run.filesystem.mode: direct`; `run.guest.user` other than `agent`; `run.changes.apply: automatic`; `run.changes.review: turn-end`; `image.os: macos`; rules with `protocol: tcp`; non-empty `tlsPassthrough`; `quic: true`; image typed sections `runtimes`, `tools`, `users`, `env`, `files`; other rows per Q3), `SchemaVersionGate.swift` (schema newer than 1: "This file was written by a newer Aviary."; schema older than 1: refused with "migrations are not available in this version", per Q2), `LegacyKeys.swift` (the five revision-1 keys with the replacements of Q7).
- Acceptance: `swift test --filter AviaryConfigTests.VersionGateTests` and `...LegacyKeyTests` pass; every table row has a fixture.
- Spec tests: CF-9; CF-8 (the "newer schema is refused" half).

### Task 13. Built-in defaults and profiles

- Network: offline.
- Goal: level 1 of 13.3 as data, and the profile expansion table.
- Read: spec 13.3 (L5209), 13.4 defaults column, 13.5 Global example, 5.16 defaults (L1947-2092), 7.3 (L2696-2722), 8.11 (L3639-3650), 9.4 list (L3809-3815), 9.7 defaults (L3890-3925), 9.11 built-in excludes (L3996-4005); amendment B7.
- Creates: `daemon/aviaryd/Config/Defaults/BuiltInDefaults.swift` (a `ConfigNode` tree of every default; marks point at a pseudo-file `<built-in>`; physical memory is an input, and the Standard profile memory is the smaller of 12 GB and 40% of it); `Profiles.swift` (all four profiles of 7.3 as dimension sets, `not applicable` for change handling under `direct`); `BuiltInLists.swift` (vmLocal, protected defaults, built-in excludes, marked unremovable where MC-11 says so).
- Acceptance: `swift test --filter AviaryConfigTests.DefaultsTests` (every 13.4 key with a default has it; 16 GB machine gives Standard 6 GB, 64 GB machine gives 12 GB) and `...ProfileTests` pass.
- Spec tests: groundwork for CF-5, CF-6, CF-7.

### Task 14. Precedence fold with origins

- Network: offline.
- Goal: the fold of 13.3 as a pure function from ordered levels to an effective tree, with an origin and the overridden values for every key.
- Read: spec 13.3 (L5199-5245), 13.4 levels, 7.3, 4.6 EffectiveConfigTable and OriginBadge rows (L1320-1325); amendment B13.
- Creates: `daemon/aviaryd/Config/Precedence/Level.swift` (`default`, `global`, `agent`, `project`, `projectAgent`, `run`; all six in the type), `Fold.swift`, `Origins.swift`, `NotApplicable.swift`. Rules: a profile expands at its level, then explicit keys at that level override it; a later profile replaces all four dimensions; a later single key replaces only that key; maps merge key by key; scalars replace; union lists `run.network.allow`, `deny`, `tlsPassthrough`, `allowPrivate`, `run.changes.protected`, `run.security.exclude` add across levels; an allow rule with the same `id` at a later level replaces the earlier; `run.network.disable` drops allow-rule ids but never an agent definition's own rules (passed in as a set) and never a deny entry; built-in excludes cannot be removed; a key with no effect under another key's effective value is kept and marked "not applicable" with the reason (`run.changes.apply` under `direct`: "not applicable: direct writes"). Each effective key records its origin level and the list of values it overrode, with their levels and marks.
- Acceptance: `swift test --filter AviaryConfigTests.PrecedenceFoldTests` passes with hand-written cases for every rule above.
- Spec tests: CF-6; CF-7 (at fold level, since v1 refuses `direct` in validation).

### Task 15. Precedence reference model and property test

- Network: offline.
- Goal: CF-5, written by a different builder than task 14, from the spec text only, without reading `Fold.swift`.
- Read: spec 13.3 (L5199-5245), 13.4, 17.1 property level (L6846-6850), 17.7 CF-5 (L7283-7285).
- Creates in the AviaryConfig test target: `ReferenceFold.swift` (a deliberately simple second implementation), `RandomLevels.swift` (a seeded generator of random valid level files over all six levels and every key class), `PrecedencePropertyTests.swift` (determinism; equality with the reference; every key's origin correct). Iterations from the environment variable `AVIARY_PROPERTY_ITERATIONS`, default 500; the seed is printed on failure.
- Acceptance: `swift test --filter AviaryConfigTests.PrecedencePropertyTests` passes; `AVIARY_PROPERTY_ITERATIONS=20000 swift test --filter AviaryConfigTests.PrecedencePropertyTests` passes in under 2 minutes. A disagreement with task 14 is reported to the manager, not resolved by editing either side alone.
- Spec tests: CF-5.

### Task 16. Effective configuration: freeze, hash, origins

- Network: offline.
- Goal: `EffectiveConfig`, the one value code reads configuration through (15.7).
- Read: spec 13.3 (L5239-5245), 13.8 (L5735-5740), 15.7, 13.10 `runs` columns `effectiveConfig`, `configOrigins`, `configHash` (L5814-5823).
- Creates: `daemon/aviaryd/Config/Effective/EffectiveConfig.swift` (immutable struct; typed accessors through the generated types of task 9; `canonicalJSON`, `configHash` (SHA-256 of the canonical JSON), `originsJSON`; a single mutating path `addingAllowRule(_:)` that returns a new value, for 13.8's exception); `EffectiveConfigBuilder.swift` (fold result to typed value; a hook for "validated as a whole" that task 27 fills with the schema pass).
- Acceptance: `swift test --filter AviaryConfigTests.EffectiveConfigTests`: the same inputs give the same bytes and hash; any key change changes the hash; origins JSON lists every key; adding an allow rule leaves the original value unchanged.
- Spec tests: groundwork for CF-11, CF-12, CF-13 (determinism half).

### Task 17. Database schema, migration 1

- Network: offline.
- Goal: the DDL of every table of 13.10 as migration 1, tested on the system SQLite, so task 29 only wires it into GRDB.
- Read: spec 13.10 (L5769-5889), 11.5 (L4809-4861), 13.11 (L5891-5895), 13.12 (L5898-5953, for which columns later cleanup needs).
- Creates: `daemon/aviaryd/Storage/Schema/Migration0001.swift` (the SQL as a string constant: tables `app_state`, `projects`, `credentials`, `images`, `image_builds`, `vms`, `runs`, `events`, FTS5 `events_fts` over summary and text content, `connections`, `exchanges`, `drop_counters`, `metrics`, `logs`, `checkpoints`, `changesets`, `changes`, `applies`, `direct_changes`, `blob_refs`; the eight indexes of L5886-5888; composite primary keys as listed; JSON columns as TEXT; timestamps as INTEGER microseconds UTC per the plan decision below), `Schema/SchemaVersion.swift` (`current = 1`). Test target only: a tiny helper over `import SQLite3` that applies the SQL to a temporary file and reads `sqlite_master` and `PRAGMA table_info`. Product code never imports SQLite3 directly; GRDB is the access layer (spec 13.10).
- Decision for the builder: timestamps are INTEGER microseconds UTC everywhere, as 11.5 sets for events. No foreign keys are added, since 13.10 names none.
- Acceptance: `swift test --filter AviaryStorageTests.SchemaDDLTests`: every table and column of 13.10 exists (checked against a hand-copied fixture `tests/fixtures/db/tables-13.10.txt`), every listed index exists, an FTS5 query works, applying twice fails cleanly.
- Spec tests: groundwork for "the database migrates from empty" (16.1).

### Task 18. Data folder and blob store

- Network: offline.
- Goal: the data folder of 13.9 and the file side of the blob store of 13.11.
- Read: spec 13.9 (L5743-5766), 13.11 (L5891-5895), 5.16 `storage.root` (L2049-2050), ADR 0007 (thresholds are not configuration).
- Creates: `daemon/aviaryd/Storage/DataFolder.swift` (resolves `~/Library/Application Support/Aviary` or `storage.root`; creates the folder mode 0700 and the subfolders M0 needs, `blobs/` and `logs/`; refuses a root that is a symbolic link); `BlobStore.swift` (put: SHA-256 of the uncompressed bytes, LZ4 via the Compression framework, path `blobs/<h0h1>/<h2h3>/<sha256>.lz4`, temporary file then rename, files 0600, idempotent; get: decompress and verify the hash, a mismatch is an `AviaryError`; delete by hash; no reference counting here, that is task 29). Tests use temporary folders only, never the real data folder.
- Acceptance: `swift test --filter AviaryStorageTests.BlobStoreTests` and `...DataFolderTests` pass, including a corrupted blob detected on read and folder modes checked with `stat`.
- Spec tests: none named; supports 13.11.

### Task 19. Design tokens and colour assets

- Network: offline.
- Goal: every token of 4.2 to 4.5 and 4.7 as one Swift table, `Colors.xcassets` generated from it, and `Color.av.<token>`.
- Read: spec 4.1 to 4.5 and 4.7 (L928-1225, L1356-1381), 4.8 (L1392-1398), 12.1 colour field (L4953); question Q5.
- Creates: `apps/Aviary/DesignSystem/Tokens.swift` (colour tokens with dark and light hex, state colours, agent colours, change-status rows with words and SF Symbol names, posture words and symbols, timeline type badge colours with the light derivation rule of L1164-1165 as code, typography styles, spacing steps, row heights, radii, icon names); `Color+Aviary.swift` (`Color.av.<token>` reading the named colour from `Bundle.module`); `tools/tokengen/` (writes `Colors.xcassets/<token>.colorset/Contents.json` with Any and Dark appearances from the table); generated `Colors.xcassets`. Tests: `TokenTableTests` (values equal a hand-copied fixture of the 4.2 and 4.3 tables; the xcassets JSON on disk matches the table, read from the source folder, so it runs under `swift test`); `ContrastTests` (every text and background pair the spec names is at least 4.5:1; the pairs listed in Q5 are recorded as known exceptions with the question id, and the builder does not change any colour value); `NamedColorTests` (resolve each named colour in both appearances; runs only under `xcodebuild`, and is skipped with a message when the compiled catalog is absent).
- Acceptance: `swift test --filter AviaryDesignSystemTests.TokenTableTests`, `swift test --filter AviaryDesignSystemTests.ContrastTests`, and `make test-xcode` (runs `NamedColorTests`) pass; `swift run aviary-tokengen --check` exits 0.
- Spec tests: 4.8 contrast rule (with Q5 exceptions).

### Task 20. Components 1: badges, chips, pills, table

- Network: offline.
- Goal: the small components of 4.6, each with a `#Preview` in dark and light and a VoiceOver label.
- Read: spec 4.1, 4.3, 4.6 (L1236-1353), 4.8.
- Creates in `apps/Aviary/DesignSystem/Components/`: `StatusSquare`, `TypeBadge` (fixed width 84 pt), `PillTabBar`, `FilterChips`, `IconButton`, `StatusPill`, `ChangeStatusChip`, `OriginBadge` (DEFAULT, GLOBAL, AGENT, PROJECT, RUN), `ProfileLabel` (never green; "Custom" for any other mix), `KeyValueTable`. Pure helpers (state to word, symbol and accessibility text) sit in separate functions so `swift test` can check them.
- Acceptance: `swift test --filter AviaryDesignSystemTests.ComponentTextTests` (every state, change status and origin gives the spec's word, symbol and spoken text) passes; `make app` builds with all previews compiled.
- Spec tests: groundwork for UX-8 (no generic "Secure" badge: a test asserts no component string contains "Secure").

### Task 21. Components 2: run row, sidebar item, swimlane

- Network: offline.
- Read: spec 4.6 rows RunRow, SidebarRunItem, SwimlaneStrip (L1256-1299), 5.1 (L1439-1455), 5.2 (L1466-1481), 4.8 motion.
- Creates: `RunRow`, `SidebarRunItem`, `SwimlaneStrip` (three lanes, gap bands, Reduce Motion respected), with previews fed by fixture models from AviaryKit; `TitleSeparator.swift` (the one constant of Q12, used by task 24 too).
- Acceptance: `swift test --filter AviaryDesignSystemTests.RunRowTextTests` (title "agent name, separator, project name", with the separator taken from one constant whose value waits for Q12; subtitle formats "Running · 12m 34s", "Completed · 38m ago"; posture icons only for relaxed segments) passes; `make app` builds.
- Spec tests: none named.

### Task 22. Components 3: posture, effective configuration, YAML view

- Network: offline.
- Read: spec 4.6 rows PostureStrip, ImageStatusBadge, EffectiveConfigTable, CoverageStrip, YAMLEditor (L1300-1346), 7.3 sentences (L2731-2739), 4.3 posture table (L1056-1091).
- Creates: `PostureStrip` with `PostureSentence.swift` (the sentence built from the four dimensions, matching the two examples of 7.3 word for word, Aviary for AgentBox), `ImageStatusBadge`, `EffectiveConfigTable` (key, value, origin badge, overridden values on hover; takes a plain view model, not `EffectiveConfig`, so it does not depend on task 16), `CoverageStrip`, `YAMLView` (mono text with line numbers and inline diagnostic markers, read-only in M0; completion and Save are M6).
- Acceptance: `swift test --filter AviaryDesignSystemTests.PostureSentenceTests` (both 7.3 examples, plus open-network) passes; `make app` builds.
- Spec tests: groundwork for UX-2 and UX-8.

### Task 23. App shell: window, sidebar, empty pages

- Network: offline.
- Read: spec 4.5 (L1217-1225), 4.7 sidebar icons (L1360-1363), 5.1 (L1439-1455), 5.2 empty state (L1480-1481), 5.16 intro (L1941-1944); question Q12.
- Creates: `apps/Aviary/App/AviaryApp.swift` (replaces task 2's; main window 1280 x 800, minimum 1024 x 680, hidden title; a `MenuBarExtra` scene that shows `MenuBarPopover()` from task 24, a stub view until then), `Features/Sidebar/SidebarView.swift` (app icon 32 pt and "Aviary" in brand style; items per Q12; ACTIVE (0) and RECENT sections, empty), `Features/Runs/RunsPage.swift` (header "Runs", search field, filter chips, the empty state text of L1480 with "claude"), `Features/Projects/ProjectsPage.swift` and `Features/Settings/SettingsPage.swift` (empty states), `Features/Shell/RootView.swift` (`NavigationSplitView`, sidebar 240 pt, 220 to 300). App icon and menu bar template image from 4.7, drawn as vector assets. A test in the package that renders `RunsPage` and `SidebarView` with `ImageRenderer` in both colour schemes and writes PNGs to `.build/render/` (it checks non-empty output only; looks are judged by a person, see task 31).
- Acceptance: `make app` and `make test-xcode` pass; `.build/render/` holds four PNGs (two views, two schemes).
- Spec tests: the "sidebar and empty Runs page in dark and light" condition of 16.1, together with task 31.

### Task 24. Menu bar popover, static

- Network: offline.
- Read: spec 5.17 (L2100-2124), 4.7 menu bar actions (L1375-1381), 4.2 `bgPopover`.
- Creates: `apps/Aviary/Features/MenuBar/MenuBarPopover.swift` (400 pt wide; header "Aviary", separator, "0 active", the separator from the same constant as task 21 (Q12); empty rows area; actions Open Aviary ⌘O, Refresh ⌘R, Settings… ⌘, Quit Aviary ⌘Q; Quit closes the app only). No daemon calls.
- Acceptance: `make app` passes; the render test of task 23 gains the popover in both schemes.
- Spec tests: none named.

### Task 25. Fetch and pin the Swift dependencies

- Network: needs download. Run only after the owner's yes (question Q4).
- needs download: Yams 5.x (YAML with line and column marks, 15.2); GRDB.swift 7.x (database and migrations, 15.2, 13.10); swift-argument-parser 1.x (CLI, 15.2, 14.2). Each at its newest release within that major version on the day of the fetch, pinned in `Package.resolved`. swift-log and swift-collections are not needed in M0 (15.7 uses `os.Logger`; no event buffers yet) and are not fetched. No Go dependency is needed in M0.
- Read: spec 15.2 (L6353-6411), 15.6 bootstrap (L6562-6563).
- Does: adds the three `.package` lines (exact `from:` majors), runs `swift package resolve`, commits nothing on its own; records the resolved versions and licences for the manager; checks that `swift build --skip-update` and `xcodebuild -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile` then work with the network off; makes `make bootstrap` fetch them.
- Acceptance: `swift package resolve` succeeds; with the network off, `swift build --skip-update`, `make test` and `make app` pass.
- Spec tests: none.

### Task 26. YAML pass on Yams

- Network: needs download (Yams, fetched by task 25); no network during the task.
- Goal: pass 1 of 13.7 and the Yams check that 15.2 asks M0 to verify.
- Read: spec 13.7 pass 1 (L5670), 15.2 Yams row (L6366-6369), 17.1 fuzz level (L6846-6850); question Q10.
- Creates: `daemon/aviaryd/Config/YAML/YamsParser.swift` (implements `DocumentParser` of task 6; maps Yams nodes to `ConfigNode` with marks; a resolver restricted to YAML 1.2 core-schema scalars: `true`/`false`, `null`/`~`/empty, decimal, `0o` and `0x` integers, floats with `.inf` and `.nan`; anything else is a string), `YAMLPass.swift` (UTF-8 only; at most 1 MiB; duplicate keys are errors with both lines; custom tags are errors; anchors and aliases per Q10). Adds `Yams` to the AviaryConfig target dependencies.
- Acceptance: `swift test --filter AviaryConfigTests.YAMLPassTests` passes, including the 1.1 traps (`yes`, `no`, `on`, `off` stay strings; `010` is the integer 10 under 1.2 rules or a string, as the core schema says; `1:20` is a string), a duplicate key, a custom tag, a 1 MiB plus one byte file, invalid UTF-8, each with line and column. `AviaryConfigTests.YAMLFuzzTests` feeds mutated fixtures (seeded, `AVIARY_PROPERTY_ITERATIONS`) and asserts no crash and either a node or diagnostics.
- Spec tests: CF-3 (invalid YAML part); 15.2 "verify in M0" for Yams.

### Task 27. Loader: three passes, file discovery, diagnostics

- Network: needs download (from task 25); no network during the task.
- Read: spec 13.1 (L5137-5161), 13.7 (L5666-5709), 13.3, 7.1 MC-12 (L2620-2621), 17.3 FS-17 (L7050-7052), 17.7 (L7267-7323).
- Creates: `daemon/aviaryd/Config/Loader/ConfigRoot.swift` (`~/.aviary/` or an injected root for tests; created mode 0700; files read only below it, by path built from the root, never from a project folder), `Loader.swift` (pass 1, then 2, then 3, stopping at the first failing pass; an invalid file is never partly used), `ProjectLookup.swift` (finds the Project file whose `project.path` equals the given folder or its nearest recorded ancestor; nothing about moved folders, TODO-10), `RunConfigResolver.swift` (builds the levels for a project and optional run overrides, folds, freezes, validates the whole; returns either `EffectiveConfig` or the diagnostics with the blocking rule of 13.7: invalid Global blocks every run, invalid Project blocks that project's runs). Fixtures for every 17.7 case M0 closes, under `tests/fixtures/config/cf/`.
- Acceptance: `swift test --filter AviaryConfigTests.LoaderTests` passes: CF-3 end to end from YAML text to rendered diagnostics in the exact 13.7 form; CF-4; CF-6; CF-8 newer-schema half; CF-9; a `.aviary.yaml` and a `config.yaml` with relaxed settings inside a project folder leave the effective configuration unchanged (FS-17 loader half); loading the same files twice gives the same `configHash` (CF-13 determinism half).
- Spec tests: CF-1 (loader half), CF-3, CF-4, CF-6, CF-8 (half), CF-9, FS-17 (loader half).

### Task 28. Config store: atomic save with base hash

- Network: needs download (from task 25); no network during the task.
- Read: spec 13.7 saving (L5711-5719), 14.1 `readConfigFile`, `validateConfig`, `saveConfigFile` (L6024-6027), 17.7 CF-10 (L7310-7311).
- Creates: `daemon/aviaryd/Config/Store/ConfigStore.swift` (an actor; `read(path)` returns text, hash and diagnostics; `validate(path, text)`; `save(path, text, baseHash)` validates first, refuses an invalid text, refuses when the file on disk no longer has `baseHash` with a `conflict` error that offers Reload or Overwrite, writes to a temporary file in the same folder then renames, mode 0600; no history folder, deferred by ADR 0006).
- Acceptance: `swift test --filter AviaryConfigTests.ConfigStoreTests` passes, including a concurrent edit on disk between read and save (CF-10 store level) and a crash between write and rename leaving the old file intact (simulated).
- Spec tests: CF-10 (store level; the form part is M6).

### Task 29. Database on GRDB: migrator, backup, blob refs

- Network: needs download (GRDB, from task 25); no network during the task.
- Read: spec 13.9, 13.10 (L5769-5889), 13.11, 13.12 blob rows; task 17's files.
- Creates: `daemon/aviaryd/Storage/Database.swift` (an actor over a GRDB `DatabasePool` in WAL mode at `<data folder>/aviary.sqlite`), `Migrations.swift` (numbered migrations keyed on `PRAGMA user_version`, not GRDB's own migrations table, as 13.10 says; before migrating a non-empty database the file is copied aside as `aviary.sqlite.v<n>.bak` after a WAL checkpoint; a database with a newer `user_version` is refused), `BlobRefs.swift` (add and remove references in `blob_refs`; delete a blob through task 18's store when no reference is left). Adds `GRDB` to the AviaryStorage target dependencies.
- Acceptance: `swift test --filter AviaryStorageTests.DatabaseTests` passes: migrate from empty to version 1; reopen is a no-op; the backup file exists after a simulated version 2 migration; a newer database is refused; FTS5 search over an inserted event works; blob deleted only when its last reference goes.
- Spec tests: the "database migrates from empty" condition of 16.1.

### Task 30. CLI: `aviary config show, validate, edit, path`

- Network: needs download (swift-argument-parser, from task 25); no network during the task.
- Read: spec 14.2 config rows (L6107-6118), 13.7 (messages appear in `aviary config validate`), 12.8 only for the `bin/` folder name, nothing else.
- Creates in `cli/aviary/`: `main.swift`, `ConfigCommand.swift` with `show [--agent <id>] [--effective] [--origins]`, `validate [<file>]` (a file, or every file under `~/.aviary`), `edit [--global | --agent <id>]` (opens `$EDITOR`, validates on exit, offers to edit again on errors; `--agent` refused in v1 with the version-gate message), `path`. In M0 the CLI uses the AviaryConfig library directly; M2 moves these calls behind XPC. Exit codes follow spec 14.2: 0 success, 64 usage, 70 internal error, 78 invalid configuration (this line first said 0, 1, 2, which contradicted the specification). Adds `ArgumentParser` to the `aviary` target. Tests run the commands in process with an injected config root and a fake `$EDITOR` script.
- Acceptance: `swift test --filter AviaryCLITests` passes; `swift run aviary config validate --root tests/fixtures/config/cf/valid` exits 0 and on the invalid fixture prints the 13.7 form and exits 1. The `--root` option exists only in Debug builds.
- Spec tests: CF-3 (CLI surface of the diagnostics).

### Task 31. M0 gate: aggregate test, render check, traceability

- Network: needs download (from task 25); no network during the task.
- Read: spec 16.1 done-when (L6640-6642), 17.7, 17.12 traceability (L7532-7533), this plan's section 6.
- Creates: Makefile `m0-gate` (runs `make lint build test test-xcode schemas` and the render test); `docs/traceability.md` with the M0 rows only: each 17.7 case and FS-17, its test function names, and "partial, completes in Mn" where section 6 says so. Updates nothing else.
- Acceptance: `make m0-gate` exits 0 with the network off. The manager opens the four PNGs of `.build/render/`, launches `Aviary.app` once in dark and once in light, and confirms the sidebar and the empty Runs page by eye. This visual check is a person's step, not a test.
- Spec tests: the closing conditions of 16.1 that M0 can meet.

## 5. Questions for the owner, and contradictions

Most important first.

1. **ADR 0004, the JSON Schema validator (spec 15.2, L6371-6374).** The spec allows a package chosen by ADR 0004 or checks generated from the schemas. This plan assumes generated checks: offline, no new dependency, and the same generator already has to emit the types (15.6). Task 10 waits for this answer. Candidate packages were not looked at (no network).
2. **Spec 16.1 against ADR 0006.** 16.1 puts migrations with a schema-0 fixture, the file watcher and save history in M0, and its done-when names migration. ADR 0006 defers all three. This plan follows ADR 0006 (the amendments win for v1). Consequence: CF-2, the migration half of CF-8 and CF-13 do not run in v1. Confirm.
3. **Deferred keys in v1 files.** Two readings: (a) the schema is the full spec schema; v1 refuses non-default values of deferred features and shows the rest as "not applicable in this version" (this plan's default, task 12); (b) the v1 schema omits deferred keys, so they are unknown-key errors. Under (a), some spec defaults belong to deferred features (`vm.warm.linux: 1`, `agents.codex.enabled: true`, `images.autoRebuild: true`, `security.canaries: true`): say whether these keys show as not applicable or are refused. Also confirm that `agents.<id>.run` in a Project file is refused, since B13 drops that level.
4. **Downloads.** Approve fetching Yams 5.x, GRDB.swift 7.x and swift-argument-parser 1.x (all listed in spec 15.2, so no new ADR under "adding one needs an ADR"). Nothing in Go.
5. **Contrast (spec 4.8 against 4.2 and 4.3).** 4.8 asks for 4.5:1 for all text, but the given values fail: light `textTertiary` #8A8E99 is 3.3:1 on white and 2.8:1 on `bgRaised`; the ALERT badge, white on #F14E4F, is 3.5:1; dark `accent` #6335C4 used as text ("12 to review, in accent") is about 2.1:1 on `bgRaised`; light `relaxed` #9A7400 is 3.6:1 and light `degraded` 4.4:1 on `bgRaised`; dark `accentChart` is 3.6:1 on `bgRaised`. Which wins: the values or the ratio?
6. **B2 against the default rules.** With `*` matching one segment, the default rules `GET /*` for npm, PyPI, crates, Go modules and GitHub downloads (10.4, L4338-4368) and the examples `paths: ["/*"]` allow only one-segment paths, so package installs break. B2 fixes only the GitHub rules. Proposal: those rules become `GET /**`. Affects M3; the grammar is validated in M0.
7. **Revision-1 key replacements (13.6, CF-9).** The spec says each is rejected "with its replacement" but names only the D6 one. Proposal: `changes.autoApprove` and `changes.autoApplyTiming` to `run.changes.apply`; `changes.reviewTiming` to `run.changes.review`; `projects.<id>.autoApprove` to `run.changes.apply` in that project's file; `vm.defaultGuest` to `image.os`.
8. **Canonical JSON** is used for `configHash` and the image key but never defined. Proposal: RFC 8785 (JSON Canonicalization Scheme). An ADR may be wanted, since it fixes hashes stored with every run.
9. **Size values** (`16GB`, `100GB`, `20 MB`): decimal or binary units, and is a space allowed? Proposal: binary (GiB), units `MB` and `GB` case-sensitive, optional single space.
10. **YAML anchors and aliases.** 13.7 bans custom tags but says nothing about aliases, which can expand a small file. Proposal: refuse anchors and aliases.
11. **CI.** 15.6 assumes GitHub-hosted macOS runners; the project is on GitLab (project definition section 12). M0's "and CI" cannot be done until the owner chooses runners. M0 ships `make m0-gate` only.
12. **v1 shell wording.** (a) The sidebar of 5.1 lists six pages; v1 has Runs, Projects and Settings. Hide the other three, or show them disabled? (b) The empty Runs page has a New Run button, but the New Run sheet is deferred; hide it? (c) The spec writes run titles and the popover header with a long dash between the two parts (4.6 RunRow, L1256; 5.17, L2111). Keep that character in the product text, or use a middle dot or a colon? Tasks 21 and 24 read it from one constant.
13. **Project id hash** (13.1, L5151): "6 hex characters of a hash of its path". Which hash and which form of the path? Not needed until project creation in M2, but M0's lookup must not assume it.
14. **Physical-memory defaults (B7).** The Standard profile now depends on the Mac, so identical files give a different `configHash` on another Mac. Acceptable? (It is visible as the DEFAULT origin.)

TODO and OD items M0 touches, none filled in: TODO-10 (moved project folders; M0 finds a project by its recorded path only), TODO-13 (moot in v1, forms are deferred), TODO-19 (M0 never reads repository files), TODO-9 (the frozen value allows only the 13.8 allow-rule exception). OD-3 and OD-4: the types keep `macos` and other users; v1 validation refuses them.

Other things in the spec that do not work as written for M0:

- `go build ./...` at the root of a `go.work` with no root module fails (checked). The Makefile runs it per module.
- `swift build` does not compile asset catalogs (checked), so 4.2's `Colors.xcassets` colours resolve only in `xcodebuild` builds and tests.
- 15.6 `make bootstrap` fetches packages over the network; offline builders need a bootstrap that only generates the Xcode project.
- 15.6 `make build` builds the macOS guest package; deferred (M10).
- 17.1 UI level compares screens with reference images, but 15.2 lists no snapshot library. M0 renders PNGs and a person checks them; reference comparison needs a decision before M6.
- CF-4 and CF-7 are built from values v1 refuses (`direct`, `tlsPassthrough`, `quic`), so they pass at the fold and validation level only.
- 15.3 has no place for the schema and token generators; this plan adds `tools/`.

## 6. Closing conditions and 17.x tests that cannot pass in M0

| Item | M0 status | Where it first runs |
|---|---|---|
| 16.1 "make build and make test pass" | passes (task 31), without CI | CI after Q11 |
| 16.1 sidebar and empty Runs page, dark and light | passes, by render test plus a person's check | M6 for reference-image tests |
| 16.1 database migrates from empty | passes (task 29) | |
| 16.1 / CF-8 migration from a schema-0 fixture | not in v1 (ADR 0006); newer-schema refusal passes | when migrations return, after v1 |
| CF-1 | loader half passes (task 27) | share half with FS-11 and FS-17 in M2 |
| CF-2 (external edit visible in 1 s) and the 1 s budget of 17.11 | not in v1 (file watcher deferred) | after v1 |
| CF-3 | passes | |
| CF-4 | passes at validation level | |
| CF-5 | passes (task 15) | nightly 1-hour run needs CI |
| CF-6 | passes at fold level | workspace effect of MC-11 in M2 |
| CF-7 | passes at fold level only | end to end only when Direct mount returns, after v1 |
| CF-9 | passes | |
| CF-10 | store level passes (task 28) | YAML view save in M6 |
| CF-11 | frozen value only | M2 (runs) |
| CF-12 | canonical JSON and hash only | storage with each run in M2; Info in M6; export not in the v1 screen list |
| CF-13 | determinism half only | M11, the first upgrade of an installed build |
| FS-17 | loader half passes | M2, with a real share |
| GI-5, GI-6 | key classes are tagged and disjoint | M1 (image key) |
| UX-2, UX-8, UX-9 | component groundwork only | M6 |
| 17.1 property and fuzz level, nightly | runnable locally with an iteration count | CI after Q11 |
| MC-12, MC-13 | MC-12 loader half; MC-13 not yet | M2 |
