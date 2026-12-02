Summary: 0 High, 2 Medium, 7 Low

# M3 review B2: model API check, av-proxy, av-injector

Scope: uncommitted work on top of 581cd9c in `gateway/internal/modelcheck/`,
`apps/Aviary/Resources/rules/*.json`, `gateway/internal/proxy/`, `gateway/cmd/av-proxy/`,
`gateway/internal/inject/` and `gateway/cmd/av-injector/`. Read-only review. One Go test was
run in a temporary copy of `gateway` outside the repository (B2-1); the copy was deleted.

No path was found that sends a secret to a host other than the slot's exact host, over
anything but verified https. No path was found that lets the guest skip the policy or the
model API check.

## B2-1 Model API body check can use gigabytes of host memory

- Severity: Medium
- Where: `gateway/internal/proxy/exchange.go:293-296`, `gateway/internal/modelcheck/check.go:189`,
  `gateway/internal/modelcheck/json.go:91` (the `value` tree)
- What is wrong: av-proxy reads each model API body into memory, up to 32 MiB, and then
  builds a full tree of `value` structs from it. Each small JSON item ("0,") becomes a
  struct of about 72 bytes plus slice growth. The limits (depth 64, 100,000 items per array)
  do not cap the total number of items. Nothing caps the bytes held across requests: a VM
  may hold 512 connections, each with up to 100 HTTP/2 streams. Survey G3 sets a 64 MB
  buffer budget per VM.
- Failing case: test run. One 32 MiB body of nested arrays of `0` passed to `parse` with
  the real body limits allocated 6,446 MiB and parsed without error. A guest that sends a
  few such requests at once to an allowed model host can push av-proxy, and the Mac, out of
  memory. The run ends; other runs on the Mac may suffer.
- Smallest fix: add a total item cap to `parse` (for example 1 item per 16 body bytes, or a
  fixed 1,000,000), and a per-VM byte budget (a weighted semaphore of 64 MB) that each
  buffered model body must take before `io.ReadAll`; refuse with 503 when it is full.

## B2-2 The answer mask misses a secret in a compressed, encoded, split or cut-off form

- Severity: Medium
- Where: `gateway/internal/inject/mask.go:116-190`, `gateway/internal/inject/exchange.go:199`
  and `:279`
- What is wrong: the injector masks only the raw secret bytes (and the base64 basic pair) in
  an answer. The guest chooses `accept-encoding`, it passes to the upstream server, and a
  gzip or brotli answer passes back unchanged, so the mask cannot see the secret. The mask
  also misses the secret in JSON escape (`\u00..`), percent or base64 form of a header
  secret, a secret split across two WebSocket frames (each frame is masked alone), and the
  last bytes at the end of a body: at EOF the held-back bytes are sent unmasked, so an
  answer that echoes all but the last byte of the secret passes.
- Failing case: not run (needs a server). Condition: the slot's host reflects the request
  headers in its answer (a debug or echo endpoint, an error page that quotes the
  `authorization` header, a WebSocket echo). Then the guest sends `accept-encoding: gzip`
  with the placeholder and reads the real secret from the decompressed answer.
- Smallest fix: on a swapped request, replace the guest's `accept-encoding` with
  `identity`, and refuse an answer whose `content-encoding` is not empty or `identity`.
  For WebSocket, keep a holdback across frames as the body reader does. At EOF, mask a
  held-back tail that is a prefix of a secret instead of sending it. Also mask the
  percent and JSON-escaped forms of each secret.

## B2-3 A failed socket pair ends the whole run

- Severity: Low
- Where: `gateway/internal/proxy/exchange.go:190-195`
- What is wrong: any error from `Injector.Open` (a socket pair) answers 502 and then calls
  `s.fatal(ErrInjectorLost)`. Running out of file descriptors is a normal, temporary error.
  With up to 512 streams times 100 HTTP/2 streams, a guest can reach the descriptor limit
  and end its own run. It cannot hurt another run, so the effect is small.
- Failing case: not run.
- Smallest fix: treat `EMFILE`, `ENFILE` and `ENOBUFS` as a 503 for that request only; keep
  the fatal path for a closed injector channel.

## B2-4 Builder gap 1: av-proxy does not see a placeholder in an encoded body or a WebSocket frame

- Severity: Low
- Where: `gateway/internal/proxy/exchange.go:355-357` (`containsPlaceholder`), `:446-449`
  (`RelayFrames` with a nil observer)
- What is wrong: av-proxy looks for the raw lowercase prefix only. A placeholder in base64,
  in a JSON `\u` escape or in a WebSocket frame passes av-proxy. The injector then catches a
  whole placeholder in one frame, but not one split across frames or encoded.
- Seriousness: a placeholder is worth nothing outside the injector, and the injector never
  swaps it outside the slot's header field. So nothing leaks. The cost is a missed alert:
  the owner is not told that the agent tried to move a placeholder (G5).
- Failing case: not run.
- Smallest fix: pass an observer to `RelayFrames` on the up path that runs the same check
  as the body guard, with a tail kept across frames. Accept that encoded forms stay a known
  gap and say so in the spec notes.

## B2-5 Builder gap 2: the injector cuts a request after its head, with the secret already sent

- Severity: Low
- Where: `gateway/internal/inject/exchange.go:107-110` and `:161-175`,
  `gateway/internal/inject/mask.go:37-53`, `gateway/internal/proxy/exchange.go:175-183`
- What is wrong: on a credential rule, av-proxy does not check the body. The injector
  writes the head, with the real secret, to the correct host, then stops when a placeholder
  shows in the body. Bytes of the placeholder before the read that completes it have also
  gone out.
- Seriousness: no leak; the secret only reaches its own host over verified https. Two side
  effects: (1) a placeholder in the conversation (for example an environment dump in a tool
  result) makes every later model request fail with 403 and an alert, so the agent is stuck
  for the rest of the run; (2) part of a placeholder reaches the model host.
- Failing case: not run.
- Smallest fix: on schema rules the body is already buffered in av-proxy; check it there
  for the placeholder before the injector is opened, and in the injector check the whole
  buffered body before writing the head when the length is known and under the rule limit.

## B2-6 The injector does not repeat the model API schema check

- Severity: Low
- Where: `gateway/internal/inject/exchange.go:42-115`
- What is wrong: the injector checks the decision, the slot and the placeholder, but not
  the body schema. A compromised av-proxy can send a model request with a server-side tool
  (for example `web_fetch`) under the real credential. The model host then fetches any URL,
  which goes around allowlist mode. This matches the trust split in the plan, where av-proxy
  owns the schema check, so it is noted, not a defect of this wave.
- Failing case: not run.
- Smallest fix: run `modelcheck.CheckBody` in the injector on schema rules too (the body is
  bounded by the rule limit), or record the gap in the threat model.

## B2-7 The run CA key stays in memory as a base64 string

- Severity: Low
- Where: `gateway/internal/proxy/proxy.go:216-217`
- What is wrong: `readCAKey` wipes the key bytes, but first makes
  `base64.StdEncoding.EncodeToString(k.Key.Reveal())`. That copy is an immutable Go string.
  It cannot be wiped and lives until the garbage collector reuses the memory. G12 asks that
  the key is never kept longer than needed.
- Failing case: not run. Needs a memory read of av-proxy (a core dump or the same user
  attaching a debugger).
- Smallest fix: give `ca` a constructor that takes the raw key bytes, or encode into a
  `[]byte` with `base64.StdEncoding.Encode` and wipe that buffer after parsing.

## B2-8 A compressed request body on a schema rule is not refused by name

- Severity: Low
- Where: `gateway/internal/proxy/exchange.go:292-320`, `gateway/internal/modelcheck/check.go:183`
- What is wrong: the model check reads the raw body bytes and never looks at
  `content-encoding`. A gzip body fails as malformed JSON, which is safe. Brotli and zstd
  have no fixed magic, so the result depends on the bytes. Any body the server would
  decompress and the checker reads as valid JSON would pass unchecked. This is unlikely,
  but the rule should not rest on luck.
- Failing case: not run.
- Smallest fix: on schema rules, refuse a request with any `content-encoding` other than
  empty or `identity`, before the body is read.

## B2-9 An allow-rule that names a credential can change or disable a slot's host

- Severity: Low
- Where: `gateway/internal/inject/inject.go:357-377`, `gateway/internal/wire/control.go`
  (`Rule.validate`)
- What is wrong: the injector derives each slot's host from all rules that name the slot,
  including rules added later by `allow-rule`. A later rule with another host disables the
  slot (fails closed); a replaced rule moves it. The wire format does not forbid a
  credential on an allow-rule. aviaryd is trusted, so this needs a bug there, but A-1 (slot
  host is an exact name fixed at start) is then enforced only by aviaryd.
- Failing case: not run.
- Smallest fix: fix the slot hosts from the start frame only, and refuse an `allow-rule`
  that names a credential or changes the host of a rule that does.

## Not checked

- `httpcanon` and `netstack` internals (other reviewer), beyond what this scope calls.
- The address guard and DNS rebinding logic of `netcheck` (wave A).
- Whether the `wire` frame reader wipes its buffer after a `ca-key` or `injector-config`
  frame.
- aviaryd, which builds the start, allow-rule and injector-config frames.
- Sandbox profiles and `tests/security/` (another agent was writing them).
- Anything on a real network or VM: real TLS to Anthropic, real echo behaviour of slot
  hosts, real descriptor and memory limits of the helper processes.
