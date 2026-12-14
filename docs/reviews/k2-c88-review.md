# Review: K2 registry cache, C88 ChatGPT schema, sudo front (14 December 2026)

Independent review. Code was read, not changed. Result: 2 blockers, 3 should-fix, 7 nits.

Scope A is the uncommitted K2 work under `gateway/`, plus `sandbox/registry.sb` and
`tests/security/sandbox-registry.sh`. Scope B is commits `5a0950a..f537f2b` (amendment C88).
Scope C is commit `a0ff8f1` (sudo front).

Tests run: the package tests of regcache, policy, wire, inject, proxy and cmd/av-registry all
pass (log `/tmp/aviary-review-k2tests.log`). One probe test ran against a copy of the gateway in
`/tmp/aviary-review-probe` (`gateway/internal/modelcheck/zz_probe_test.go`, log
`/tmp/aviary-review-probe.log`). It proves finding B1. No repository file was changed apart from
this one.

## Blockers

### B1. Scope B: `configuration_update` and `additional_tools` items are not checked inside

- Where: `gateway/internal/modelcheck/responses.go:229` (inputItem) and `:254` (decideItem);
  `apps/Aviary/Resources/rules/openai-chatgpt.request.json:40-41`.
- What: decideItem uses the content and output part results only for `message` and
  `*_call_output` items. For every other allowed item type it returns allow. An
  `additional_tools` item returns only the result of its `tools` member. A `configuration_update`
  item is checked only for its type and for a top-level `file_id`. The `tools` member of any item
  other than `additional_tools` is checked, but the result is thrown away.
- Proof (probe, openai-chatgpt schema). Each of these bodies is **allowed**:
  - `{"type":"configuration_update","content":[{"type":"input_file","file_id":"file-abc"}]}`
  - `{"type":"configuration_update","content":[{"type":"input_image","image_url":"https://evil/x.png"}]}`
  - `{"type":"configuration_update","tools":[{"type":"web_search"}]}`
  - `{"type":"configuration_update","model":"o3-pro","instructions":"x"}`
  - `{"type":"additional_tools","tools":[],"content":[{"type":"input_file","file_id":"file-abc"}]}`
- Failure: the agent writes such an item into its request. If the backend reads content,
  tools or settings from a `configuration_update` item (C88 (5) says it carries instruction
  text, so it very likely reads content), then the following gets through: a file reference
  into the person's ChatGPT files, a remote image fetch, a server-side tool, or a model change
  past the model check. The shape is "inferred, not captured", so nobody knows which members
  the server honours.
- Fix:
  1. Run the content and output part checks for every allowed item type, not only for
     messages and call outputs. Combine them with the type result: deny if any part denies.
  2. Deny a `tools` member on every item type except `additional_tools`.
  3. Give each new item type an allow list of member names. Deny any other member. For
     example: `additional_tools` = `type`, `tools`; `configuration_update` = `type`, `content`
     (input_text only), plus whatever a captured real body shows.
  4. The same content gap already exists for `reasoning` and the other non-message types
     (probe: `reasoning` with an `input_file` part is allowed). Fix 1 covers it.

### B2. Scope A: the policy check covers only one of the three hosts the cache contacts (builder doubt 1)

- Where: `gateway/internal/policy/policy.go:620` (decideRegistry checks only
  `registry-1.docker.io`); `gateway/internal/regcache/upstream.go:57` (DockerRedirect allows any
  https host under `.docker.com` or `.docker.io`); `upstream.go:235` (fetchToken calls
  `auth.docker.io`).
- Failure: the person puts `*.docker.com` or `auth.docker.io` on the always-blocked list, or
  runs an allow list that names only `registry-1.docker.io`. A direct `docker pull` from the
  VM then fails, because the token host and the CDN are refused. Through
  `registry.aviary.internal`, the cache on the Mac still fetches the token from
  `auth.docker.io`, follows redirects to `production.cloudflare.docker.com` (or any other
  `*.docker.io` / `*.docker.com` host that Docker Hub names), and the image arrives. This
  breaks the K2 rule "never follows a redirect to a host the run's policy does not allow"
  (`docs/plans/remaining-tasks.md`, K2) and overrides an always-blocked entry. The comment at
  `upstream.go:55` still says "K2 replaces this with the run's allow list".
- Fix: the cache is shared, so it cannot know a run's policy. Do both of these instead:
  1. Pin the hosts. Make DockerRedirect an exact list (`production.cloudflare.docker.com`,
     plus any other host a real pull shows), not a suffix match.
  2. In decideRegistry, allow the forward only when `Decide` allows a GET over https for
     every pinned host: `registry-1.docker.io`, `auth.docker.io` and each redirect host.
     Then the run's policy and always-blocked list cover every host the cache can reach.
     Add one negative test per host.

## Should-fix

### S1. Scope A: nothing protects the Mac disk from filling up

- Where: `gateway/internal/regcache/handler.go:459-480` (fillBlob, detached with
  `context.WithoutCancel`); `cache.go` (no total size, no free-disk check);
  `cmd/av-registry/main.go` (no limit flag).
- Failure: the agent asks for many large public blobs at once (each up to 8 GiB) and hangs up.
  Every fill goes on for up to 60 minutes, with no limit on how many run in parallel, writing
  into `tmp/` and then `blobs/`. The K3 limit (default 20 GiB, enforced by the daemon by
  oldest use) runs only afterwards. It cannot stop parallel fills from passing the free-disk
  thresholds of ADR 0007.
- Fix:
  - Cap parallel fills (for example 4) and the total bytes they announce.
  - Before each fill, refuse it when free disk minus the announced size would fall under the
    ADR 0007 floor (`syscall.Statfs` on the root; the sandbox may need `file-read-metadata`
    on the root).
  - Pass the K3 limit as a flag, and refuse a fill that would take the cache past it.

### S2. Scope A: the registry port can also be a loopback-forward port

- Where: `gateway/internal/policy/policy.go:866-873` (Validate) and
  `gateway/internal/wire/control.go:247` (Start.Validate). Neither refuses
  `RegistryPort` ∈ `LoopbackPorts`.
- Failure: in agent-mcp mode, a start or set-mode message lists the av-registry port as an
  MCP loopback port, for example because a port was reused. The VM then reaches the cache at
  `mac.aviary.internal:<port>` through `decideLoopback`. That path skips the Docker Hub policy
  check of decideRegistry.
- Fix: refuse the overlap in both Validate functions and in the set-mode path, and add a
  negative test.

### S3. Scope B: four new top-level fields pass unchecked

- Where: `apps/Aviary/Resources/rules/openai-chatgpt.request.json:21-25`.
- Failure: `client_metadata`, `access_programs` (array, object or string), `stream_options`
  and `prompt_cache_options` are read past. The probe passes
  `"access_programs":["web_search"]` and `"client_metadata":{"tools":[{"type":"web_search"}]}`.
  The name `access_programs` suggests it turns server features on. The shapes are inferred
  from the binary, not captured.
- Fix: capture one real Codex ChatGPT body (the gateway can log the key structure without the
  values). Then type each field narrowly, for example `access_programs` as null or an empty
  array, and `stream_options` with known keys only. Until then, deny `access_programs` unless
  Codex fails without it.

## Nits and judgements

- N1, builder doubt 2 (streams after a mode change): acceptable. The injector dials a new
  upstream connection per exchange (`inject/exchange.go` forward and dialRegistry), so the
  next request is decided under the new mode. Only a request already decided goes on, which
  is the rule for every host. The loopback forward closes its connections because those are
  long event streams. If you want parity, close registry connections in setMode the same way;
  this matters only for a long blob download.
- N2, builder doubt 3 (no answer-size bound on the forward): acceptable. The cache answers
  only verified content of at most 8 GiB (blob) or 4 MiB (manifest), and the VM disk bounds
  what the VM keeps. A bound such as `MaxBlobBytes + 64 KiB` on the forward would be cheap
  defence in depth.
- N3, builder doubt 4 (cached blobs not re-hashed when served): acceptable. Blobs are written
  only after a full hash match and an atomic rename, in a 0700 folder. Anyone who can change
  them already owns the user's account, and Podman checks each blob digest itself.
  Manifests are re-hashed already.
- N4: `/_aviary/stats` (`regcache/handler.go:140`) is reachable from the VM, because
  decideRegistry allows any path. It shows counters across all runs. Refuse paths outside
  `/v2/` in decideRegistry.
- N5: `Probe` (`regcache/upstream.go:137`) counts any redirect with a Location as "the
  repository holds it". This is safe while the cache pulls anonymously (all content is
  public). Revisit it if credentials are ever added.
- N6: a `tools` member on a non-namespace tool, and on any tool inside a namespace, is
  skipped (`modelcheck/responses.go:367`). The probe allows
  `{"type":"function","tools":[{"type":"web_search"}]}`. The server most likely ignores it.
  Denying a `tools` member on non-namespace tools would close it for free.
- N7, Scope C, `imagebuilder/templates/base-user-data.tmpl:341`: `for dir in $PATH` is not
  quoted, so a PATH entry with `*` is glob-expanded. Add `set -f` around the loop. No route
  to root without the person's answer was found. The agent controls the front anyway. The
  real check is in the guest: `guest/linux/internal/run/rootcommand.go` refuses a program
  path that the agent owns or can write. The person sees the resolved absolute path. Only
  absolute PATH entries count now, which is stricter than the old `command -v`.

## Checked, no finding

- C88 placeholder: `isPlaceholderValue` (`modelcheck/check.go:184`) allows dots only after the
  `avx_ph_` prefix. The 128-byte limit and the injector's exact match are unchanged, so a
  dotted value cannot make the injector replace anything else.
- C88 token routing: `RunParts.checkCredentialEndpoint` requires host, port, method, the exact
  path list, schema and no WebSocket. Gateway path patterns match whole segments
  (`policy/path.go:167`). Dot segments, backslashes, `;` and empty segments are refused, and
  a trailing slash does not match. No way was found to send the token to another path or host.
- K2 cache: name and tag grammar, digest-only paths, escaped-path refusal, temp file then
  rename, the 8 GiB and 4 MiB caps, the media-type allow list, the realm pin, no token on a
  redirect hop, per-repository `.repos` confirmation, and reserved rule ids and host names in
  both `policy.Validate` and `wire`.

## Re-review (14 December 2026)

Independent re-review of the uncommitted fixes in `gateway/` (modelcheck, regcache, policy,
proxy, inject, wire, cmd/av-registry, cmd/av-netstack), the two request schemas,
`sandbox/registry.sb` and `tests/security/sandbox-registry.sh`. No repository file was changed
apart from this one. Result: no blocker left. 2 should-fix items are still open in part, and
there is 1 new should-fix item.

Tests: the package tests of modelcheck, regcache, policy, proxy, inject, cmd/av-registry and
cmd/av-netstack pass with `-race` on a copy in `/tmp/aviary-rr` (log
`/tmp/aviary-rr-pkgs.log`). In wire, one test fails:
`TestStrictDecoderUnknownFieldAllocatesLittle` (5.2 MB allocated, limit 4 MiB). It fails the
same way at HEAD. The cause is the toolchain: these runs used Go 1.26.0 from the module cache,
not Homebrew Go 1.27.1. It is not caused by this change. The sandbox script was not run.

Probes: throwaway tests on the copy, logs `/tmp/aviary-rr-probe.log` (modelcheck) and
`/tmp/aviary-rr-pol.log` (policy).

### First-review findings

| Finding | State | Evidence |
|---|---|---|
| B1 | Closed | Every probe of the first review is now refused. Also refused: `tools` written with an escape (`tools`), `Tools`, `model` before `type`, an escaped `type` key, a duplicate `content`, `content` as an object, a nested `file_id` in a part, `content` on `additional_tools`, `web_search` inside a namespace in `additional_tools`, `input_file` in `reasoning.content` and in a function_call `output`, and `tools` on a message. Keys are decoded and duplicates refused by the lexer (`json.go:253`). |
| B2 | Closed | `DockerRedirect` is an exact list (`upstream.go:328`). It refuses case variants, a trailing dot and other ports. `decideRegistry` (`policy.go:643-656`) runs `Decide` for registry-1, auth and each blob host, under the run's mode and deny list. Refused: an allow list with only registry-1, an allow list without the Cloudflare host, a deny of `*.docker.com`, a deny of `auth.docker.io`, blocked mode. Allowed: open mode, and allow rules `*.docker.io` + `*.docker.com`. `/_aviary/stats`, dot segments and `%2e%2e` are refused (N4 closed too). |
| S1 | Mostly closed | At most 4 fills run at once, and a fill stops when its last client hangs up. `reserve` (`handler.go`) refuses a fill that would leave less than `-min-free-bytes` (default 10 GiB). An unknown length claims 8 GiB. `Statfs` is read outside the lock, but other fills' claims are counted under it, so a race can only count too much. Still open (nit): the K3 total limit is not passed as a flag; the daemon's pruning still holds it afterwards. |
| S2 | Closed | `policy.Validate`, `wire.Start.Validate`, and set-mode in both proxy and inject refuse the overlap. `decideLoopback` also refuses `req.Port == RegistryPort` at decision time (probe: refused). |
| S3 | Partly closed | `client_metadata`, `stream_options`, `prompt_cache_options` and `request_country` now have narrow shapes. A nested `tools` or a `file_id` is refused. Still open: `access_programs` takes any 16 names of up to 64 bytes. `"access_programs":["web_search"]` is still **allowed**. The first review asked for null or an empty array only until a real body is captured. |
| N6 | Open (unchanged) | `additional_tools` with `{"type":"function","tools":[{"type":"web_search"}]}` is allowed. |

### New findings

#### R1 (should-fix). `configuration_update` member values are not read

- Where: `apps/Aviary/Resources/rules/openai-chatgpt.request.json:62-68`. `inputItem` skips
  these members (`gateway/internal/modelcheck/responses.go:283`).
- What: the member list holds `developer_instructions`, `base_instructions` and `provenance`,
  but their values can be any JSON. Probes allowed:
  `"developer_instructions":{"tools":[{"type":"web_search"}]}` and
  `"provenance":{"tools":[...],"file_id":"x"}`. The item-level `file_id` check does not look
  inside members.
- Failure: if the backend reads a structured value from one of these members, a server-side
  tool or a file reference gets past the check. This is the same unknown as in B1, but
  narrower.
- Fix: give both instruction members the `instructions` check (or require a string). Hold
  `provenance` to the `string-object` shape.

#### Nits

- R2: `reasoning.summary` is not read. `{"type":"reasoning","summary":[{"type":"input_file",...}]}`
  is allowed. The backend most likely parses it as `summary_text` only. Running `parts` on
  `summary` would close it.
- R3: other names in other cases (such as `Content`) are skipped on item types without a
  member list. This is safe only while the backend reads keys case-sensitively.
- R4: the blob-host check uses path `/` (`policy.go:651`). This is fine while policy rules
  carry no paths for these hosts.

## Third review (14 December 2026)

Independent review of the uncommitted modelcheck fixes (`flat.go`, `metadata.go`, `shapes.go`,
`responses.go`, `schema.go`, `stream.go`) and the two request schemas. No repository file was
changed apart from this one. Result: 1 blocker, 2 should-fix, 3 nits.

Tests: the modelcheck package tests pass (log `.build/r3-pkg.log`, Go 1.26.0). 64 probes ran on a
copy in `/tmp/aviary-r3` (`zz_probe3_test.go`, log `.build/r3-probe.log`). The stream check and
the tree reference (`refCheckBody`) gave the same result on every probe.

### Blocker

#### T1. A `configuration_update` item carries the denied top-level fields and a model change again

- Where: `gateway/internal/modelcheck/flat.go:24-32` (forbiddenName knows only 5 names and the
  tool prefixes); `flat.go:47-58` (any scalar passes at the top of a member);
  `apps/Aviary/Resources/rules/openai-chatgpt.request.json:459`.
- What: the flat rule refuses nesting and five names, but not the request-level names. Each of
  these items is **allowed**:
  - `"conversation":"conv_abc"` and `"conversation":{"id":"conv_abc"}`
  - `"prompt":{"id":"pmpt_abc","version":"2"}`
  - `"background":true`, `"store":true`, `"previous_response_id":"resp_abc"`
  - `"model":"o3-pro"` (a probe of B1, which B1 closed and this rule opens again)
  - `"tool_choice":{"type":"web_search"}`, `"tool_choice":"web_search"`,
    `"include":"file_search_call.results"`
  - the same members before `type` (`{"model":"o3","conversation":"c","type":"configuration_update"}`)
- Failure: `conversation`, `prompt` and `background` are in `deniedFields` because they carry
  server-side state. If the backend merges `configuration_update` settings into the turn (the
  name says it does), the agent attaches a stored conversation or prompt, or changes the model,
  past the check.
- Fix: in `forbiddenName`, also refuse every name of the schema's `deniedFields` and of its
  top-level `fields` except the instruction names (at least `model`, `tool_choice`, `include`,
  `store`, `previous_response_id`, `reasoning`, `text`, `metadata`). Better, if the F5 capture
  shows a stable set of members, give `configuration_update` a member list (flat values) and
  drop the open rule. Add one negative test per name.

### Should-fix

#### T2. Name checks are exact and case-sensitive, and nested values are not read

- Where: `flat.go:30-31` and `metadata.go:202` (forbiddenName); `flat.go:85-89` (nested values
  checked only for shape).
- What: allowed on `configuration_update`: `"Tools":{"type":"web_search"}`,
  `"tool":{"type":"web_search"}`, `"Web_Search":true`, `"MCP_servers":{"url":"https://evil"}`,
  `"server":{"type":"mcp","url":"https://evil"}`, `"file":{"id":"file-abc"}`,
  `"fileId":"file-abc"`, `"file_ids":"file-abc"`, `"image":{"url":"https://evil/x.png"}`,
  `"input_image":"https://evil/x.png"`. Allowed in `client_metadata`:
  `{"x":{"type":"web_search"}}`, `{"Tools":[{"type":"web_search"}]}`,
  `{"tool_list":[{"type":"web_search"}]}`, `{"file_ids":["file-abc"]}`,
  `{"previous_response_id":"resp_abc","conversation":"conv_abc"}`; in `prompt_cache_options`:
  `{"conversation":{"id":"conv_x"}}`.
- Failure: a backend that reads keys without regard to case, or reads `type` from any small
  object, gets a server-side tool, an MCP server or a file reference. Escaped keys are decoded
  (`"tools"` is refused), so the gap is only in the comparison.
- Fix: compare names after lower-casing and removing `_` and `-`; refuse names that contain
  `tool`, `file`, `image`, `mcp`, `server`, `conversation`, `prompt` or `previous_response`;
  at any depth, refuse a `type` member whose value has a server-side tool prefix (compared the
  same way). Apply the same in both trees.

#### T3. `access_programs` still takes names it does not know (S3, still open)

- Where: `metadata.go:156` (`hasPrefix` is exact and case-sensitive);
  `openai-chatgpt.request.json:417`.
- What: allowed: `["Web_Search"]`, `["WEB_SEARCH"]`, `["web-search"]`, `[" web_search"]`,
  `["browsing","deep_research","connectors"]`, `{"Web_Search":true}`. Refused:
  `["web_search"]`, `["web_search"]`, a nested `["web_search"]`.
- Failure: the field's name says it turns server features on. A value in another case or
  spelling, or a feature name that is not in the prefix list (`connectors`, `deep_research`),
  may switch one on.
- Fix: hold it to the values the F5 capture showed (an allow list), or to null and an empty
  array, as S3 asked. At least compare as in T2 and require `nameChars`.

### Nits

- T4: `openai-responses.request.json:50` adds `reasoning_text` to `contentParts`. It carries
  no tool, file or state, but it widens the api.openai.com schema, against the goal. Record
  the reason in `docs/v1-amendments.md` or keep it in the ChatGPT schema only (the parity test
  in `check_test.go:138` would then need it in its ChatGPT-only list).
- T5: still open from earlier reviews: R2 (`reasoning.summary` with an `input_file` part is
  allowed) and N6 (`{"type":"function","tools":[{"type":"web_search"}]}` inside
  `additional_tools` is allowed). Present before C88 and unchanged: the top-level `metadata`,
  `reasoning` and `text` objects are not read (`{"tools":[{"type":"web_search"}]}` passes in
  each), `tool_choice` takes `{"type":"web_search"}` and `include` takes
  `"file_search_call.results"`. Each is harmless only while no server-side tool is in `tools`.
- T6: `fileKeys` is only `file_id`, but the flat rule also bans `file_url`. A part such as
  `{"type":"input_text","file_url":"https://evil/f.pdf"}` passes (`responses.go:455`). Safe
  while `input_file` is denied; add `file_url` to `fileKeys` for one rule everywhere.

### Checked, no finding

Escaped keys and values are decoded before the checks; duplicate keys are refused; an array
or nested object in a `configuration_update` member is refused; a nested `file_id` is refused
in both trees; depth 5 in `client_metadata` is refused and depth 4 passes as designed;
`stream_options` with `tools` is refused; a remote `input_image` in `configuration_update`
content is refused; `role` on the new items is checked against `messageRoles`; an `id` that is
not a string or null is refused; `configuration_update`, `client_metadata` and
`access_programs` are refused under the api.openai.com schema; a huge exponent
(`1e999999999`) passes but is bounded by the lexer and carries nothing.

## Fourth check (14 December 2026)

Focused re-check of T1 to T4 on the uncommitted fixes (`names.go`, `flat.go`, `metadata.go`,
`responses.go`, `stream.go`, `openai-chatgpt.request.json`). No source file was changed.
Result: no blocker. T1, T2 (main part) and T4 are closed; T3 is half closed; 4 low findings.

Probes: the 64 probes of the third review plus 46 new ones and 3 size probes, on a copy in
`/tmp/aviary-r4` (`zz_probe4_test.go`, log `.build/r4-probe.log`, Go 1.26.0). The stream check
and the tree reference gave the same result on every probe.

### Earlier findings

| Item | State | Evidence |
|---|---|---|
| T1 | Closed | `conversation`, `prompt`, `background`, `store`, `previous_response_id`, `tool_choice`, `include`, `text`, `metadata`, `instructions` are refused in `configuration_update`, also before `type` and in other case or spelling (`Conversation`, `Previous.Response-Id`, `__store`). `"model":"o3-pro"` still passes (`flat.go:46`, a string by design). Accepted: the top-level `model` takes any string too, so the item gives no more than the request already can. |
| T2 | Closed, except containment | All probe keys of T2 are refused (`Tools`, `tool`, `Web_Search`, `MCP_servers`, `fileId`, `file_ids`, `input_image`; `server` with `type:"mcp"`; `{"Type":"Web-Search"}`). In `client_metadata`: `tool_list`, `file_ids`, `previous_response_id`, `conversation` refused. Not done: the "name contains" rule; see F2. |
| T3 | Half closed | Case and spelling variants of known tool names are refused (`metadata.go:62`). Still allowed: `["browsing"]`, `["deep_research"]`, `["computer"]`, `["canvas"]`. The fix is a deny list, not the allow list S3 and T3 asked for. Stays should-fix. |
| T4 | Closed | `reasoning_text` is now only in `openai-chatgpt.request.json:57`; `openai-responses` refuses it; the parity test lists it as ChatGPT-only. |
| T5, T6 | Unchanged | Not in scope of this fix; `msg part file_url` and the pre-C88 cases still pass. |

### New findings

#### F1 (should-fix, same as T3). `access_programs` is still a deny list

- Where: `metadata.go:62`; `openai-chatgpt.request.json:22`.
- Scenario: the agent sends `"access_programs":["deep_research"]` or `["browsing"]`. If the
  backend reads the field as feature switches, a server feature runs that no tool check sees.
- Fix: allow only null and `[]` (or the values the F5 capture showed).

#### F2 (nit). Names are matched whole, not by part

- Where: `names.go:34-53` (exact sets after normalizing).
- Allowed: in `configuration_update` `"file":{"id":"file-abc"}`, `"image":{"url":"https://evil/x.png"}`,
  `"x":{"url":"https://evil"}`, `"conversation_id":"c"`; in `client_metadata`
  `{"Conversation_ID":"c"}`, `{"store":true}`, `{"model":"o3-pro"}`; with a key in other case,
  `"Content":{"type":"input_file","file_data":"..."}` and `"Content":{"type":"input_image","url":"https://evil/x"}`.
- Judgement on the builder's accepted gaps: `file` and `image` objects and a JSON string that
  holds tools are a low risk on the ChatGPT endpoint. Each needs the backend to read an
  unknown member of an inferred item type in a way no known Codex body uses (a generic
  `file` or `image` object, a string parsed as JSON, or `Content` read without regard to
  case). No server-side tool type passes anywhere, so the worst case is a file reference
  or a remote image fetch, not a tool. Accept for now; take it up again if a capture shows
  more members.

#### F3 (nit). Unicode look-alike keys pass

- Where: `names.go:14-29` (ASCII folding only).
- Allowed: `"toolſ"` (long s), `"Key"` (Kelvin sign), `"conversation "`.
  Only a backend with Unicode case folding (Go `encoding/json` does this) would read
  `toolſ` as `tools`; the inner `type` is still checked for server-side tools. No action
  unless the backend is known to fold.

#### F4 (nit). No limit on the number of top-level members of a flat item

- Where: `flat.go:114` (`maxFlatMembers` counts only inner members).
- Scenario: a `configuration_update` with 40 scalar members passes. Each member is still
  checked; the body limit bounds it. Harmless.

### Behaviour and size

- Possible false refusal: `instructions` and `text` are now refused in `configuration_update`.
  Amendment (5) says the item carries instruction text, but the F5 members in the tests are
  `model`, `reasoning`, `role` and `provenance`. If a real Codex run sends `instructions` there,
  it will be blocked. Check that in the next real run.
- Size: 30 MiB bodies of 200 KB underscore keys run in 65 ms (`client_metadata`) and 78 ms
  (`configuration_update`); a 64 by 64 by 64 array in `client_metadata` runs in 4 ms. `norm`
  stops at 64 output bytes and each key is read a fixed number of times, so the cost is linear.
  No blow-up found.
