# Review of stages E6, F2 and F3 (uncommitted, 11 December 2026)

Independent security review of three uncommitted pieces: "Take the Mac's version" (E6), the
Codex sign-in file reader (F2) and the gateway rule set `openai-chatgpt` (F3). Read only; no
code was changed.

Result: no blocker, 1 should-fix, 3 nits.

Exercised: `swift test --filter 'MacSyncTake|MacSyncGate|MacSyncWriter|LiveMacSync|MacSyncAPI|RunHostFile'`
(59 tests, all pass) and `go test ./internal/openai/ ./internal/policy/ ./internal/inject/ ./internal/proxy/`
in `gateway/` (all pass). Not exercised: a real run, a real `~/.codex/auth.json`, a real call
to chatgpt.com.

## Should-fix

### S1. The ChatGPT token is bound to the host, not to the Codex path

- Where: `daemon/aviaryd/Runs/LiveRunParts.swift:1538`
  (`guard stored.hosts.contains(rule.host)`).
- What: a rule may carry a slot's secret when the slot lists the rule's host. The path is not
  checked. The gateway tests prove that the injector honours a rule's `Paths`, but nothing
  makes the rule that names the `openai-chatgpt` slot keep
  `Paths: ["/backend-api/codex/responses"]`.
- Scenario: a project config (for example one the agent wrote and the person applied) adds
  `{host: chatgpt.com, credential: openai-chatgpt}` with no path. The run starts. The
  gateway then puts the person's ChatGPT session token on any chatgpt.com call, such as
  `GET /backend-api/conversations`. The agent can then read the person's chat history,
  memory and account settings. An API key on api.openai.com reaches much less private data.
- When it becomes live: task F4. Today a `hostFile` way cannot be chosen, because
  `DaemonAPI.chooseLink` refuses it (`linkSource` is nil). So no slot holds the marker yet.
- Fix: for a slot read from `allowedHostFiles`, refuse any rule that names the slot unless it
  is exactly POST `chatgpt.com` `/backend-api/codex/responses` with schema `openai-chatgpt`.
  Check this at plan time and when a live rule is added. Add a negative test for a project
  rule with no path.

## Nits

### N1. The take checks the last notice sent, not the current conflict set

- Where: `daemon/aviaryd/Daemon/Service/LiveMacSync.swift:26`, with
  `MacCopyWatcher.takeTarget()` (`MacCopyWatcher.swift:342`), which returns `lastSent`.
- What: the notice can be up to 60 seconds old. In that time the Mac file may have been
  deleted. A take then removes the agent's file from the workspace and the baseline
  (`MacSyncWriter.swift:88-89`), although the person saw a Mac version with content. Every
  other refusal still holds (links, `.git`, forbidden folders, size, gate), and the write
  stays inside the three roots. So the only harm is that the person's choice rests on old
  data.
- Fix: check the path against the watcher's live `conflicts` set, under its queue. Or refuse
  a take when the Mac side is now absent and the notice showed it present.

### N2. A sign-in file way is listed as a Keychain way

- Where: `daemon/aviaryd/Daemon/Service/SignInWayList.swift:42-44`.
- What: `.hostFile` is sent on the wire as `.hostKeychain(service: "~/.codex/auth.json")`.
  The app may label it as a Keychain item and offer "link", which `chooseLink` then refuses.
  This is not a leak. The comment says task F4 adds a file kind.
- Fix: add the wire kind in F4, as planned.

### N3. The whole file is parsed into Foundation strings that are not wiped

- Where: `daemon/aviaryd/Runs/RunHostFile.swift:248-252`.
- What: the raw bytes are wiped, but `JSONSerialization` makes NSString copies of every
  field. That includes `refresh_token` and `id_token`, which stay in daemon memory until
  freed. The comment admits this. They never reach logs, errors, events, disk or the VM.
- Fix: optional. Use a field scanner that reads only `tokens.access_token` and
  `tokens.account_id`. Or note the residual risk in the amendment.

## Checked and found sound

- E6 writes: every part is opened through `ProjectRoot` with `O_NOFOLLOW`, and the identities
  of the three roots come from the watcher's open descriptors. `relative()` refuses
  non-standard paths and paths outside the project root. A path from a further folder is
  refused, and a nested further folder is refused at start (`VolumeBuilder`). `force` skips
  only the "workspace equals baseline" check. A file the agent creates between the read and
  the write gives `.exists`, which is refused and not forced.
- E6 gate: `take` waits for a sync write or another take, refuses while a hold is active,
  and bumps the epoch so that older tickets cannot write. `hold` waits for `taking`. No
  ordering was found in which an apply or an Undo interleaves with a take.
- F2 reader: the file comes from a fixed allow list, checked when the definition loads and
  again before the open. The path is opened one folder at a time with `O_NOFOLLOW`, from
  `getpwuid`, not `HOME`. A FIFO is refused through `O_NONBLOCK` and `fstat`. The file must
  be regular, owned by the user and mode `0o077`-clean. Reads stop at 64 KiB. Errors quote no
  path, value or errno text. The expiry comes from the JWT `exp` claim, with a 60-second
  floor, and the refresher reads the file again 5 minutes before expiry.
- F3: the decoder matches only exactly `chatgpt.com` POST `/backend-api/codex/responses`.
  Policy and injector tests refuse auth.openai.com (no rule), other chatgpt.com paths,
  `/compact`, sub-domains, dot segments, GET, and the placeholder sent to another host. An
  echoed token is masked in the answer. The schema file differs from `openai-responses` only
  in id, date and path.
