# M3 review C2: stream hand-over and review finding C-1

Totals: High 0, Medium 0, Low 4

Scope: the stream hand-over between av-proxy and av-injector
(`gateway/internal/proxy/injector_channel.go`, its caller in `gateway/cmd/av-injector/main.go`,
`gateway/internal/proxy/injector_transit_test.go`) and the fix for finding C-1 (`RunGateway.push`,
both `addRule` functions, `LiveAllowRules.add` and the three tests). Nothing else was reviewed.

## Findings

### C2-1 (Low): a send can block while holding the lock that the ack reader needs

- **File:** `gateway/internal/proxy/injector_channel.go` lines 74 to 92 (`readAcks`) and 121 to 136
  (`send`); `gateway/internal/proxy/injector_channel.go` line 194 (the ack write in
  `ReceiveInjectorStream`).
- **What is wrong:** `send` holds `mu` across a blocking `WriteMsgUnix`. `readAcks` reads one ack
  byte, then waits for `mu`, and handles only one ack per lock. av-injector writes each ack with a
  blocking write from its only accept goroutine, before it reads the next message. That is a wait
  cycle: av-proxy waits for room in av-injector's receive buffer while holding `mu`; `readAcks`
  waits for `mu`; av-injector waits for room in av-proxy's receive buffer.
- **Failure scenario:** under a long burst of concurrent requests, senders keep taking `mu` and
  `readAcks` gets it about once per round of waiting senders, so unread acks pile up. Once about
  8 KiB of acks wait in av-proxy (the macOS default buffer), av-injector blocks on its ack write
  and stops reading messages. av-injector's buffer then fills, the next `WriteMsgUnix` blocks with
  `mu` held, and `readAcks` can never take `mu` again. Every request hangs until the run stops. It
  needs thousands of streams in flight, so it is unlikely for one agent, but nothing rules it out.
- **Suggested fix:** keep the ack bookkeeping off the write lock. Use one mutex for writes and a
  second one for `unacked` and `broken`. In `send`, append the descriptor to `unacked` before the
  write (so an ack can never arrive for an entry that is not there yet), then write under the write
  mutex only. On a failed write, mark broken and close every held descriptor under the second mutex.
  Let `readAcks` read a buffer of acks and close one held descriptor per byte under one lock.

### C2-2 (Low): an av-injector that does not ack makes av-proxy hold descriptors without limit

- **File:** `gateway/internal/proxy/injector_channel.go` line 134 (`c.unacked = append(...)`).
- **What is wrong:** nothing bounds `unacked`. Before the fix, av-proxy closed its copy at once, so
  a stalled av-injector used up its own descriptors. Now av-proxy keeps one descriptor per stream
  until the ack. Also, while av-proxy still holds that copy, a stream that av-injector closes
  without an ack never shows end of file or EPIPE to av-proxy. The read side ends by the idle
  timeout, but `inj.Write` in `gateway/internal/proxy/exchange.go` (lines 236 to 240) has no write
  deadline and can block until the run stops.
- **Failure scenario:** a broken or hostile av-injector takes each stream and never writes `K`.
  av-proxy collects descriptors until `socketpair` fails, and then every request gets
  "no stream" (503); accepting new guest connections may fail too. av-injector holds the run's
  credentials, so a hostile one is already worse than this; the harm is a denial of service that
  now lands in av-proxy instead of av-injector.
- **Suggested fix:** cap `len(unacked)` (for example at av-injector's stream limit plus a margin)
  and treat a send over the cap as a broken channel, so the run stops with a clear reason. Set a
  write deadline on the injector stream for the request head and body.

### C2-3 (Low): the daemon reserves an id the helpers refuse at the rule limit, and two pushes can reach the helpers in different orders

- **File:** `daemon/aviaryd/Gateway/RunGateway.swift` lines 480 to 501 (`push(allowRule:)`);
  `gateway/internal/proxy/proxy.go` line 381 and `gateway/internal/inject/inject.go` line 403 (the
  `MaxRules` checks).
- **What is wrong:** the C-1 fix closes the id gap fully: the daemon's `ruleIDs` comes from the same
  start frame the helpers get, the id is taken under the lock before the send, and both helpers
  refuse a repeated id. But `push` does not check the rule count against `GatewayWire.maxRules`
  (1024). Both helpers refuse a rule past the limit and only log it. Also, `push` writes the frame
  to av-proxy and then to av-injector with no lock across the two writes, so two concurrent pushes
  can reach the helpers in different orders.
- **Failure scenario:** a run holds 1023 rules. Two `aviary allow` calls run at once with ids A and
  B. av-proxy gets A then B and keeps A; av-injector gets B then A and keeps B. The helpers now hold
  different rule lists: requests for A's host pass av-proxy and are refused by av-injector, and B's
  host is refused by av-proxy. This fails closed, so no secret leaks. In the plain case without a
  race, both helpers refuse the 1025th rule, but the daemon still reports it as in force and saves
  it to the project file, so later runs may fail at start (the start frame refuses more than 1024
  rules).
- **Suggested fix:** in the same `state.withLock` that inserts the id, refuse the push when
  `ruleIDs.count >= GatewayWire.maxRules`. Serialise whole pushes (both sends) with one gateway lock
  so every helper sees allow-rule frames in the same order.

### C2-4 (Low): the slow-receiver test can report from a goroutine after the test has ended

- **File:** `gateway/internal/proxy/injector_transit_test.go` lines 49 to 68.
- **What is wrong:** `wg.Wait` waits only for the receiving goroutine. The sending goroutines may
  still run, and they call `t.Errorf` on failure.
- **Failure scenario:** a late failure in a sender (for example a read deadline hit on a slow
  machine) calls `t.Errorf` after the test function returned. Go then panics with "Log in goroutine
  after Test... has completed", which hides the real failure. Also, the test only shows the bug on
  macOS; on Linux it would pass without the fix.
- **Suggested fix:** wait for the senders too (fill `sem` to its capacity, or use a second
  WaitGroup) before the test returns. Add a short note that the test is meaningful only on macOS.

## No finding

- **Fix 1, descriptor handling:** each held descriptor is closed exactly once: on its ack, on a
  break in `readAcks`, or in `send` when the write fails. A broken channel refuses every later send
  before it appends, so no descriptor is added after the clean-up.
- **Fix 1, order of acks and streams:** av-injector acks only after a fully checked message, and any
  error from `ReceiveInjectorStream` ends its accept loop (`acceptLoop` calls `fatal`), so a refused
  message never shifts later acks onto the wrong stream. `send` appends under the same lock as the
  write, so an ack cannot arrive before its entry.
- **Fix 1, end of file after the ack:** av-injector writes the ack before it can close the stream,
  so av-proxy closes its copy first and then sees end of file or EPIPE. `TestProxySeesTheEndOfAnAnsweredStream`
  would fail if av-injector stopped sending acks.
- **Fix 1, channel break and stop:** a break closes every held copy, so those streams end at
  av-proxy. When av-proxy stops, `main` closes the channel, `readAcks` ends and closes the rest.
  A stray or early `K` from av-injector can only break the channel or bring back the old loss for
  its own streams; it gives no new power.
- **Fix 2, failed send:** the id stays taken, but `fail` stops the gateway and later pushes get
  `invalidState`, so this does no harm. A refused or failed push throws before
  `LiveAllowRules.add` reaches `store.save`, so nothing is written to the project file.
- **Fix 2, id comparison:** Swift string equality is at least as strict as Go's byte equality, so
  the daemon never sends an id that a helper would treat as taken.
- **Fix 2, tests:** all three tests fail if the fix is removed. The Swift test checks the exact
  frames each helper received; the Go tests check that the older rule's host still passes and the
  new host is refused.

## Review of ruling G25 (2 December 2026)

A separate reader checked only the G25 change: the base build's Node.js and agent installs as
host build steps. Totals: High 0, Medium 0, Low 2. Neither is fixed in wave C.

- **G25-1 (Low):** `BaseImages.swift`, the `try?` fallback to the verify step alone. It cannot
  be reached, because `checkStart` already resolves the install script. If it were reached,
  the build would fail at `agent.verify`, not succeed. Suggested fix: throw instead.
- **G25-2 (Low):** the path of the Node.js install script is written once in Swift
  (`BuildJob.nodeInstallScript`) and once in Go. No test compares them. If one changes alone,
  step 1 fails at build time. Suggested fix: a test that compares the Swift constant with the
  golden cloud-init file.

No finding on: the user and path of each step, step order and failure handling, and the removal
of the build CA from the finished image. Not traced: the code that discards the image after a
failed step.
