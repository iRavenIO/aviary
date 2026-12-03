# M5, the record: plan

Written 3 December 2026 by the managing session. The owner asked for a live trace of a run:
a Timeline that shows, item by item and as it happens, what the agent does, and a Network tab
that shows the run's traffic. The survey is `docs/plans/m5-survey.md`; this plan takes its
findings and fixes the decisions.

## 1. Waves

Each wave ends in something the owner can see.

| Wave | What the owner sees | State |
|---|---|---|
| 1 | Timeline with run lifecycle, every request, every blocked request, DNS and alerts; a live Network tab | This plan, section 3 |
| 2 | The agent's own work: prompt, assistant text, each tool call and its result. The Anthropic decoder in `av-proxy` (amendments A2, A3, B12) | Survey, "Wave 2". Planned in detail when wave 1 is committed |
| 3 | Hooks inside the VM, correlation, the hash chain, paging, search, bodies | Survey, "Wave 3" |

Wave 1 changes nothing inside the VM image, adds no Go code and parses no new untrusted
bytes in the daemon.

## 2. Rulings

| Id | Ruling |
|---|---|
| E1 | The Network tab reads the event feed (kinds `net`, `dns`, `blocked`) and one call for the coverage counts. Event ids only rise; the ids of `connections` and `exchanges` do not. |
| E2 | Delivery is pulled: one call `events`, polled every 500 ms while the tab is shown and the run is active, and loaded once for an ended run. Amendment C13 sets the v1 budget for "event visible" to 1 s. Reason as amendment C7. |
| E3 | The XPC protocol number rises to 3 (ruling H29). |
| E4 | One `net` event per exchange, or `blocked` when it was blocked. One `dns` event per DNS connection record. One `blocked` event for a refused, reset or timed-out flow that has no exchange. One `net` event for a metadata-only flow. Model API requests are plain `net` rows in wave 1. |
| E5 | Lifecycle events: kind `lifecycle`, source `host.vm`, trust `host`. Summaries: "Run started", "Run completed (exit N)", "Run failed: reason", "Run paused", "Run resumed", "Run interrupted". The badge uses the APPLY colours with the word RUN. |
| E6 | The first load is the newest 2,000 events (spec 11.7). Older events page in wave 3. |
| E7 | A request shows when it ends. A start record comes with the decoder in wave 2. |
| E8 | The fourth trust glyph of amendment A3 ("Sent by the agent, seen by the host") is added now and used from wave 2. |
| E9 | No Process column (no sensor in v1). DNS rows use the NET badge with the word DNS. |
| E10 | `appendEvent` is the one place that gives an event its id, inside the caller's transaction. The hash chain is added there in wave 3 and sealed at run end. |
| E11 | Text that comes from the guest (host, path, reason) is shown as plain text, never as markup or a link, cut to the limits of the event type. |
| E12 | One review of the wave, one round of fixes (rulings G18, H32, P7). |
| E13 | Outcome of the review (`docs/plans/m5-review-a.md`: no High, 4 Medium, 6 Low). Fixed: A-1 (this changes E4: a `blocked` event is written only for a policy block; a flow that failed with no exchange is one `net` event with the status `error`; a flow that had exchanges writes no event of its own), A-2 (rows are kept by id, detail text is made when a row opens), A-3 (host, path and reason are cut in the event; a reply page holds at most 4 MiB), A-4 (coverage is read again when the run ends), A-5, A-6, A-7 (a model keeps at most 10,000 events and says so), A-9. Left open: A-8 (weak tests for bounded time and for the renders) and A-10 (bidi characters are stored as they come; the views show plain text). No second review pass: no finding was High. |

## 3. Wave 1 tasks

The task table, the files of each task, what each must read and its acceptance commands are
in the survey, section "Wave 1" (T1 to T6). One owner per file. Order: T1; then T2 and T4
side by side; then T3 and T5; then T6.

- Builder 1 (boundary): T1 contract, T2 event writer, T3 daemon API. The negative tests the
  survey lists for T2 and T3 are part of the tasks.
- Builder 2: T4 app models, T5 app views and render tests.
- Managing session: the checks after every group, T6, the review, the documents, the commit.

## 3b. Wave 1b: the trace page (3 December 2026)

The owner asked for the trace to be the main content of the page, with the run list at the
left and a session panel at the right, as coding agents show their context use; and for a
contract between any agent and the app. He also asked for the work to go on.

| Id | Ruling |
|---|---|
| E14 | The Runs page has two modes. List mode is the page of today without the detail pane at the right: the list takes the width, and a row has an Open button (a double click and Return do the same). Trace mode: three columns. Left, 260 pt: the runs as short rows; the open run's row has a disclosure that shows, under its name, what the detail pane showed (the Info rows and the changes chip). Middle, the largest: the trace, with the switch Timeline and Network. Right, 260 pt: the session panel. A Back button and Escape return to list mode. The right panel can be hidden. Under 900 pt of width the right panel hides itself. |
| E15 | The contract is `docs/trace-contract.md`. The session panel is a pure function of the events and knows no agent. Until the decoder of wave 2 writes `context`, `user` and `tool` events, the panel shows the host's numbers and "Not reported" for the rest, with one sentence that says the agent's own numbers come with a later version. |
| E16 | The session panel shows: a meter of the window (tokens in the window of the window's size, with the percent), the model, turns, tool calls, tokens in and out, cached tokens, cost; then the host's numbers: requests, blocked, sent, received, the run's duration. |
| E17 | No daemon change and no XPC change in this wave. The key names of the contract are constants in `AviaryKit`. |

Builder: one, for the app. Files it owns: `apps/Aviary/Features/Runs/*`, new
`apps/Aviary/Core/Sources/SessionUse.swift` and its test, new
`apps/Aviary/DesignSystem/Components/SessionPanel.swift` and `ContextMeter.swift`, new
`shared/AviaryKit/Sources/AviaryKit/Models/TraceKeys.swift`, the render tests of the Runs
page and the `RENDER_NAMES` line of `Makefile`.

## 3c. Wave 2: the agent's own trace, the inspector and session settings (3 December 2026)

The owner saw wave 1b on his Mac and asked for: a click on a run's row to open it (no Open
button); the "Not reported" values filled; the timeline of turns, model calls and tool calls
with its lanes; a window per kind of row with tabs that fit it (for a request: headers,
request, response, with ordered JSON); the request and response themselves; and a session
settings part in the right panel that shows the run's permissions live and changes them. He
set the usage mark for this work to 98%.

| Id | Ruling |
|---|---|
| E18 | List mode has no Open button. One click on a row opens the run; Return does the same. This changes E14. |
| E19 | The decoder runs in `av-proxy` (amendment A2, survey D11). It keys on host `api.anthropic.com`, method POST and path `/v1/messages`, never on a schema (survey D12). Other hosts stay plain `net` rows. |
| E20 | A tool call is two events joined by `toolUseId`: the call (status `running`, read from the model's answer) and the result (status `ok` or `error`, read from the next request). No event is updated after its insert. This replaces survey D14 and D15, and keeps the hash chain possible at insert. |
| E21 | The decoder sends each event when its part is complete (a content block ends, a request is read), not when the exchange ends. Survey D19 (a start record for an exchange) is not built. |
| E22 | Threads: the decoder keeps, per run, a bounded set of chain hashes over the normalised messages of a request (role and content, without cache marks). A message whose chain hash is new gives events. A request without `tools` is a side call: its events carry `side`. |
| E23 | Trust (survey D13, amendment A3): events read from a request have source `host.gateway`, trust `agent`; events read from an answer have trust `host`. |
| E24 | The window's size: 200,000 tokens, or 1,000,000 when the request's `anthropic-beta` header names `context-1m`. The contract marks this as a rule of the adapter. Cost is not reported for a subscription; the panel then hides the row. |
| E25 | Capture: `av-proxy` sends the headers and the body of every inspected request and answer as `capture` records. A part keeps at most 1 MiB and is marked cut beyond it; a run keeps at most 256 MiB, then capture stops with one `system` event. The values of `authorization`, `proxy-authorization`, `x-api-key`, `cookie` and `set-cookie` are replaced by `[redacted]` in the proxy. The daemon only joins, hashes and stores the bytes as blobs of the `net` event; it never parses them. |
| E26 | Capture and decoding never slow or fail the traffic: bounded queues, a full queue drops and marks a gap, a panic is recovered. With both on and off the guest receives the same bytes. |
| E27 | One new call `eventBlob(run, event, name)` returns at most 4 MiB of one blob that the event names. The XPC protocol number rises to 4. |
| E28 | A row opens a window made for its kind (amendment C15 replaces the expansion in place of spec 5.5): a request has Overview, Request and Response (headers as a table, the body as ordered JSON when it is JSON, else as text); a tool has Input, Result and Details; a prompt, an answer and a note have Text and Details; every other kind has Details. The app parses captured bytes only to show them, bounded by the 1 MiB of a part. |
| E29 | The Timeline gets a header with the lanes Input, Model and Tools and the views Duration, Turns and Calls; rows are grouped by turn. |
| E30 | Building goes to the smaller builders, also for boundary code (the owner's usage rule); one independent review, one round of fixes (E12). |

### Tasks

One owner per file. Order: G1 and A1 side by side; then G2 and D1 side by side; then A2; S1
(session settings) is planned in section 3d when its survey is read.

| Task | Builder | Files | What |
|---|---|---|---|
| G1 | Go, boundary | `gateway/internal/wire/*` | Records `event` and `capture`, the field `captureKey` of `exchange`, limits, strict decoding, fixtures, fuzz |
| G2 | Go, boundary | new `gateway/internal/anthropic/`, `gateway/internal/proxy/*`, `gateway/cmd/av-proxy/main.go` | The decoder (E19 to E24), the capture tee (E25, E26), the negative tests of the survey, section "Wave 2" |
| D1 | Swift, boundary | `daemon/aviaryd/Gateway/GatewayWire.swift`, `RecordSink.swift`, `daemon/aviaryd/Storage/Event*.swift`, `daemon/aviaryd/Daemon/Service/EventRequests.swift`, `shared/AviaryKit/Sources/AviaryKit/XPC/*`, their tests | The Swift mirror of G1, events written from `event` records, captures joined to the `net` event as blobs, `eventBlob`, protocol 4 |
| A1 | App | `apps/Aviary/Features/Runs/*`, `apps/Aviary/Core/Sources/{SessionUse,EventRows,RunTimelineModel,TraceLanes,EventDetail}.swift` and tests, `apps/Aviary/DesignSystem/Components/{TimelineRow,SessionPanel,SwimlaneStrip,EventDetailWindow,JSONText}.swift`, render tests, `RENDER_NAMES` | E18, E28 without captured bytes, E29, the panel per the contract, one shared `EventFeed`, removal of `RunDetailPane.swift` and `RunInfoTab.swift` |
| A2 | App | as A1, and `apps/Aviary/Core/Sources/DaemonClient.swift` | The Request and Response tabs and long text through `eventBlob` |

## 3d. Session settings (3 December 2026)

What exists (survey of 3 December): the only change to a running run is `allow-rule`, which
adds one rule without a credential (spec 13.8); the daemon call `allowRule` exists and no
client uses it; nothing reads a live run's policy back; there is no remove.

| Id | Ruling |
|---|---|
| E31 | The right panel gets a part "Session settings". It shows, read from the daemon and refreshed with the events: the profile, the network mode (allowlist or open), the rules (host, port, methods, paths, whether a credential is attached, whether the rule was added during the run), the credential slots by name, the file mode, how changes are applied, and whether the agent runs with its own permission prompts off. |
| E32 | Changes while the run is live: add an allowed host (the existing `allowRule`), and remove a rule that was added during the run (new control message `remove-rule`, amendment C16 to spec 13.8). A rule of the start configuration and any rule with a credential cannot be removed. A removal counts for new requests; an open connection goes on. Both changes are written as a `system` event of the host, so the trace shows who changed what and when. |
| E33 | Not built: switching the network mode of a live run (spec 13.8, TODO-9). It touches all three helpers and is the owner's decision. The panel shows the mode and says that it is fixed for the run. |
| E34 | New call `runPolicy(run)`, read only. The daemon keeps the full rules of a live gateway, not only their ids. For an ended run the call gives the frozen configuration and the ids added during the run. |

Tasks, each done by the builder that owns the files: G3 (Go: `remove-rule` in `wire`,
`av-proxy` and `av-injector`, with tests that a start rule and a credential rule are
refused), D2 (Swift: the push, `runPolicy`, `removeRule`, the events), A3 (app: the part in
the panel and its model).

### Review and outcome of wave 2 (3 December 2026)

| Id | Ruling |
|---|---|
| E35 | One independent review of the trust-boundary code found no High finding, 3 Medium and 8 Low. One round of fixes closed all of them. M1: a late HTTP/2 handler could panic `av-proxy` through the stream's wait counter; the stream now refuses a late exchange under a lock. M2: a closed connection held its stream slot while capture drained; the slot is now freed at once. M3: a hostile JSON body froze the app; formatting is now done once, off the view, with caps of 256 KiB of input and 1 MiB of output. No second review pass, by the owner's rule. |
| E36 | Redaction in capture goes by header name: the five names of E25 and any name that ends in `-api-key`, `-token`, `-secret` or `-auth`, plus `x-auth-token` and `x-amz-security-token`. `av-proxy` never sees an injected value, since the swap happens in `av-injector` after it. A value the guest sends under another name is stored as sent. |
| E37 | `agentSkipsPermissions` is always false for now: the run code does not pass `skipPermissionsArgs` to the agent. |

Gate on 3 December 2026, run by the managing session after the fixes: `go test -race ./...`,
`swift build --build-tests`, the eight Swift test targets, `make lint`, `make test-xcode` and
`make app` all passed. Not run: `make m4-gate` and any run on a real VM.


## 3e. Wave 3: live network mode, agent permissions and Changes in the run's page (3 December 2026)

The owner asked for these on 3 December 2026 after his first try of wave 2.

| Id | Ruling |
|---|---|
| E38 | The runs list has no button at all. Stop, Review changes and every other action live in the run's own page. The page gets a third tab, Changes, beside Timeline and Network. It holds what the Review page holds for that run: change sets, the diff, Apply, Discard and Undo. The Review page in the sidebar stays. |
| E39 | The network mode of a live run can be switched (amendment C17, which decides TODO-9). New control message `set-mode` with one field `mode` (`allowlist` or `open`), sent to every helper that enforces the mode. It holds for new connections and new requests. On a switch to `allowlist` a helper closes each open connection that the rules do not allow; on any doubt it closes. The switch holds for the run only and is not written to the project file. Each switch is a `system` host event with note `mode-changed`. A helper that cannot apply it ends the run, as for any bad control message. |
| E40 | New calls `setNetworkMode(run, mode)` and `setAgentPermissions(run, mode)`; the protocol number goes to 5. `RunPolicyReply` gains `agentPermissionMode` and drops `agentSkipsPermissions`. |
| E41 | Agent permissions (amendment C18): one setting. Two values work in this wave: `ask` and `skip`, stored as `run.agent.skipPermissions` in the project file; `skip` makes the run pass the adapter's `skipPermissionsArgs` to the agent. `acceptEdits` is named in the protocol and refused, because the adapter file has no arguments for it yet. A running agent process cannot be told from outside, so a change is saved for the project and holds from the next start of the agent; the panel says so. For that reason the change also works on an ended run. A change is a `system` host event with note `agent-permissions-changed`. Open mode does not fix the value in this wave; the reply field `agentPermissionsFixedByOpenMode` exists and is always false. |
| E42 | The session settings panel shows a picker for the network mode on a live run and a picker for the agent permissions. Nothing is shown as changed before the daemon's answer. |
| E43 | Fault found on the owner's first real run: the reader refused `event` and `capture` from `av-proxy`, which ended every run. Fixed in commit a9cb678. Lesson: a new record type needs a test through the run's reader, not only through the decoder. |

| E44 | Review of wave 3 (one pass): 1 High, 1 Medium, 7 Low. High: a run started in open mode kept its opened agent rules (amendment C12) after a switch to allowlist, and the reverse. Fix: `set-mode` carries a second required field `agentRules`, the agent's own rules as at a start in the new mode; the helpers replace them by id together with the mode. Medium: a WebSocket or a request in flight that the new policy refuses is now closed by a switch to allowlist. Low points closed: one send lock per gateway; the stricter helper gets the message first; no event for a switch that changes nothing; an ended run shows the mode it ended in; the edit of the project file refuses unusual line breaks and aliases and checks that nothing else changed. Left open: the reply shows the saved agent permission, not the one the live run started with. |

Tasks: G4 `set-mode` in the helpers (builder-boundary); D3 the two calls, the events, the
agent's arguments (builder-boundary); A4 the Changes tab, the list without buttons, the two
pickers (builder). One independent review of G4 and D3, one round of fixes.

## 3f. Wave 4: real traffic, lanes, the map and the agent form (3 December 2026)

The owner ran wave 3 for real and asked for these. Rulings:

- E45. The decoder takes what real requests hold. A message with a role other than `user`
  and `assistant` is not a turn; its text is shown as a `system` note `reminder`. A short,
  one-line system block that starts with `x-anthropic-billing-header:` changes on every call
  and is left out of the prompt and of the thread id. A longer block or one with a line
  break is shown, so the prefix cannot hide a prompt. `TestReplay` replays captured calls
  from `AVIARY_REPLAY_DIR`; captures are private and never committed.
- E46. The detail window's fetch does not belong to the view's task, so a cancelled load
  cannot leave a part on "Loading...". A cancelled caller starts no new fetch.
- E47. The lanes (Input, Model, Tools) are always at the top of the Timeline tab, with
  Duration, Turns and Calls above and a time axis below. A drag, the "Select turn" menu or
  "Select this turn" picks a time range; the rows show only that range. Tool rows show
  their duration.
- E48. Agent permissions keep the two stored values of E41. The picker shows them as
  "Ask each time" and "Allow all", with a help line.
- E49. The Allowed part shows equal rules once, says in open mode that all hosts are
  allowed, and in allowlist mode has "Allow all hosts", which switches to open mode through
  the path and confirmation of E39.
- E50. `aviary <agent> run ...` is the main form (amendment C19). The agent's name comes
  from the definition files; `aviary run` stays and uses the default agent.
  `docs/adding-an-agent.md` lists what a new agent needs and what is not yet modular.
- E51. The Network tab has a world map (amendment C20). Places come from the addresses the
  injector really dialled, sent in `networkCoverage` as `destinations`; pool, private and
  loopback addresses are left out. The lookup is offline. The country table is in the
  repository; the city table (about 89 MB) is built by `make geo-data` and is not in git.
  Approved downloads: DB-IP Lite country and city (CC BY 4.0) and Natural Earth 110m.
- E52. Review of wave 4: no High, two Medium (the billing prefix could hide a prompt; a
  cancelled load went on to other parts), both fixed. Report: `.build/m5w4-review.md`.
  Left open: an unknown role is always shown as a reminder; two sessions with the same
  start share a thread.

## 3g. Wave 5: turns on the lanes, zoom, one time range, live Changes, Files and Memory (3 December 2026)

The owner's feedback after his real run of wave 4. Tasks: A9 and A10 (app), D6 and D7 (daemon).

- E53. Turn boundaries are lines across all lanes, labelled "Start" and "Turn N".
- E54. Idle time is cut by the existing "Turns" view of the lanes, and that view is the
  default (the owner's word). "Duration" shows the full time axis. A cut gap has no event
  of any lane, is longer than 30 s and longer than 5% of the run, and shows a break mark
  with its length.
- E55. Zoom is a view, not a filter. The lanes and the map each have zoom and pan; rows are
  not filtered by zoom. The lanes open on the longer of the last 10 minutes and the last
  2 turns; "Fit" shows the whole run. The owner's "10 seconds" was a guess; 10 minutes
  suits a run whose turns take minutes.
- E56. With no range selected and no pan, the lanes follow the present and the row list
  stays at its end. "Latest" returns to that state.
- E57. One selected time range belongs to the run's page and limits the Timeline, the
  Network rows and map, Changes and Memory. In a range the map is built from events joined
  to destinations by host name, and its caption says so.
- E58. Changes of a running run. Cause of the owner's report: changes were computed only
  after the run ended. Now the daemon diffs the baseline against the VM's shared workspace
  when a turn ends and stores a live change set (checkpoint number 0). It only reads: no
  commit, ref, index change or file in the project folder or its `.git`, which a test
  checks byte for byte. This replaces the owner's idea of a temporary commit per turn,
  with the same result and no trace. A live set cannot be applied or discarded. Each file
  carries the time and turn it was first seen changed; the final change set inherits them.
- E59. Live refreshes are bounded: one diff start per run per 10 s, with one trailing
  refresh. The protocol number stays 5; all new fields are optional.
- E60. "Files" and "Memory" lanes and a "Memory" tab are derived from the agent's own tool
  calls (Edit, Write, MultiEdit, NotebookEdit). Memory is a path with a `memory` folder
  under `.claude`, or `CLAUDE.md`, `MEMORY.md`, `AGENTS.md`; one table in Core. The tab
  shows a diff per write and says that changes made another way are not shown.
- E61. Review of wave 5 (daemon part): no High, three Medium (no gap between refreshes; the
  first-seen map in every summary; a live set left behind), four Low. One fix round closed
  the Mediums and two Lows. Open: the turn-end check fires per batch (the gap absorbs it);
  no cleanup of a left-over live set at daemon start for runs that recovery does not visit.

## 3h. Wave 6: the owner's points after wave 5 (3 December 2026)

Wave 6 has its own plan: `docs/plans/m5-wave6-plan.md` (rulings E62 to E84, steps 1 to 6,
the owner's findings F1 to F5 in step 5b) and `docs/plans/m5-wave6-step5c.md` (run size and
clean-up, rulings E85 to E94). Amendments C23 to C32. Owner test steps: section 16 of
`docs/owner-test-plan.md`.

## 4. Done when

- Every acceptance command of T1 to T5 passes, and `make m4-gate` passes.
- The Timeline and Network tabs show a run's events in the app, checked by render tests and
  by the owner's steps in `docs/owner-test-plan.md`.
- What nobody verified is listed in that file.
