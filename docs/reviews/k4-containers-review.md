# K4 review: container list and log frames

Independent security review of the uncommitted K4 changes (guest proto, `run/containers*.go`,
agent `control.go` and `agent.go`, `ControlMessage.swift`, `GuestChannels.swift`,
`BuildDriver.swift`, `limits.json`). Reviewed on 14 December 2026.

Result: no blocker. 3 should-fix, 6 nits.

Exercised: `go test -race -count=1 ./internal/proto/... ./internal/run/... ./internal/agent/...`
passed (log `.build/k4-review-test.log`). Not exercised: Swift tests, a real VM, a real Podman.

## What holds

- Ids in a Podman path: only `IsContainerID` (12 to 64 lowercase hex) reaches a URL, on both
  `Act` and `WatchLog`, and only an id of the last list sent (`known`, `WatchLog` under `w.mu`).
- Hostile server: no redirect (`ErrUseLastResponse`), no proxy, header bytes 64 KiB, list 4 MiB,
  inspect 1 MiB, list and inspect 5 s, action 30 s, log rate 256 KiB per interval per container,
  at most 4 logs. The demux never allocates a length from the stream.
- Texts: `cleanText` replaces C0, C1, DEL, U+2028/2029 and escapes Cf (bidi, zero width); invalid
  UTF-8 becomes U+FFFD; cut at 256 bytes. Worst `containers` frame is about 440 KB, under 1 MiB.
- Protocol 9 host: the guest sends no container frame unless asked; the host refuses them from a
  guest below 10 and from a build VM.
- Run end: `stopContainers` cancels actions, waits for them and for every watcher goroutine
  before `agentExited` is sent; a frame cannot go out after it (`containersMu`).
- Swift decoder: exact key sets, row count, id, state enum, text class and length, exit code and
  sequence ranges, base64 length checked before decoding.

## Should-fix

### SF-1. Socket path can be swapped between the checks and the connect
- File: `guest/linux/internal/run/containers.go:154-181`
- Scenario: the agent owns `/run/user/1000`. After the three `Lstat` checks pass, it renames
  `podman` and puts a symlink in its place pointing at any directory, for example
  `/run/systemd` or a root service's socket folder. Root follows the symlink and `connect()`s,
  bypassing the socket file's permissions. The peer uid check then closes the connection before
  any byte is written, so no request reaches the other service. What remains is the connect
  itself: a socket-activated service with `Accept=yes` starts an instance, and a service that
  trusts `SO_PEERCRED` sees a root client connect and disconnect.
- Fix: open the path without following symlinks and connect through the descriptor. Use
  `openat2(RESOLVE_NO_SYMLINKS | RESOLVE_BENEATH)` from an `O_PATH` descriptor of
  `/run/user/<uid>` to get an `O_PATH` descriptor of `podman.sock`, `fstat` it (socket, uid),
  and `connect` to `/proc/self/fd/<n>`. Keep the `SO_PEERCRED` check.

### SF-2. The held-answer budget is checked outside the lock that adds the answer
- File: `guest/linux/internal/agent/control.go:781-795`
- Scenario: `sendContainerFrame` reads `len(a.answers)` under `answersMu`, unlocks, then calls
  `reply`. The poll goroutine and up to 4 log goroutines can all pass the check at 7 and add 5
  frames (12 kept). A `Watch` off then on, or a `containerLogWatch` off then on, starts a new
  goroutine while the old one can still be in `Send` (the `follow` loop calls `Send` before it
  looks at `ctx`), so there can be more than 5 at once. That leaves fewer than 4 of the 16
  `HeldLimit` slots for `agentExited`, `status` and agent-triggered answers such as
  `accessRequest`. Past 16, `reply` drops the oldest kept answer, which can be `agentExited`.
- Fix: add a `replyIfKeptBelow(m, max) bool` that checks and appends under `replyMu` and
  `answersMu` in one step, and use it in `sendContainerFrame`. Check `ctx.Err()` before the
  first `Send` in `follow` (`containers.go:513-520`).

### SF-3. Container frames would end the run at the host until K5 routes them
- File: `daemon/aviaryd/Runs/RunCoordinator.swift:2036-2055` (`startPump`)
- Scenario: `GuestChannels` now passes `containers` and `containerLog` to `inbound`. The pump
  sends every message not named in its switch to `inbox.postGuest`. A guest of protocol 10
  sends them only after `containerWatch`, which no host sends yet, so nothing breaks today. Once
  K5 sends `containerWatch`, log chunks posted to the run's inbox can fill it and end the run
  with `.flood`, or a wait of the run can read them as unexpected events.
- Fix (in K5): handle `.containers` and `.containerLog` in the pump's switch, beside
  `.accessRequest`, and `continue`, so they never enter the inbox. Add a test that 1000 log
  chunks do not end the run.
- Owner: K5 owns this fix; K4 leaves `RunCoordinator.swift` unchanged.

## Nits

- N-1. `guest/linux/internal/run/containers.go:248-264`: duplicate ids in a hostile list pass
  `Containers.Validate` and the Swift check. A SwiftUI list keyed by id misbehaves. Drop
  duplicates in `List`; refuse them in both validators.
- N-2. `containers.go:495-536`: a log watch on a removed container retries every interval for
  ever and writes a console line each time (404 on inspect). Log once per error text, as
  `publish` does, or stop the watch after the id leaves the list.
- N-3. `containers.go:374-386`: a hostile server that answers with a different status each
  time gets one console line per interval. Rate-limit the line.
- N-4. `guest/linux/internal/agent/control.go:744,769`: `containersEnded` stays true, so a
  second run in the same guest boot never gets containers. Fine if a VM serves one run; write
  that down, or reset it in `configureRun`.
- N-5. `containers.go:228-243`: a 4 MiB list is decoded into Go maps and slices every 2 s
  (tens of MB churn). Consider 1 MiB, which still holds 200 real rows.
- N-6. Host display (K6): the host checks only `singleLine`, so a compromised guest can send
  bidi or zero-width characters in names, and log bytes may hold terminal escapes. K6 should
  escape `Cf` in texts and render log bytes as plain text, never through a terminal emulator.
