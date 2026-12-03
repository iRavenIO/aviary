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

## 4. Done when

- Every acceptance command of T1 to T5 passes, and `make m4-gate` passes.
- The Timeline and Network tabs show a run's events in the app, checked by render tests and
  by the owner's steps in `docs/owner-test-plan.md`.
- What nobody verified is listed in that file.
