# M5 survey: the record (a live trace of a run)

Read-only survey for planning M5. It answers seven questions from the code, then proposes three waves.

Names: the specification uses the old product name. This file writes every name in its Aviary form (ADR 0001). The specification's own text is at `.build/spec/spec.txt`; line numbers below are lines of that copy.

Sources read: spec 4.3, 5.5, 5.8, 7.11, 11.1 to 11.8, 13.10; amendments A2, A3, A4, B12, C7, C8, C12; ADR 0001, 0006, 0007; roadmap 3.5; `docs/plans/builder-rules.md`; the code named in each answer.

---

## Summary

1. `av-proxy` already sees every request and response of `api.anthropic.com` in plain text. It ends the guest's TLS itself and gets the answer back from `av-injector` in plain HTTP. Nothing reads the response body; it is only copied and counted.
2. `events` is nearly empty in a real run and the hash chain does not exist. But the table, its FTS index, the `Event` type and an id rule are in place. Network, blocked, DNS and lifecycle events can be written from data the daemon already has, with no change to the gateway or the VM image.
3. The app has no call that reads events, connections or exchanges. The cheapest sound feed is one pulled XPC call `events(run, afterId, limit)` polled every 500 ms (the manner of amendment C7). A pull cannot meet the 300 ms budget of the specification; that needs an amendment.

---

## Q1. Gateway: what does `av-proxy` see?

**Full bodies: yes, in plain text.**

- `av-netstack` hands each guest TCP stream to `av-proxy` (`gateway/internal/proxy/source.go:1-37`). `av-proxy` sniffs it, and for TLS it mints a certificate from the run CA and ends the guest's TLS itself (`gateway/internal/proxy/stream.go:128-175`, `serveTLS`; `gateway/internal/tlsmint`). It serves HTTP/1.1 (`serveH1`, line 175) and HTTP/2 (`serveH2`, line 219).
- Each allowed request is written to `av-injector` over a per-request stream (`proxy/exchange.go:171-250`, `forward`). `av-injector` makes the upstream TLS connection. The answer comes back to `av-proxy` as plain HTTP and is parsed by `httpcanon.ReadResponse` (`exchange.go:253-262`).
- A client that refuses the run CA gives a connection with status `reset` and no exchange (`stream.go:128-150`). Spec 11.3 calls this "no conversation events, and the timeline says so".

**Request body.**

- On a rule that names a schema, the body is read whole into memory before the check (`exchange.go:335-402`, `checkModelRequest`, `readBudgeted` at `proxy/budget.go:163`). The largest body is `modelcheck.MaxBodyBytes` = 32 MiB (`modelcheck/check.go:22`). All such bodies of a run share a 64 MiB budget (`budget.go:30`). The check is a one-pass strict JSON scan (`modelcheck/stream.go`); it builds no tree.
- A compressed request body on a schema rule is refused (`exchange.go:176-184`).
- **C12 matters here.** In open mode the rule loses its schema (`daemon/aviaryd/Runs/RunParts.swift:217-244`, `:297`). Then `checkModelRequest` does not run (`exchange.go:187-192`) and the body streams through unbuffered. A decoder therefore must not depend on `d.Schema`. It must key on host and path.

**Response body.** It is only streamed. `h1Answer.relay` wraps `resp.Body` in a byte counter (`exchange.go:504-511`); `h2Answer.relay` calls `httpcanon.StreamBody` (`exchange.go:547-559`, `httpcanon/write.go:204-228`), which copies and flushes after every read, so server-sent events pass event by event. No byte of the response is parsed or kept. The place for a tee is `relay`.

**Compression.** `av-injector` replaces `accept-encoding` with `identity` when it swaps in a credential (`gateway/internal/inject/exchange.go:100-127`). A model call with the subscription token carries a credential, so its answer is plain. Any compressed answer must give one "Unrecognized model response" event, not a guess.

**Record messages today.** Go: `gateway/internal/wire/message.go:19-42` has `connection`, `exchange`, `drop-counters`, `alert`, `ca-certificate` (records) and `start`, `injector-config`, `allow-rule`, `stop` (control). Swift mirror: `GatewayRecordMessage` at `daemon/aviaryd/Gateway/GatewayWire.swift:744-760`, type list at `:785-787`.

- `Connection` and `Exchange`: `wire/record.go:50-70`, `:129-186`. An `Exchange` holds method, host, path, status, bytes, duration, rule id, decision and reason. It holds no header and no body ("Bodies are not stored in M3").
- Records are written **once, when the connection or exchange ends** (`proxy/stream.go:85-112`, `exchange.go:150-158`). A long model stream therefore shows only when it is done. Netstack sends connection records for DNS and refused flows (`netstack/gateway.go:305-392`).

**Size limits.**

- One frame: 1 MiB (`wire/frame.go:29`; Swift `GatewayWire.maxFrameBytes`, `GatewayWire.swift:26`).
- Per run, all helpers together: 2000 records a second, burst 4000, 16 MiB a second, burst 4 MiB (`GatewayWire.swift:65-68`). A helper over budget is read more slowly, never dropped.
- Text fields: reason 1024 bytes, path 8192, host 253 (`wire/limits.go:15-40`).
- `RecordSink` queue: 2048 records per VM, 256 per batch, 250 ms flush (`RecordSink.swift:37-47`).

**Blob store.** It exists and is used for changes. `BlobStore.put/get` (`daemon/aviaryd/Storage/BlobStore.swift`) and `BlobRefs.store(_:for:)` (`Storage/BlobRefs.swift:19-36`) write a blob and a `blob_refs (sha, runId)` row in one transaction, and delete the blob when its last reference goes. Nothing writes request or response bodies to it: `requestBlob` and `responseBlob` in `exchanges` stay empty (`RecordSink.swift:473-474`). `av-proxy` cannot write files (`sandbox/proxy.sb`: no file write, no network, no process), so bodies would have to cross the record channel.

---

## Q2. Smallest sound way to get the decoded conversation into `events`

**Rules that apply.**

- A2 (`docs/v1-amendments.md:29-37`): `aviaryd` is not sandboxed and must not parse untrusted bytes if it can be avoided. "Model API decoding runs in the sandboxed `av-proxy`, which sends structured events to `aviaryd`. If that proves costly, it stays in `aviaryd` and the exception above covers it; decide in M5."
- Spec 11.1 (line 4660) draws the decoder "in the daemon, fed by the proxy". A2 overrides it in favour of the proxy.
- Builder rules: gateway and proxy code goes to `builder-boundary` with security negative tests (`docs/plans/builder-rules.md:33`).
- Records from helpers are untrusted even though the helper is ours (RecordSink header, ruling G15). The Swift wire decoder is strict and mirrors the Go one.

**Options.**

| | Decode in Go in `av-proxy`, send `event` records | Send body chunks, decode in Swift in `aviaryd` |
|---|---|---|
| Untrusted bytes in the daemon | None. The daemon gets small, field-checked records | Up to 32 MiB of JSON and an SSE stream parsed in an unsandboxed process |
| New wire code | One record type, both languages | One chunk type, both languages |
| Memory | Tee and decoder state sit in the sandboxed helper | In the daemon, next to the database and Keychain access |
| Bodies for the Network inspector | Needs a second record type later (wave 3) | Comes free |
| Cost | A new Go package and bounded state | A Swift decoder plus all the bounds |

**Recommendation.** Decode in Go inside `av-proxy`. It matches A2, keeps the daemon free of parsers for untrusted JSON, and the Go side already owns a strict, bounded JSON lexer (`modelcheck/json.go`). The cost is real but it is the reason the proxy is sandboxed. Wave 3 adds a `body` record for the inspector; it carries inert bytes that the daemon only hashes and stores, never parses.

**Smallest safe shape.**

- New package `gateway/internal/anthropic` (decoder with state per run: thread table, open tools).
- New record `event` in `wire` (Go and Swift). Fields: timestamp, kind (`system`, `user`, `context`, `assistant`, `tool`), key, optional tool call id, summary (at most 200 characters), status, small `attrs` object (bounded), and a bounded `text` (up to 64 KiB) for the full content.
- A tee in `relay` and on the request path. The tee must never slow or fail the traffic: a bounded channel to a decoder goroutine; if full, drop and emit one gap event.
- The daemon only validates the record, allocates the event id, writes the row, and stores long text as a blob.

---

## Q3. The events store

**`insertEvent` today.** `GRDB.Database.insertEvent(_:searchContent:)` (`daemon/aviaryd/Storage/Records.swift:378-386`) inserts the `events` row and a row in `events_fts (runId, eventId, summary, content)`, in the caller's transaction. `searchEvents(_:runId:limit:)` (`:391-407`) matches the text as one quoted phrase. It sets no id and no hash.

**Who writes events.** Only `RecordSink`, and only alerts (`RecordSink.swift:520-546`, `insertGatewayAlert`). It takes the id as `MAX(id)+1` for the run inside its write transaction (`:525-528`, review C-3: any other writer must do the same). Alerts are the one thing in `events` after a real run.

**The `Event` type.** `shared/AviaryKit/Sources/AviaryKit/Models/Event.swift:48-130`. Fields as spec 11.5: `runId, id, ts, endTs, kind, source, trust, parentId, toolUseId, summary (200 scalars), status, attrs, blobs, prevHash, hash`. `EventKind` has all 15 kinds, `EventSource` all 8 sources, `Trust` is `host, guest, guest-root, agent`, `EventStatus` is `ok, error, blocked, running`. The table has CHECKs for all of them (`Storage/Schema/Migration0001.swift:130-151`), so a new kind or trust value needs a table rebuild (migration 3). Avoid that.

**Indexes.** `events_runId_ts (runId, ts)` and `events_runId_kind (runId, kind)` (`Migration0001.swift:313-314`), plus the primary key `(runId, id)`, which serves `id > ?` scans. FTS: `events_fts` (`:156-161`). Other tables: `connections_runId_name`, `exchanges_runId_host`, `logs_runId_ts`.

**Hash chain (7.11, A4): not implemented.** Only the columns exist (`prevHash`, `hash`, `runs.chainHead`). The code says so: "`prevHash` and `hash` stay empty: no writer keeps the event chain" (`RecordSink.swift:518-519`). `AviaryKit` has `CanonicalJSON.swift` and `ContentHash.swift` to build it from.

**What is missing to write `net`, `dns`, `blocked` and `lifecycle` events from data the daemon holds.**

1. A single, shared way to append an event with the next id. Today the logic sits inside `insertGatewayAlert`. It needs one function (`appendEvent`) so RecordSink, the run state machine and later writers cannot disagree.
2. In `RecordSink.upsertGatewayExchange` (`:475-498`): when the exchange row is new, add a `net` event (a `blocked` event when `decision == blocked`). The upsert already makes a repeated record safe; the event must be written only when the row did not exist. Summary as spec 5.5 shows: `GET registry.npmjs.org/express · 200 · 1.2 MB`. `attrs` carry the table's fields, because the Network tab reads them.
3. In `RecordSink.upsertGatewayConnection` (`:444-470`): a `dns` event for protocol `dns`, a `blocked` event for visibility `blocked` or a status of `refused`, `reset`, `timed-out` that has no exchange, and a `net` event for `metadata-only` flows. Inspected connections already have their exchanges as events.
4. Lifecycle: the run state machine has one choke point. `StoredRunRecords.move/setExit/setFailure` (`daemon/aviaryd/Runs/LiveRunParts.swift:36-39`, `:55-57`, `:60-70`) call `updateRunState`, `setRunExit` and the failure note. A `lifecycle` event goes in the same transaction ("Run started", "Run completed, exit 0", "Run failed: reason", "Paused", "Interrupted"). Source `host.vm`, trust `host`.
5. Trust and source values for these: all `host.gateway` or `host.vm`, trust `host`. No new enum values.
6. The summary and `attrs` are built from helper text (host, path, reason). The wire has already checked length and control characters (`wire/limits.go:15-40`, `printable`). It does not reject bidirectional override characters. Summary must still be cut to 200 scalars with `Event.truncatedSummary`.

---

## Q4. Live delivery

**How the app learns today.**

- Polling. `AppModel` polls `listRuns` every 2 s and `listImages` every 10 s (`apps/Aviary/Core/Sources/AppModel.swift:100-126`, `:289-300`, `poll` at `:314`). `RunChangesModel` asks about ended runs on demand (`RunChangesModel.swift:60-85`).
- The XPC protocol (`shared/AviaryKit/Sources/AviaryKit/XPC/AviaryDaemonProtocol.swift:23-343`) has `listRuns`, `getRun`, the image and build calls, `readBuildLog(buildId, offset)` (pulled, amendment C7), credentials, `allowRule` and the seven change calls. The one push is `RunProgressSink.runProgress` (`:341-344`), a sink given per `startRun` call. There is no call for events, connections or exchanges.
- Amendment C7 (`v1-amendments.md:305-311`) chose pull over push for builds: "a pull cannot flood a client, and the daemon keeps no list of sinks and no rule for a slow one."

**Cheapest correct way.** A pulled call, polled on a short timer, only while the tab is visible and the run is active; one load for a finished run.

- `events(request) -> EventsPage`. Request: `runId`, `afterId`, `limit` (at most 500), optional `kinds`, optional `tail` (the newest N, for the first load), and `refreshIds` (ids of events the client still shows as `running`; the reply carries their current rows). Reply: `events`, `refreshed`, `lastId`, `hasMore`, and the run's state. The query is a primary-key range scan; an empty answer is one tiny read.
- `refreshIds` and `tail` cost nothing in wave 1 and spare a second protocol change in wave 2, when tool events open and close.
- `networkCoverage(runId)`: the numbers of the coverage strip (spec 5.8) from `connections` and `drop_counters`.
- A push (the spec's 11.7: batches every 100 ms, deltas over XPC) needs sink registration, a list per window and a rule for slow windows. C7 already declined that. Do not build it for v1.

**The 300 ms budget (spec line 7519: "Event visible in the Timeline after it happens 300 ms").** The sink flushes every 250 ms (`RecordSink.swift:37`). Add a 500 ms poll and the worst case is about 750 ms. A 250 ms poll still gives about 500 ms. Recommendation: poll at 500 ms and add amendment C13 that sets the v1 budget to 1 s, in the same manner as C7. Measure it in the owner's test.

**Why not a cursor on the tables.** Exchange and connection ids are the helper's id shifted by two bits with a helper code (`RecordSink.storedID`, `:121-123`). Ids from different helpers interleave, and rows are written when they end. A cursor on those ids would miss rows. Event ids are allocated at insert time and only rise, so the Network tab reads the same event feed (kinds `net`, `dns`, `blocked`) and uses `networkCoverage` for the counts.

**Files to change.**

| Side | File | Change |
|---|---|---|
| AviaryKit | `shared/AviaryKit/Sources/AviaryKit/XPC/EventTypes.swift` (new) | `EventsRequest`, `EventsPage`, `NetworkCoverage` |
| AviaryKit | `.../XPC/AviaryDaemonProtocol.swift` | two methods |
| AviaryKit | `.../XPC/DaemonConnection.swift` (near `:249`) | client wrappers |
| AviaryKit | `.../XPC/ProtocolVersion.swift` | `current` 2 to 3 (ruling H29), and `XPCChangeTests.swift:235` |
| AviaryKit tests | `XPCSkeletonTests.swift`, `XPCRunTests.swift`; `cli/aviary/Tests/AviaryCLITests/FakeDaemon.swift`; `daemon/aviaryd/Daemon/Tests/ServeTests.swift` | every conformer of the protocol gets the two methods |
| Daemon | `daemon/aviaryd/Daemon/Service/DaemonAPI.swift` (pattern at `:540-560`), `ServeTypes.swift` (pattern at `:142-175`), `LiveServeServices.swift` | handler, `EventReading` protocol, wiring |
| Daemon | `daemon/aviaryd/Daemon/Service/EventRequests.swift` (new, as `ChangeRequests.swift`) | request checks |
| Daemon | `daemon/aviaryd/Storage/EventQueries.swift` (new) | the three queries |
| App | `apps/Aviary/Core/Sources/DaemonClient.swift` | `EventsClient` protocol and live conformance (pattern at `:127-170`) |
| App | `apps/Aviary/Core/Sources/RunTimelineModel.swift`, `RunNetworkModel.swift` (new) | poll, merge, filters |

---

## Q5. The app: components, what the tabs must show, render tests

**What exists** (`apps/Aviary/DesignSystem/Components`):

- `TypeBadge` (84 pt capsule; `TypeBadge(_, word:)` takes an override word for CHECKPOINT and lifecycle). `Tokens.timelineTypes` (`Tokens.swift:461-490`) has SYSTEM, USER, CONTEXT, ASSISTANT, TOOL, PROCESS, FILE, NET, BLOCKED, APPLY, GAP, ALERT. There is no DNS badge: DNS rows use NET with the word "DNS", or the table row has the word in the Protocol column.
- `TrustGlyph` (`Tokens.swift:314-335`): none for host, `circle.dashed` for guest, `person.wave.2` for agent. Spec 4.3 and A3 want a **fourth glyph** for "sent by the agent, seen by the host". It does not exist.
- `SwimlaneStrip` and `SwimlaneItem` (`RunRowText.swift:171-190`): ready for wave 3.
- `CoverageStrip`, `CoverageCounts`, `CoverageFilter`, `CoverageText` (the exact line of spec 5.8).
- `FilterChips` (generic), `KeyValueTable` (for the inspector), `PillTabBar`, `StatusPill`, `ComponentText`, `ComponentSupport`.
- Row height `Tokens.Row` timeline = 30 (`Tokens.swift:608`). Tab icons `Tokens.Icons.runTabs` (`:641`).
- Missing: a `TimelineRow` and a network table. Both are new components.

**Where the placeholder is.** `apps/Aviary/Features/Runs/RunDetailPane.swift:39-42` (`case .timeline, .network: RunTabPlaceholder()`), and `RunInfoTab.swift:4-9` (the tab enum) and `:35-40` (the placeholder). The pane's `tab` starts on `.info` (`:12`).

**What the specification and ADR 0006 require.**

- ADR 0006 keeps "Run detail (Timeline, Network, Info)" in v1 and defers Dashboard, Files, Logs (`docs/adr/0006-first-version-scope.md:29`). The monitor, sensor and process and file events are deferred, so v1 Timeline kinds are SYSTEM, USER, CONTEXT, ASSISTANT, TOOL, NET, DNS, BLOCKED, ALERT, CHECKPOINT/APPLY and run lifecycle.
- Timeline, spec 5.5 (lines 1565-1625): a 72 pt swimlane card (Input, Model, Tools); a 30 pt row per event on a rail with `HH:mm:ss` in mono, the type badge and a one-line summary; TOOL rows show `name {arguments}`, "-> error" in red and the duration; effects nest under their TOOL behind a chip such as "3 effects"; trust glyph at the right edge; click expands in place (up to 400 pt, scrollable; result first 64 KB then Show all; Copy); filter row: search field, type filter menu, trust filter (All, Host-observed only), Errors only toggle; a live run follows the newest event while scrolled to the bottom, and scrolling up shows a floating pill "down-arrow 12 new events"; the app never moves the scroll position itself; virtualized and smooth with 100,000 events; empty state "Waiting for the agent's first request..." (spec line 2320).
- Network, spec 5.8 (lines 1669-1710): coverage strip, filter chips (All, Inspected, Metadata only, Blocked) and a search field; columns Time, Protocol, Visibility, Method, Host, Path, Status, Sent, Received, Duration, Rule, Process; metadata-only rows leave Method and Path empty with a tooltip; an inspector below the table (headers with `[injected: ...]`, bodies first 256 KB, timings, TLS); blocked rows show the reason and Allow. v1 has no Process column data (no sensor), so leave it out and say so.
- Glyphs and labels: A3 says request-derived events are "sent by the agent, seen by the host", with their own glyph, and never read as host-verified.

**Render tests.** `RENDER_NAMES` is `Makefile:123-124`: `sidebar menubar dashboard-nobase dashboard-ready dashboard-unreachable review-empty review-list comingsoon-timeline comingsoon-gateway runs-empty runs-list runs-selected images-nobase images-ready images-building settings`. `RENDER_FILES` adds `-dark` and `-light` (`:125`); `m0-gate` checks each PNG exists (`:127-133`). Render tests live in `apps/Aviary/Tests/AviaryAppTests/*RenderTests.swift` (for example `RunsRenderTests.swift:47-56` for `runs-list` and `runs-selected`, with `ModelFixture.swift`). Add: `timeline-empty timeline-live timeline-errors network-live network-blocked`. `comingsoon-timeline` stays only if the sidebar still shows a Timeline page (`ComingSoonRenderTests.swift:94`); check before removing.

---

## Q6. Agent hooks (11.8): what is built

Almost nothing.

- Image: `imagebuilder/templates/base-user-data.tmpl:32-41` writes a minimal `/etc/claude-code/managed-settings.json` with one env entry (`CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC`), "until spike 3 has run (plan Q6)". The agent file `apps/Aviary/Resources/agents/claude-code.json:28` names the same managed file and template. No hooks, no OpenTelemetry settings, no hook command in the image.
- Guest: `guest/linux/cmd/aviary-guest` has no hook relay. The guest events channel (port 1022, amendment A1) carries only `stepOutput` (`shared/AviaryKit/Sources/AviaryKit/Guest/EventMessage.swift:1-60`; Go `guest/linux/internal/proto/events.go:109`). Other event types are refused as unknown.
- Host: nothing reads guest events during a run.
- Proxy: the answer for the OpenTelemetry endpoint name (spec 11.8) does not exist.

**Smallest version of hooks needs:** (1) a tiny hook command in the guest that always exits 0 and writes its stdin plus the event name to a Unix socket; (2) the managed settings file with hooks for `SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `PostToolUseFailure`, `Stop`, `SessionEnd`; (3) a new guest event type `hook` on channel 1022 (guest protocol number rises); (4) a host reader that turns it into `events` rows with source `agent.hook`, trust `agent`; (5) a new base image build and the check that a root-owned managed file cannot be edited by the agent user. All of this changes the VM image. It belongs to wave 3, and the model decoder already gives the same facts from outside.

---

## Q7. Tests

**Targets** (`Package.swift`):

- `AviaryGatewayTests` (`daemon/aviaryd/Gateway/Tests`): `RecordSinkTests`, `GatewayWireTests` (Swift Testing, `@Test`), `RunGatewayTests`.
- `AviaryStorageTests` (`daemon/aviaryd/Storage/Tests`): `SchemaDDLTests`, `RunQueriesTests`, and where event queries get tests.
- `AviaryRunsTests` (`daemon/aviaryd/Runs/Tests`): run state and `StoredRunRecords`.
- `AviarydTests` (`daemon/aviaryd/Daemon/Tests`): `ChangeAPITests.swift` is the pattern for an API test.
- `AviaryKitTests` (`shared/AviaryKit/Tests`): `XPCChangeTests`, `XPCRunTests`, `ModelCodingTests`.
- `AviaryAppCoreTests` (`apps/Aviary/Core/Tests`), `AviaryDesignSystemTests`, Xcode `AviaryAppTests` (render tests, run by `make test-xcode`).
- `AviaryCLITests`; `AviaryIntegrationRunnerTests` (does not boot a VM) and the VM scenarios in `tests/integration/runner/`.
- Go: `gateway` (`go test ./...`), tests under `gateway/internal/proxy`, `wire`, `modelcheck`, `httpcanon`.

**A fake model API server: not as a server.** The proxy harness has `fakeInjector` (`gateway/internal/proxy/harness_test.go:102-150`), which answers every request `200 ok` with `Content-Length: 2`. It is the stand-in for `av-injector`, so a test can script any answer there, including an SSE stream (`httpcanon/response_test.go:118` already builds one). The real `av-injector` dials real hosts with the system roots (`gateway/cmd/av-injector/main.go:149`, `inject.GuardDial`); there is no upstream override, and `tests/integration/runner/GatewayScenarios.swift:1-5` says the scenario "uses real hosts that need no credential" because there is no fake upstream.

**How to prove the trace without an account.**

- Wave 1: unit tests feed `GatewayRecord` values into `RecordSink` on a temporary database (the existing fixture, `RecordSinkTests.swift:11-30`) and read back events through the API. A real-VM scenario extends `GatewayScenarios.swift`: the guest fetches one allowed host and one blocked host; the runner then calls `events` over XPC and checks the `net`, `blocked` and `lifecycle` rows. No credential is needed.
- Wave 2: golden request and SSE fixtures in `gateway/internal/anthropic/testdata`, written by hand from the public API format. A proxy test scripts `fakeInjector` to answer them and reads the `event` records. The same bytes are a fixture in `GatewayWireTests` (the pattern is `stopIsTheByteFixtureOfGo`, `GatewayWireTests.swift:122`), then `RecordSink` writes them and an API test reads them. The real-account check goes into `docs/owner-test-plan.md`.

---

## Proposed waves

Common rules for every task: one owner per file; builders follow `docs/plans/builder-rules.md`; a task needs a `Spec is silent:` comment where it fills a gap; the managing session runs every acceptance command itself. Gate commands per layer:

- Swift: `swift build --build-tests`, then `swift test --skip-build --filter <Target>`.
- Go (inside `gateway`): `GOTOOLCHAIN=local /opt/homebrew/bin/go test ./...`.
- Lint: `make lint`. App and render tests: `make test-xcode`.

### Wave 1: the trace of what the host already knows

What the owner sees: open a run, choose Timeline, and watch run lifecycle rows, every network request, every blocked request, DNS lookups and alerts appear within a second or so; choose Network, and see the coverage strip and a live table of the same flows. No change to the VM image, no new bytes parsed in the daemon, no Go change.

Limits he should know: a request shows when it ends (a long model call appears when it is done); bodies, tool calls and messages come in wave 2.

Two builders. Builder 1 is `builder-boundary` (it touches `daemon/aviaryd/Gateway/` and an XPC surface). Builder 2 is `builder`. The managing session fixes the contract in T1 first, then both run.

| Task | Builder | Files (one owner each) | Must read | Acceptance |
|---|---|---|---|---|
| T1 Contract | 1 | new `shared/AviaryKit/Sources/AviaryKit/XPC/EventTypes.swift`; edit `.../XPC/AviaryDaemonProtocol.swift`, `.../XPC/DaemonConnection.swift`, `.../XPC/ProtocolVersion.swift`; edit the conformers `shared/AviaryKit/Tests/AviaryKitTests/XPCSkeletonTests.swift`, `XPCRunTests.swift`, `XPCChangeTests.swift` (line 235), new `XPCEventTests.swift`; `cli/aviary/Tests/AviaryCLITests/FakeDaemon.swift`; `daemon/aviaryd/Daemon/Tests/ServeTests.swift` | `ChangeTypes.swift:77-110`, `DaemonConnection.swift:249-270`, this file Q4 | `swift build --build-tests`; `swift test --skip-build --filter AviaryKitTests`; `--filter AviaryCLITests` |
| T2 Event writer (boundary) | 1 | new `daemon/aviaryd/Storage/EventAppend.swift` (`appendEvent`, next id in the caller's transaction); new `daemon/aviaryd/Storage/EventQueries.swift` (`events(after/tail/refresh)`, `networkCoverage`); edit `daemon/aviaryd/Gateway/RecordSink.swift` (net, dns, blocked events; alert path uses `appendEvent`); edit `daemon/aviaryd/Runs/LiveRunParts.swift` (lifecycle events in `move`, `setExit`, `setFailure`); new tests `daemon/aviaryd/Storage/Tests/AviaryStorageTests/EventQueryTests.swift`, edit `daemon/aviaryd/Gateway/Tests/AviaryGatewayTests/RecordSinkTests.swift`, `daemon/aviaryd/Runs/Tests/AviaryRunsTests/` (a lifecycle test) | `RecordSink.swift` whole; `Records.swift:331-409`; `Migration0001.swift:128-165`, `:313-320`; `LiveRunParts.swift:20-75`; this file Q3 | `swift build --build-tests`; `--filter AviaryGatewayTests`, `AviaryStorageTests`, `AviaryRunsTests`; `make lint` |
| T3 Daemon API | 1 | edit `daemon/aviaryd/Daemon/Service/DaemonAPI.swift`, `ServeTypes.swift`, `LiveServeServices.swift`; new `daemon/aviaryd/Daemon/Service/EventRequests.swift`; new `daemon/aviaryd/Daemon/Tests/EventAPITests.swift` | `DaemonAPI.swift:540-560`, `ChangeRequests.swift`, `ChangeAPITests.swift`, T1 and T2 | `swift build --build-tests`; `--filter AviarydTests`; `make lint` |
| T4 App models | 2 | edit `apps/Aviary/Core/Sources/DaemonClient.swift` (`EventsClient`); new `RunTimelineModel.swift`, `RunNetworkModel.swift`, `EventRows.swift` (summary text, time text, filters, "N new events" count); new tests `apps/Aviary/Core/Tests/RunTimelineModelTests.swift`, `RunNetworkModelTests.swift`, `EventRowsTests.swift` | `RunChangesModel.swift` (pattern), `ReviewListModel.swift`, `AppModel.swift:100-126, 289-300` (poll style), T1 types | `swift build --build-tests`; `swift test --skip-build --filter AviaryAppCoreTests`; `make lint` |
| T5 App views | 2 | new `apps/Aviary/DesignSystem/Components/TimelineRow.swift`, `NetworkTable.swift`; edit `DesignSystem/Tokens.swift` (the fourth trust glyph and a DNS word); edit `apps/Aviary/Features/Runs/RunDetailPane.swift`, `RunInfoTab.swift` (remove the placeholder); new `Features/Runs/RunTimelineTab.swift`, `RunNetworkTab.swift`; new `apps/Aviary/Tests/AviaryAppTests/TimelineRenderTests.swift`; edit `Makefile` (`RENDER_NAMES`, line 123); edit `apps/Aviary/DesignSystem/Tests/` for the glyph | spec 5.5 and 5.8 (this file Q5), `TypeBadge.swift`, `CoverageStrip.swift`, `FilterChips.swift`, `RunsRenderTests.swift`, `ModelFixture.swift` | `swift build --build-tests`; `--filter AviaryDesignSystemTests`; `make test-xcode`; `make lint` |
| T6 Scenario and owner steps | managing session | edit `tests/integration/runner/GatewayScenarios.swift` (read `events` after the run); `docs/owner-test-plan.md` | `GatewayScenarios.swift` | the scenario on a real VM through the runner |

Order: T1, then T2 and T4 in parallel, then T3 and T5, then T6.

**Trust boundaries in wave 1.**

- T2 touches `daemon/aviaryd/Gateway/RecordSink.swift`: helper text becomes event rows. Use `builder-boundary`. Negative tests: a host and a path of maximum length and with a bidirectional override character give a summary of at most 200 scalars and a stored row that reads back; a repeated exchange record writes no second event; an exchange that arrives before its connection and the other way round; a full queue drops records without a half-written event; a record for an unbound VM writes nothing; a hostile reason string stays in a bound parameter (no SQL, no FTS operator effect, test with `"` and `*`); event ids stay unique under two writers (sink and lifecycle) on one run; 10,000 flows cost a bounded time.
- T3 is an XPC surface. Negative tests: `limit` 0, negative and above the maximum; `afterId` negative; `refreshIds` over 200 entries or with a duplicate; a run id that is not a run id; a run that does not exist; a reply never larger than the cap.
- The app (T4, T5) shows guest-controlled text (host, path). It must show it as plain text, never as markup or a link, and mark invisible and bidirectional characters. This is a review point, not a boundary task.

**Open decisions for wave 1, with recommended rulings.**

| # | Decision | Recommendation |
|---|---|---|
| D1 | Where Network rows come from | The event feed (kinds `net`, `dns`, `blocked`) plus `networkCoverage`. Reason: event ids are monotone; table ids are not (Q4). |
| D2 | Poll interval and the 300 ms budget | Poll every 500 ms, only while the tab is shown and the run is active. Amendment C13 sets the v1 budget to 1 s and says why (pull, as C7). |
| D3 | Protocol number | Raise to 3 (ruling H29: any change of the wire). An old app then shows "Restart Aviary" and not a missing-method error. |
| D4 | Events a request makes | One `net` event per exchange; a `blocked` event per blocked exchange; one `dns` event per DNS connection record; a `blocked` event for a refused or reset flow that has no exchange. Model API requests are `net` rows in wave 1. |
| D5 | Lifecycle words and source | `lifecycle`, source `host.vm`, trust `host`, status `ok` or `error`; summaries "Run started", "Run completed (exit 0)", "Run failed: <reason>", "Run paused", "Run resumed", "Run interrupted". The badge uses the APPLY colours with the word "RUN" (spec 4.3). |
| D6 | First load | `tail` 2000 newest, as spec 11.7. Older events page in wave 3 (`beforeId`). |
| D7 | Rows that are still running | Wave 1 shows a request when it ends. Do not change the Go helpers for it. Wave 2 adds a start record together with the decoder. |
| D8 | Fourth trust glyph (A3) | Add the symbol and its text now ("Sent by the agent, seen by the host"), since T5 owns `Tokens.swift`; wave 1 uses none of them, wave 2 does. |
| D9 | Process column and DNS badge | Leave Process out (no sensor in v1). DNS rows use the NET badge with the protocol word DNS. |
| D10 | Hash chain | See D14 below. Wave 1 builds `appendEvent` so a chain can be added in one place. |

### Wave 2: the Anthropic decoder

What the owner sees: the prompt he typed, the system prompt (once), the assistant's text, each tool call with its input and its result, errors in red, context blocks, token counts on model rows, and side calls collapsed. Tool calls appear when the model asks for them and close when the result arrives in the next request.

Boundary: all Go and wire tasks go to `builder-boundary`. Two builders: one Go, one Swift and app.

| Task | Builder | Files | Must read | Acceptance |
|---|---|---|---|---|
| W2-1 Wire record `event` (Go) | Go | edit `gateway/internal/wire/message.go`, `record.go` or new `gateway/internal/wire/event.go`, `limits.go`, `strict.go` as needed; tests `wire/event_test.go`, edit `wire/fuzz_test.go`, `wire/fixtures_test.go` | `wire/record.go`, `wire/strict.go`, `wire/message.go` | `cd gateway && go test ./...` |
| W2-2 Decoder package (Go) | Go | new `gateway/internal/anthropic/` (`request.go`, `sse.go`, `thread.go`, `decoder.go`, `limits.go`, tests, fuzz test, `testdata/`) | spec 11.3 (lines 4742-4782), B12, A3, `modelcheck/json.go`, `modelcheck/stream.go`, `httpcanon/write.go:204-228` | `go test ./...`; fuzz targets run for a fixed time |
| W2-3 Tap in the proxy (Go) | Go | edit `gateway/internal/proxy/exchange.go` (request tee and `relay` tee), `proxy/proxy.go` (a record call for events, state per run), `proxy/harness_test.go` and `proxy/proxy_test.go` or a new `proxy/decode_test.go` (scripted SSE through `fakeInjector`) | `exchange.go:171-262`, `:504-566`, Q1 | `go test ./...` with `-race`; `make lint-go` |
| W2-4 Swift wire and sink | Swift | edit `daemon/aviaryd/Gateway/GatewayWire.swift` (case `event`), `RecordSink.swift` (write event, update by key, store long text as a blob, FTS content), `daemon/aviaryd/Storage/EventAppend.swift` (update helper), `daemon/aviaryd/Storage/Schema/Migration0003.swift` (new, only if a partial index on running events is wanted), `Migrations.swift`; tests in `GatewayWireTests.swift`, `RecordSinkTests.swift`, `Storage/Tests/...` | `GatewayWire.swift:744-800`, W2-1 | `swift build --build-tests`; `--filter AviaryGatewayTests`, `AviaryStorageTests` |
| W2-5 App rows | Swift | edit `apps/Aviary/Core/Sources/EventRows.swift`, `RunTimelineModel.swift`; edit `DesignSystem/Components/TimelineRow.swift` (expand in place, Copy, the thread collapse, the glyph); new `Features/Runs/TimelineDetail.swift`; the swimlane card uses `SwimlaneStrip`; render tests `timeline-conversation`, `timeline-tool-error` in `Makefile:123` | spec 5.5, `SwimlaneStrip.swift` | `--filter AviaryAppCoreTests`, `make test-xcode`, `make lint` |
| W2-6 Real check | managing session | `docs/owner-test-plan.md`; amendment C13 and the ruling text for D11 to D13 in `docs/v1-amendments.md` | | the owner's run with his token |

**Trust boundaries in wave 2.** W2-1, W2-2, W2-3 and W2-4 all handle untrusted bytes (the guest's request, the upstream's answer, a helper's record). Negative tests required: invalid UTF-8; JSON nested to the limit and one level over; duplicate keys; a 32 MiB body and one byte over; a body with a content-encoding; a response that is gzip; an SSE line over its limit; an event whose data is not JSON; `message_stop` that never comes; a stream that ends mid-event; a tool id used twice; ten thousand tool calls in one response; two threads whose prefixes collide; the decoder falling behind (queue full, gap event, traffic unaffected, byte counts unchanged); a decoder panic (recovered, traffic unaffected); an `event` record with an oversize summary, text, attrs or an unknown kind; the Swift decoder refusing every record the Go decoder refuses. Property: with the decoder on and off, the bytes the guest receives and `BytesDown` are identical.

**Open decisions for wave 2, with recommended rulings.**

| # | Decision | Recommendation |
|---|---|---|
| D11 | Where to decode | In `av-proxy` (A2). Record the decision as ruling and edit A2's last sentence. |
| D12 | What triggers the decoder | Host `api.anthropic.com`, method POST, path `/v1/messages`. Do not depend on a schema (C12 removes it in open mode). Other hosts and formats stay raw ("Other formats are stored raw", spec 11.3). |
| D13 | Trust of request-derived events (A3) | Source `host.gateway`, trust `agent`, with `attrs.origin = "request"`. Response-derived events: source `host.gateway`, trust `host`. The pair (`host.gateway`, `agent`) gets the fourth glyph. No migration, since the CHECK lists stay as they are. The "Host-observed only" filter hides request-derived events. |
| D14 | Updating an open TOOL | The tool event is inserted `running` and updated at its result (status, `endTs`, result blob). The client sends `refreshIds` (Q4). The hash chain therefore cannot be computed at insert time; see wave 3. |
| D15 | Event identity across the wire | The decoder gives each event a `key` it makes up (thread, message index, block index). The sink keeps a bounded map key to event id per run. A restart loses the map; that is acceptable because a run's helpers die with the daemon. |
| D16 | Bounds | Tee at most 8 MiB of a request and 16 MiB of a response; a longer one gives one "Unrecognized model request/response" event. SSE line at most 1 MiB; text per event at most 64 KiB; at most 64 threads per run, 10,000 message hashes per thread; at most 256 attrs entries. Named constants, ruling G17 manner. |
| D17 | Long text | Over 200 characters, the full text goes to the blob store through `BlobRefs.store`, the event gets `blobs: {text: <sha>}`, and FTS `content` takes the first 8 KiB. |
| D18 | Thinking blocks | Kept inside ASSISTANT, collapsed (spec 11.3). Store them in the same blob, marked. |
| D19 | The live "running" row for a model call | Add an `exchange-start` use of the existing `exchange` record: send it when the request is decided, with `durationMs` 0 and a new field `inProgress`. The sink upserts it; the final record replaces it. Needs a wire change in both languages; take it in W2-1 and W2-4. |

### Wave 3: hooks, correlation, chain, paging, search, bodies

What the owner sees: effects nested under their tool call, exact tool start times, older events paging in as he scrolls, a search box that finds text in messages, the chain head on Info, and the Network inspector with request and response bodies.

| Task | Files | Notes and acceptance |
|---|---|---|
| W3-1 Chain seal (boundary) | new `daemon/aviaryd/Storage/EventChain.swift`; edit `daemon/aviaryd/Runs/LiveRunParts.swift` (seal at run end), `daemon/aviaryd/Runs/RunCoordinator.swift` only at its end-of-run hook (`finish`, `:616`); recovery for runs left active at start; `AviaryStorageTests` | Not implemented today. Recommendation (D20): **seal at the end of the run**. One pass in id order: `hash = SHA-256(prevHash + canonical JSON of the event without its hash)`; write `prevHash`, `hash` and `runs.chainHead` in one transaction. Reason: an open TOOL is updated after its insert (D14), so a chain built at insert would break. A4 already says the chain proves little. Tests: tamper any field, then verify fails; an interrupted run is sealed on recovery; events appended after sealing are refused. |
| W3-2 Chain on Info | edit `apps/Aviary/Core/Sources/RunInfoRows.swift`, `RunInfoRowsTests.swift`; `RunSummary` gains `chainHead` (`shared/AviaryKit/.../RunTypes.swift`) | `--filter AviaryAppCoreTests`, `AviaryKitTests` |
| W3-3 Paging and search | edit `shared/AviaryKit/.../EventTypes.swift` (`beforeId`, a `search` request), `AviaryDaemonProtocol.swift`, `DaemonConnection.swift`, `DaemonAPI.swift`, `EventQueries.swift` (`searchEvents` exists at `Records.swift:391`), the models and the Timeline tab | Bump protocol to 4. Search is a bound-parameter FTS phrase (already safe). Negative tests as T3. |
| W3-4 Bodies (boundary) | Go: new `body` record in `wire`, tee in `proxy/exchange.go`; Swift: `GatewayWire.swift`, `RecordSink.swift` fills `requestBlob` and `responseBlob` through `BlobRefs`; XPC `exchangeBody(run, exchangeId, which)`; app inspector using `KeyValueTable` and a JSON formatter | The daemon only hashes and stores the bytes. The app formats JSON (first 256 KB, spec 5.8). Redaction of `[injected: ...]` and `[redacted]` happens in the proxy before the record is sent (never send a header value). A blocked-credential test: no secret in any record or blob. |
| W3-5 Hooks | image: `imagebuilder/templates/base-user-data.tmpl` (managed settings with hooks and env), new guest `aviary-hook` command in `guest/linux/cmd/`, `guest/linux/internal/proto/events.go`, `shared/AviaryKit/Sources/AviaryKit/Guest/EventMessage.swift`, a host reader in `daemon/aviaryd/Runs/`; rebuild of the base image | Raises the guest protocol. Source `agent.hook`, trust `agent`. Negative tests: a hook payload over its limit; a payload that is not JSON; the hook command exits 0 even when the socket is gone. VM scenario, new base image: about 25 minutes of Argo time (project rules). |
| W3-6 Correlation (11.6) | new `daemon/aviaryd/Storage/EventCorrelation.swift`; app grouping in `EventRows.swift` | Without process and file events (deferred by ADR 0006) only two rules apply: network events attach to the open TOOL by time (rule 5), and a hook with the same `tool_use_id` sets the exact start (rule 2). Effects carry their own trust class (rule 7). |

**Open decisions for wave 3.**

| # | Decision | Recommendation |
|---|---|---|
| D20 | When to hash | Seal at run end (above). Update A4's text: "Info shows the chain head once the run has ended". |
| D21 | Are hooks needed for v1? | Hold them back unless the owner wants exact tool start times. The decoder gives tool names, inputs and results from outside. Hooks add trust class `agent` data and an image rebuild. |
| D22 | Retention of events | Events go with their run when a run is deleted (same transaction as the blob release). No cap per run in v1; the app loads 2000 and pages. Check the run-delete code path in W3-3. |

---

## Risks and things not found

- I did not run the app, the daemon or any test. Everything above is from reading the code.
- I did not read `GatewayWire.swift` in full (1780 lines). The Swift strict decoder's handling of an unknown record type is assumed to refuse it, like the Go decoder (`recordTypes` set at `:785-787`); W2-4 must confirm.
- I could not confirm what Claude Code sends for `accept-encoding` when no credential swap happens. Open mode keeps the credential (C12), so the swap, and with it `identity`, should hold. Wave 2 must test a gzip answer.
- Whether Claude Code reaches the model API over HTTP/1.1 or HTTP/2 through the proxy is not decided by this survey. Both paths use `relay`, so the tee goes into both `h1Answer.relay` and `h2Answer.relay`.
- The `comingsoon-timeline` render (`ComingSoonRenderTests.swift:94`): I did not check whether a sidebar page still uses it.
- Wave 1 changes make `events` grow with every DNS lookup. No volume test exists; T2 should include one.
- A request that uses WebSocket (not the model API in v1) produces one exchange record; its frames are not events.
