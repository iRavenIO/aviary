# Review of premium plan phase F (task F7a)

Scope: `git diff 6fd841a..HEAD`, limited to the sensitive files the brief names. Read only.
Threat model: the VM is untrusted; the real key lives only on the host; the gateway swaps the
placeholder; a key reaches only its own provider's host; Aviary never reads a refresh token.

Result: no blocker. Two should-fix items, seven notes.

## Blocker

None found.

## Should fix

### S1. A rule without a schema gives the VM the whole OpenAI API with the real key

- Where: `daemon/aviaryd/Runs/RunParts.swift:544-552` (`AgentRules.opened`, amendment C12) and
  `RunParts.swift:630-651` (an allow rule keeps its `credential` and may have no `schema`);
  the host check in `LiveRunParts.swift:1473-1483` (`prepare`) checks the host only.
- Scenario 1 (open mode): `run.network.mode: open` turns `openai-responses` into a rule for
  every method and path on `api.openai.com`, with the key and no schema. The VM can then list
  and download every file of the OpenAI project (`GET /v1/files`, `/v1/files/{id}/content`),
  read vector stores and batches, and use server-side tools, including a remote MCP tool
  whose `server_url` makes OpenAI connect to any host. That last one passes around the deny
  list and the country block of the run.
- Scenario 2 (allowlist mode): a project or user file adds
  `{host: api.openai.com, credential: openai}` with no schema. The agent rule still wins for
  `POST /v1/responses` (first match, `gateway/internal/policy/policy.go:278-286`), but every
  other path matches the added rule. The key is put in and nothing is checked.
- This is the same as for Anthropic today, but C59 does not say that C12 now covers OpenAI,
  and the OpenAI surface (stored files of the whole project) is larger.
- Fix: in `AgentRules.make`, refuse an allow rule that names a slot an agent schema rule uses
  unless it names that rule's schema. For open mode, keep the schema on the
  `openai-responses` rule, or at least deny server-side tools there. If the owner keeps the
  risk, write it in C59 next to C12.

### S2. Codex is on by default, C59 does not say so, and `enabled: false` is not enforced

- Where: `daemon/aviaryd/Config/Defaults/V1Defaults.swift:47-53` (the overlay row
  `agents.codex.enabled = false` was removed), `BuiltInDefaults.swift:39, 228` (all built-in
  agents are on), `VersionGate.swift:158-166`.
- What the plan says: section 1.9 and task F2b say the gate accepts `codex`. They do not say
  that Codex becomes enabled by default. C59 does not mention the gate or the default at all.
  The result follows from spec 5.16 (all built-in agents on), so it is defensible, but it is
  not recorded.
- Scenario: a person sets `agents.codex.enabled: false` to keep project data away from
  OpenAI. I found no reader of `agents.<id>.enabled` in `daemon/aviaryd` (Runs, Daemon,
  Images) or in `apps/Aviary/Core` and `cli`. A run with `--agent codex` still starts. I did
  not read `apps/Aviary/Features`.
- Fix: add one line to C59: "Codex is enabled by default (spec 5.16); the gate refuses only
  agents without a bundled definition." Refuse a run of a disabled agent at run start, next
  to `AgentRules.checkDecoder` in `DefinitionAgentCatalog.launch`
  (`LiveRunParts.swift:681-685`), with a test.

## Note

### N1. A 401 from OpenAI reaches the VM with part of the real key

- Where: forward path in `gateway/internal/proxy/exchange.go`; the trace side is scrubbed in
  `gateway/internal/openai/context.go:283-312` (`scrubKeys`).
- Scenario: the stored key is wrong. OpenAI answers "Incorrect API key provided: sk-...abcd",
  partly masked. The trace note is scrubbed, but the VM gets the body as sent, with the first
  and last characters of the real (wrong) key. A capture, when on, stores it on the host.
- Risk is low: the key shown was refused. Fix if wanted: on a credential rule, replace the
  body of a 401 with a fixed text, or leave as is and say so in C59.

### N2. The request schema allows `previous_response_id`, `store` and any `tool_choice` object

- Where: `apps/Aviary/Resources/rules/openai-responses.request.json:607, 610, 617`.
- `previous_response_id` lets the VM chain onto any stored response of the key's project if
  it knows the id (ids are random, so it must learn one elsewhere). `tool_choice` is not
  checked, but a hosted tool there fails without the tool in `tools`. `service_tier` lets the
  VM pick a dearer tier. None of these reach the network. Keep, or deny
  `previous_response_id` if Codex does not need it (check in a VM).

### N3. Golden image builds of a Codex project reach GitHub

- Where: `daemon/aviaryd/Images/BuildDriver.swift:1946` passes the agent to
  `BuildNetworkPolicy(image, agentId:)`; `daemon/aviaryd/VM/BuildNetwork.swift` gives Codex
  `github.com`, `release-assets.githubusercontent.com` and `objects.githubusercontent.com`.
- A project image build runs the project's own steps and does not install the agent, so it
  does not need these hosts. The build VM has no share and no secret, so the risk is small.
  The image session path passes no agent (`LiveServeServices.swift:282, 287`), so the two
  paths differ. Fix: pass `agentId: nil` for golden builds too, unless a step needs it.

### N4. Image sessions without an agent download host (question 6)

- No documented flow breaks. C58 says no agent starts in a session, and the owner test plan,
  section 32, uses only `apt-get` (Ubuntu host, still allowed). Before phase F a session got
  `downloads.claude.ai`; now it gets less, which is safer. If a person runs the agent's own
  updater in a session, it now fails. Nothing documents that use.

### N5. `BaseImages.swift` passes the right policy, but no test pins it (question 7)

- Where: `daemon/aviaryd/Images/BaseImages.swift:1043, 1055`. `agent` is `request.agent`
  (line 993), the same value the seed gets at line 1135, and `BuildDriver.registerNetwork`
  (`BuildDriver.swift:783-791`) registers `job.network`. The default of `BuildJob.network` is
  the agent-less `.base`, which fails safe. The code is right.
- Fix: add a test that a Codex base build job has the Codex hosts and no
  `downloads.claude.ai`, and the reverse for Claude Code.

### N6. The Codex archive check is sound (question 4)

- Where: `imagebuilder/templates/base-user-data.tmpl`, define `install-codex`.
- The SHA-256 is compared before `tar` reads the file, so a tampered archive never reaches
  `tar`. The later checks are defence in depth and hold with GNU tar: the name list must be
  exactly the member (a second entry, `./` prefix, absolute or `..` path all fail); `tar -tv`
  must start with `-` (links `l`/`h`, folders `d`, devices fail); only the member is
  extracted into a fresh folder; `-L`/`-f` are checked again; `install` sets root and 0755,
  which drops any setuid bit. curl is https only, also on redirects. `render.go` ties the URL
  to version and member and pins the install path.
- Limits: the pin's SHA came from the GitHub API, and the `.sigstore` file is not checked.
  The single-member layout is a guess; if wrong, the build fails closed.

### N7. The request schema rests on a synthetic Codex request

- Where: `gateway/internal/openai/testdata/turn1_request.json` (made by hand, keys: include,
  input, instructions, model, parallel_tool_calls, prompt_cache_key, reasoning, store, stream,
  tool_choice, tools).
- Unknown top-level fields are refused (`modelcheck/stream.go:175`). If real Codex sends
  another field, or a `web_search` tool by default, every request is refused. This fails
  closed. Check with a real request in a VM before widening the schema.

## Answers to the questions

1. **Key to another host.** Not through the built-in rules: `AgentRules.table` ties `openai`
   to `api.openai.com` and `anthropic` to `api.anthropic.com`, and `prepare` refuses a rule
   whose host the slot does not list. A Codex plan has no `anthropic` slot. The no-schema
   decoder path only observes; it gets a header copy taken before the swap (placeholder only)
   and does not choose where a key goes. Within `api.openai.com`, see S1.
2. **Refused requests.** Server-side tools (allowlist of `function`, `custom`, `local_shell`
   plus denied prefixes), `input_image` by URL, `file_id` on items and parts, `input_file`,
   `item_reference`, `background`, `conversation` and `prompt` are refused. Keys are decoded
   before matching and duplicate keys are refused, so escapes do not help. Another endpoint
   is refused by the exact method and path check (`exchange.go:385-390`). A content-encoding
   is refused on any schema rule (`exchange.go:205`). A WebSocket fails on `websocket: false`
   and is never decoded. Gaps only through S1.
3. **Secrets in trace or log.** None found. The tap copies the header before the swap, the
   OpenAI decoder reads no header, encrypted reasoning is skipped, and model-error text is
   scrubbed. See N1 for the 401 body the VM receives.
4. **Archive check.** Sound. See N6.
5. **Codex on by default.** It follows from spec 5.16 and the F2b gate change, but neither the
   plan nor C59 says it, and the off switch is not enforced. See S2.
6. **Image sessions.** No documented flow breaks. See N4.
7. **`BaseImages.swift`.** The code is right; a test is missing. See N5.

## What I did not review

`apps/Aviary/Features/`, `cli/aviary/Shims/`, the app and CLI changes, the Anthropic decoder
refactor beyond the lexer move, and the fuzz and unit tests themselves (I checked that the
negative tests the plan names exist for WebSocket, content-encoding and denied fields). I
ran no tests.
