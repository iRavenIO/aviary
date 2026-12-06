# Premium plan, phase F: Codex as a second agent

Facts were checked on the web on 6 December 2026. Code lines are from the tree as of that day. A fact I could not confirm is marked "guess, check in a VM".

## 1. Design

### 1.1 The facts (task F1), checked 2026-12-06

| Fact | Value | Source |
|---|---|---|
| Version | 0.174.0. The GitHub release `rust-v0.174.0` was published on 2026-12-04. | https://api.github.com/repos/openai/codex/releases/latest |
| Linux arm64 binary | `codex-aarch64-unknown-linux-musl.tar.gz`, 118,341,914 bytes, sha256 `0e9d1672dababe7ff0acdb78126d44faefaba7481805e7f1adad6f96e371275f`. It holds one file named for its platform, which you rename to `codex`. A `.sigstore` file sits next to it. | same, and https://github.com/openai/codex |
| npm way | `@openai/codex` 0.174.0, with bin `codex`. The arm64 binary comes through the optional dependency `@openai/codex-linux-arm64`. | https://registry.npmjs.org/@openai/codex/latest |
| Download host | `github.com`, which redirects to a GitHub asset host. The host name is a guess, check in a VM. The upstream install script uses `releases.openai.com/codex` first. | https://github.com/openai/codex |
| API key sign-in | `printenv OPENAI_API_KEY \| codex login --with-api-key`. `CODEX_API_KEY` works in `codex exec` only. | https://learn.chatgpt.com/docs/auth, https://learn.chatgpt.com/docs/non-interactive-mode.md |
| Key from env, interactive | A custom provider with `env_key = "OPENAI_API_KEY"` reads the key from the environment. The ids `openai`, `ollama` and `lmstudio` are reserved. Whether the built-in provider reads `OPENAI_API_KEY` by itself: guess, check in a VM. | https://learn.chatgpt.com/docs/config-file/config-advanced.md |
| Credential store | `$CODEX_HOME/auth.json` (the default home is `~/.codex`), or the OS keyring. `cli_auth_credentials_store` takes `file`, `keyring`, `auto` or `ephemeral`. | https://learn.chatgpt.com/docs/auth |
| ChatGPT sign-in | auth.json has `auth_mode: "chatgpt"` and `tokens` {access_token, id_token, refresh_token, account_id}, plus `last_refresh`. Codex refreshes after about 8 days or on a 401, and writes the new tokens back. A token rotated on another machine forces a new sign-in. There is no long-lived, access-only token. | https://learn.chatgpt.com/docs/auth/ci-cd-auth.md |
| Refresh host | `auth.openai.com/oauth/token`. Guess, check in a VM (third-party sources only). | none official |
| Device sign-in | `codex login --device-auth`, `codex login status`, `codex logout`. | https://learn.chatgpt.com/docs/cli/reference.md |
| Custom CA | `CODEX_CA_CERTIFICATE`, else `SSL_CERT_FILE`. | https://learn.chatgpt.com/docs/auth |
| Model host and request | API key mode posts to `https://api.openai.com/v1/responses` and streams SSE. `wire_api = "responses"` is the only value. `chat` was removed in early 2026. | https://github.com/openai/codex/discussions/7782 |
| WebSocket transport | Codex can use `wss://api.openai.com/v1/responses`, controlled by the features `responses_websockets` and `responses_websockets_v2`. It falls back to HTTPS when the socket closes. Whether WebSocket is the default for API keys: guess, check in a VM. | https://openai.com/index/speeding-up-agentic-workflows-with-websockets, https://github.com/openai/codex/issues/13041 |
| Model list | A catalog from `/models` under the provider's base_url. An API key alone does not start discovery at the default path. `model_catalog_json` (an absolute path) replaces the bundled catalog and stops fetching. Entries hold `slug`, `display_name` and `supported_reasoning_levels`. | https://learn.chatgpt.com/codex/model-catalogs |
| ChatGPT-mode hosts | `chatgpt.com/backend-api/codex/responses` and `/models`. These are not documented as an API. | same |
| Telemetry | Codex sends anonymous usage and health data. `[analytics] enabled=false` and `[feedback] enabled=false` turn it off. The host is a guess, check in a VM. The update-check host is also a guess, check in a VM. | https://learn.chatgpt.com/docs/config-file/config-advanced.md |
| Flags | `-m/--model`, `-a/--ask-for-approval on-request\|never`, `-s/--sandbox read-only\|workspace-write\|danger-full-access`, `--dangerously-bypass-approvals-and-sandbox` (`--yolo`), `-c key=value` (TOML), `-C/--cd`, `-p/--profile`. `codex resume <SESSION_ID>` or `--last`. `codex exec` has `--json`, `--ephemeral` and `--skip-git-repo-check`. | https://learn.chatgpt.com/docs/cli/reference.md |
| Effort | `-c model_reasoning_effort=<level>`. The levels `medium` and `xhigh` were seen. The full list (minimal, low, medium, high, xhigh) is a guess, check in a VM. | same |
| Files | Config is `~/.codex/config.toml`. History is `~/.codex/history.jsonl`. Sessions live under `~/.codex/sessions/`. The rollout layout `YYYY/MM/DD/rollout-<time>-<uuid>.jsonl` is a guess, check in a VM. | https://learn.chatgpt.com/docs/config-file/config-advanced.md |
| Other guesses, check in a VM | Whether `-c` applies before a `resume` subcommand. Whether a first run asks to trust the folder. Whether request bodies are zstd-compressed with an API key. Whether Codex calls `/v1/responses/compact`. | none |

### 1.2 Sign-in: the API key only

Codex gets one slot, `openai`, with one way, `api-key`:

- env `OPENAI_API_KEY`
- header `Authorization`
- format `Bearer {secret}`
- setup `paste`
- hosts `["api.openai.com"]`

The VM gets the placeholder (`avx_ph_...`, `Placeholders.swift:83`). The gateway swaps it in the header on `api.openai.com` only (`LiveRunGateways.prepare`, `LiveRunParts.swift:1403-1520`).

ChatGPT sign-in is not offered. No safe token way exists:

1. The only store of a ChatGPT sign-in (auth.json or the keyring item) holds `refresh_token` in the same object as `access_token`. Any read brings the refresh token into Aviary's memory. That breaks the rule that Aviary never reads it. The G5 Keychain link works for Claude Code only because the JSON path to `accessToken` can be read alone and the allowlist stops `refreshToken`. For Codex, the same file would also have to be parsed.
2. Codex in the VM would need an auth.json in chatgpt mode with the JWT `id_token`. It would then try to refresh against `auth.openai.com` itself.
3. Tokens rotate. A refresh in the VM or on the Mac makes the other copy invalid.
4. There is no equivalent of `claude setup-token`, so there is no access-only token to keep.
5. The ChatGPT backend (`chatgpt.com/backend-api/codex`) is not a documented API. A request schema for it would rest on guesses.

`AgentDefinitionSignIn.allowedHostKeychainItems` (line 41) stays at exactly the Claude Code item. `codex.json` has no `hostKeychain`, no `hostCommand` and no `importFromHost`.

### 1.3 The definition file `apps/Aviary/Resources/agents/codex.json`

It is shaped like `claude-code.json`.

- **Basics:** `id` "codex", `name` "Codex", `command` "codex", `color` (a new token value, set in F6b), `guests` ["linux"].
- **install:** `script` "/usr/local/libexec/aviary-install-codex ${version}", `version` "0.174.0", `verify` "codex --version".
- **launch.argv:**
  - `codex --sandbox danger-full-access`
  - `-c model_provider="aviary"`
  - `-c model_providers.aviary={name="OpenAI",base_url="https://api.openai.com/v1",env_key="OPENAI_API_KEY",wire_api="responses"}`
  - `-c analytics.enabled=false`, `-c feedback.enabled=false`
  - `-c features.responses_websockets=false`, `-c features.responses_websockets_v2=false`
  - `-c check_for_update_on_startup=false`

  The last four key names are guesses, check in a VM.
- **Permissions:** `skipPermissionsArgs` ["--ask-for-approval", "never"]. The VM is the sandbox, so Codex's own sandbox is always off. "Skip" only removes the approval prompts.
- **Resume:** `resumeArgs` ["resume", "{session}"], `continueArgs` ["resume", "--last"].
- **Model:** `modelArgs` ["--model", "{model}"]. No `modelList`: the static `models` list is used. It is read from the release's bundled catalog in task F1 and is a guess, check in a VM.
- **Effort:** `effortArgs` ["-c", "model_reasoning_effort={effort}"], `effortLevels` ["minimal", "low", "medium", "high", "xhigh"].
- **New key:** `sessionLayout` "codex-rollouts" (section 1.8).
- **Network and credentials:** `credentials` as in 1.2, `rules` ["openai-responses"], `decoder` "openai-responses", `turnEnd` ["gateway"].
- **State:** `persist` ["~/.codex/sessions"].
- **Left out:** no `context`, `hooks` or `configFiles` (section 5).

All Codex settings travel as `-c` flags. That avoids guessing the system config path. The security of the run does not depend on them. The gateway rules enforce everything that matters.

### 1.4 Definition changes in `AgentDefinition.swift`

- **Effort with a key prefix.** `placeholderArgs` (lines 352-368) accepts `{effort}` as a whole element only (amendment C33). It will also accept one element of the exact form `<key>={effort}`, where `<key>` matches `^[a-z][a-z0-9_.]*$`. The value still passes `AgentModelValue.isValid` (lines 402-424), which refuses `=`, spaces and `-` at the start, and it must be in `effortLevels`. `{model}` keeps the whole-element rule. Amendment C59 records this.
- **`modelList`.** The check at lines 335-345 already lets the key be left out. Nothing changes.
- **New key `launch.sessionLayout`.** It takes "claude-projects" (the default when absent) or "codex-rollouts". It is added to `Launch.knownKeys` (lines 105-108).
- **`decoder`.** It is decoded into a field. The daemon checks that each rule id in `rules` whose schema has a decoder names that decoder. The gateway picks the decoder by schema id (1.6).

### 1.5 Network rules and the request schema

`AgentRules.builtIn` (`RunParts.swift:471-480`) and `model(id:path:)` (lines 502-506) are hard-wired to `anthropic-messages` and `api.anthropic.com`. They become a table keyed by rule id:

| Rule id | Host | Method | Paths | Credential | Schema |
|---|---|---|---|---|---|
| anthropic-messages | api.anthropic.com | POST | /v1/messages | anthropic | anthropic-messages |
| anthropic-count-tokens (added with the above) | api.anthropic.com | POST | /v1/messages/count_tokens | anthropic | anthropic-count-tokens |
| openai-responses | api.openai.com | POST | /v1/responses | openai | openai-responses |

The table names providers, not agents, so R1 holds. Each rule has 32 MiB as its most request bytes and no WebSocket. The gateway's spec 7.9 check already denies any other path on a schema host. That covers `/v1/files`, GET `/v1/responses/{id}`, `/v1/responses/compact` and `/v1/models`.

The new schema file `apps/Aviary/Resources/rules/openai-responses.request.json` follows `anthropic-messages.request.json`. `modelcheck` gains three named checks:

- **`input`.** Allowed item types: `message` (roles user, assistant, system, developer), `function_call`, `function_call_output`, `custom_tool_call`, `custom_tool_call_output`, `local_shell_call`, `local_shell_call_output`, `reasoning`. Allowed content parts: `input_text`, `output_text`, `refusal`, and `input_image` with a `data:` URL only. Refused: `input_image` with an http(s) URL or `file_id`, `input_file`, and `item_reference`.
- **`instructions`.** A string.
- **`responses-tools`.** Allowed tool types: `function`, `custom`, `local_shell`. Denied: `web_search*`, `file_search`, `code_interpreter`, `mcp`, `image_generation`, `computer_use*`. These are the server-side tools that let OpenAI reach the network for the VM.

Allowed top-level fields: model (required), input (required), instructions, tools, tool_choice, parallel_tool_calls, reasoning, store, stream, include, prompt_cache_key, text, service_tier, metadata, previous_response_id, max_output_tokens. Denied fields: `background`, `conversation`, `prompt`.

### 1.6 The decoder in `av-proxy`

Today `tap.go` hard-wires the Anthropic decoder at lines 12, 122, 135, 175-185, 420, 448-457 and 499-507.

**Step 1.** Move the bounded JSON lexer and the SSE reader out of `gateway/internal/anthropic/json.go` and `sse.go` into a new package `gateway/internal/streamread`, with exported names and no behaviour change. Anthropic imports it.

**Step 2.** Add a `decoder` interface in `gateway/internal/proxy/decoders.go`:

```go
type decoder interface {
    Matches(host, method, path string) bool
    Begin(info decodeInfo, at time.Time) decodeCall
    MaxRequestBytes() int
    MaxResponseBytes() int
}
```

`decodeCall` has the eight `Call` methods (decoder.go lines 175-302). The registry is keyed by the schema id of the rule decision (`d.Schema`, `exchange.go:215`). A request is decoded only when the rule's schema names a decoder **and** that decoder's `Matches` is true. The Anthropic headers (`anthropic-beta`, the request class) move into the Anthropic adapter.

**Step 3.** Add a new package `gateway/internal/openai`. It holds the Responses decoder, with its own limits copied from `anthropic/limits.go` and its own thread table and chain hashes. It maps traffic to the trace contract (`docs/trace-contract.md`):

| Responses traffic | Trace event |
|---|---|
| `input` item `message` role user, last item of the chain | user |
| `instructions`, and `message` role system or developer | system note `system-prompt` |
| SSE `response.output_text.delta`, then `.done` | assistant, part text |
| SSE `response.reasoning_summary_text.delta` | assistant, part thinking |
| `reasoning.encrypted_content` | never stored. Its byte count only. |
| `function_call`, `custom_tool_call`, `local_shell_call` (SSE `output_item.done`) | tool call, toolUseId = `call_id` |
| `*_output` items in the next request | tool result, joined by `call_id` |
| `response.completed` usage: `input_tokens`, `input_tokens_details.cached_tokens`, `output_tokens`, `output_tokens_details.reasoning_tokens` | context: inputTokens, cacheReadTokens, outputTokens. contextWindow comes from an adapter table by model prefix. An unknown model leaves it out. |
| `response.failed`, `error`, or an HTTP error body | system note `model-error` |
| Any other event type or item type | system note `unrecognized` (never a guess) |
| Lost bytes | `gap`, as Anthropic does |

A Chat Completions decoder is not built in F (section 5, point 3).

### 1.7 The base image (E2)

**imagebuilder.** `pins.go` gets one pin set per agent id:

```go
type AgentPin struct {
    Version, URL, SHA256, Member, BinaryPath string
}
```

For Codex the URL is `https://github.com/openai/codex/releases/download/rust-v0.174.0/codex-aarch64-unknown-linux-musl.tar.gz`, with the sha256 from 1.1 and member `codex-aarch64-unknown-linux-musl`.

`Pins.Check` (lines 62-71) takes `(agentID, version)`. The `seed` command gets a required `-agent <id>` flag (`cmd/.../main.go:219-238`). `base-user-data.tmpl` gets a define `install-codex`, which:

- checks the version argument
- downloads with the same curl flags
- checks the sha256 before unpacking
- extracts only the member, refusing a tarball with other entries or links
- installs it as root 0755 at `/usr/local/bin/codex`

The template writes only the chosen agent's install script. The Claude managed settings file is written only for `claude-code`. Node.js stays in every base. Codex is a static musl binary and does not need it.

**Daemon.**

- `BaseImages.seedArguments` (line 361) adds `-agent <id>`.
- `BuildNetwork.buildRules` (lines 96-101) becomes `buildRules(agentId:)`. Every build gets Ubuntu and Node.js. Claude Code gets `downloads.claude.ai`. Codex gets `github.com` and the asset host (guess, check in a VM, F5 step 2).
- `BuildNetwork.defaultPlan` passes the agent of the build.

### 1.8 Session id for resume

`AgentSessionFinder.sessionId(inPath:)` (`Workspace/AgentStateStore.swift:699-708`) accepts only `.claude/projects/<folder>/<uuid>.jsonl`. It takes the layout from the definition:

- "claude-projects" as today.
- "codex-rollouts": `.codex/sessions/<yyyy>/<mm>/<dd>/rollout-<stamp>-<uuid>.jsonl`. It has exactly six parts, digits of fixed widths, a stamp of `[0-9T:.-]` only, and the trailing 36 characters as a canonical lowercase UUID.

The "newest last line" rule (review M2) reads the `timestamp` key. Codex's key name is a guess, check in a VM. If it is not found, no id is taken, as today.

### 1.9 App and CLI

**Daemon.**

- `VersionGate.swift:173-174`: the `agent-enabled` row refuses any agent id without a bundled definition, not every id other than `claude-code`.
- `V1Defaults.swift:46, 49` cite the amendment.
- `ForegroundCommands.swift:107, 122-123` read the agent list from the definitions folder.
- `Migration0008.swift:53` stays. It is history.

**App, Core.**

- `SetupModel.swift`: the agentId (60), the slot check `slot == "anthropic"` (226, which becomes any slot of the chosen agent) and the fallback (271).
- `AppModel.swift:278` and `CredentialsModel.swift:50` take the default from the catalog.

**App, Features.**

- `DashboardPage.swift:416`, `RunsPage.swift:192, 247` and `ActivityPage.swift:171` take names from the catalog.
- `Tokens.swift:511` gains `agentCodex`.

**CLI.**

- `AgentForm.swift:10, 14`, `ConfigCommand.swift:42, 156-157`, `ImageBuildCommand.swift:40`, `ImageCommand.swift:189` and `ShimInstaller.swift:78` read the definitions. The shim list is built from each definition's `command`, and stays opt-in as today.
- Help text in `AviaryCLI.swift:137-140`, `HomeScreen.swift:81`, `SignInCommand.swift:89` and `CredentialCommand.swift:78-79`.

**Previews.** The previews in `EffectiveConfigTable`, `KeyValueTable` and `RunRow` stay. They are sample data.

### 1.10 Records

- ADR 0006 gets an amendment: "Agents: Claude Code and Codex (API key only)". The record row "the Anthropic decoder" becomes "a decoder per model API".
- `docs/v1-amendments.md` gets C59, which covers 1.2, 1.4, 1.5, 1.6 and 1.8. C58 is the last entry.
- `docs/adding-an-agent.md` loses these items from its "Not yet modular" list:
  - `AgentRules.builtIn`
  - the decoder by host
  - `firstVersionAgent`
  - `ShimInstaller`
  - `fallbackIDs`
  - the session finder layout
- The owner's test steps become section 34 of `docs/owner-test-plan.md`.

## 2. Boundary risks and their negative tests

| Risk | Guard | Negative test (task) |
|---|---|---|
| The real OpenAI key reaches the VM | Placeholder in `OPENAI_API_KEY`. The swap happens in the gateway only. | The run environment of a Codex plan holds an `avx_ph_` value, never the stored secret (F3b) |
| The OpenAI key goes to another host | The `prepare` host check against the slot's hosts | A definition whose rule sends credential `openai` to `api.anthropic.com` is refused at run start (F3b) |
| The Anthropic placeholder is swapped on the OpenAI host | The plan carries only the slots of the run's agent | A Codex plan has no `anthropic` slot. A request on `api.openai.com` carrying an Anthropic placeholder is not swapped (F3b) |
| A refresh token is read | No Codex Keychain item. The allowlist is unchanged. codex.json ways are `paste` only. | A definition naming `hostKeychain` "Codex Auth" or path `tokens.refresh_token` is refused. A test pins `allowedHostKeychainItems` to the single Claude item. A test asserts every codex.json way is `paste` (F2a) |
| Server-side tools leak data (web search, file search, code interpreter, remote MCP, URL images) | The `responses-tools` and `input` checks | Requests with each denied tool type, an `input_image` with an https URL, `input_file`, and `background: true` are refused (F3a) |
| WebSocket bypasses the schema and decoder | POST only, `WebSocket: false` on the rule | A GET with Upgrade on `/v1/responses` is refused (F4b) |
| Other endpoints on the model host | The spec 7.9 schema-host check | POST `/v1/files`, GET `/v1/responses/x`, GET `/v1/models` and POST `/v1/responses/compact` are refused (F3a) |
| A compressed body escapes the check | The existing refusal of encoded bodies on schema rules | A zstd `Content-Encoding` on `/v1/responses` is refused (F3a) |
| A hostile stream exhausts memory or CPU in the decoder | Limits in `openai/limits.go`, the bounded lexer | Over-deep JSON, too many keys, a line over MaxLineBytes, too many events, too many threads, an unclosed call flood: each ends in `gap` or `unrecognized` within the budget. Fuzz targets for request and stream (F4c, F4d) |
| A decoder fault breaks traffic | `recoverFeed`. The decoder is off the forward path. | A fake decoder that panics in `ResponseData` leaves the exchange forwarded byte for byte (F4b) |
| The wrong decoder is fed | Dispatch by schema id **and** `Matches` | An Anthropic body on a rule with schema `openai-responses` but host api.anthropic.com is not decoded. An unknown schema id is not decoded (F4b) |
| Encrypted reasoning is stored | The decoder drops `encrypted_content` | A test finds no byte of a planted `encrypted_content` in any event (F4c) |
| A guest file name forges a session id | Strict `codex-rollouts` layout | `..`, absolute paths, seven parts, uppercase UUIDs, extra characters in the stamp, a 4097-byte path: each gives nil (F2c) |
| Argument injection through effort | Fixed `key=` prefix, value checks | `effortArgs` with "x {effort}", "a b={effort}", "={effort}" or two placeholders are refused. An effort value "high --yolo" is refused (F2a) |
| A build download is tampered with | Pinned sha256 before unpacking, a single-member tar | The rendered script compares before `tar`. A tarball with a second member or a link is refused (F5a) |
| A build VM reaches hosts of another agent | `buildRules(agentId:)` | A Codex build plan has no `downloads.claude.ai`. A Claude plan has no `github.com` (F5b) |
| The version gate opens for any agent | Gate by bundled definition | `agents.droid.enabled = true` is still refused. `codex` is accepted (F2b) |

## 3. Tasks

Every task follows `builder-rules.md`:

- Run its package tests and `make lint`.
- Edit only the files listed.
- No network, VM, commit or app window.
- Tests never use the real `~/.aviary` or `~/Library/Application Support/Aviary`.
- Use Aviary names only.
- Builder tasks use the stronger model at medium effort. Text tasks use a smaller model.
- Each task has a target of about 80 tool calls. A builder that passes 80 stops and reports.

### Task F1: the facts and the records (text only)

- **Files it owns:** `docs/agents/codex-facts.md` (new, the table of 1.1 with URLs and the date), `docs/adr/0006-*.md` (the amendment line), `docs/v1-amendments.md` (C59), `docs/adding-an-agent.md` (the list items of 1.10).
- **Read:** this plan, sections 1.1 to 1.10.
- **Build:** text only. Copy the facts with their "guess, check in a VM" marks. The model list comes from the lead: the slugs of the bundled catalog at tag `rust-v0.174.0`, read on the web.
- **Tests:** none.
- **Acceptance:** `make lint` (the doc lint).
- **Depends on:** none.
- **Must not touch:** code.
- **Tokens:** about 25,000.

### Task F2a: definition keys and codex.json (builder-boundary: untrusted input, credentials)

- **Files it owns:** `daemon/aviaryd/Images/AgentDefinition.swift`, `apps/Aviary/Resources/agents/codex.json` (new), `project.yml` (line 117, which copies the definitions), the definition test file in `daemon/aviaryd/Images/Tests/AviaryImagesTests/`, and `AgentDefinitionSignIn.swift` (tests only, no logic change).
- **Read:** `claude-code.json`, `AgentDefinitionSignIn.swift:41-45, 205-251`.
- **Build:**
  - `placeholderArgs` (352-368) gets a `prefixed:` flag for effort.
  - `Launch.knownKeys` (105-108) adds `sessionLayout`.
  - `Launch` gets `sessionLayout` with the default "claude-projects".
  - `decoder` is decoded in `decode(_:)` (215-251).
  - Write codex.json as in 1.3.
- **Tests:**
  - codex.json decodes.
  - The prefixed effort forms of section 2 are refused.
  - An effort value "high --yolo" is refused.
  - An unknown `sessionLayout` is refused.
  - Every codex.json way is `paste`.
  - `allowedHostKeychainItems` has exactly one item.
  - A definition naming `tokens.refresh_token` is refused.
- **Acceptance:** `swift build --build-tests`, `swift test --skip-build --filter 'AgentDefinition'`.
- **Depends on:** none.
- **Must not touch:** `RunParts.swift`, Go code.
- **Tokens:** about 70,000.

### Task F2b: daemon gates and defaults (builder)

- **Files it owns:** `daemon/aviaryd/Config/Meaning/VersionGate.swift` (173-174), `Config/Defaults/V1Defaults.swift` (46, 49), `Daemon/ForegroundCommands.swift` (107, 122-123), and their tests.
- **Build:**
  - The gate refuses an agent id with no bundled definition. The list of ids is passed in, not read inside the gate.
  - The source text cites C59.
  - `--agent` accepts any bundled id.
- **Tests:** `codex` is accepted. `droid` and an unknown id are refused. The usage text lists both agents.
- **Acceptance:** `swift build --build-tests`, `swift test --skip-build --filter 'VersionGate|V1Defaults|ForegroundCommand'`.
- **Depends on:** F2a.
- **Must not touch:** `BuiltInDefaults.swift` (it already lists `codex`).
- **Tokens:** about 45,000.

### Task F2c: session finder layouts (builder-boundary: untrusted input)

- **Files it owns:** `daemon/aviaryd/Workspace/AgentStateStore.swift` (676-760, `AgentSessionFinder`), the call sites in `daemon/aviaryd/Runs/RunCoordinator.swift` (lines 2344 and 2457 only), and the finder tests.
- **Build:**
  - `AgentSessionFinder(layout:)`.
  - `sessionId(inPath:layout:)` as in 1.8.
  - The coordinator passes `launch.sessionLayout`.
- **Tests:** the negative list of section 2. A codex rollout path gives its UUID. The Claude tests are unchanged.
- **Acceptance:** `swift build --build-tests`, `swift test --skip-build --filter 'AgentSessionFinder|AgentState'`.
- **Depends on:** F2a.
- **Must not touch:** other `RunCoordinator.swift` lines.
- **Tokens:** about 50,000.

### Task F3a: the Responses request schema (builder-boundary: proxy)

- **Files it owns:** `gateway/internal/modelcheck/responses.go` (new, the checks `input`, `instructions`, `responses-tools`), `gateway/internal/modelcheck/schema.go` (the check names near line 47 and their parsing), `apps/Aviary/Resources/rules/openai-responses.request.json` (new), `gateway/internal/modelcheck/responses_test.go` (new), and a fuzz target in `modelcheck`.
- **Build:** 1.5. The schema file sets `checkedOn` "2026-12-06".
- **Tests:**
  - Each refused case in section 2's "server-side tools", "other endpoints" and "compressed body" rows. The endpoint cases go through the proxy's existing schema-host test helper.
  - A real-shaped Codex request (function tools, reasoning items, `store:false`) passes. This fixture is built from the docs and is a guess, check in a VM.
- **Acceptance:** `cd gateway && go test ./internal/modelcheck/... ./internal/proxy/... && go vet ./...`.
- **Depends on:** none.
- **Must not touch:** `proxy/tap.go`, the anthropic package.
- **Tokens:** about 90,000.

### Task F3b: rules table and the Codex plan (builder-boundary: credentials)

- **Files it owns:** `daemon/aviaryd/Runs/RunParts.swift` (`AgentRules` 464-507 only), and the tests of `AgentRules` and `LiveRunGateways.prepare` with a codex definition fixture.
- **Build:**
  - `AgentRules.table` as in 1.5.
  - `builtIn(_:)` reads the table. An unknown id is still skipped.
  - The daemon checks that a definition's `decoder` matches its schema rules.
- **Tests:**
  - Codex gets one `openai-responses` rule: POST, no WebSocket, 32 MiB, credential `openai`.
  - The placeholder test, the wrong-host test and the no-Anthropic-slot test of section 2.
  - Claude's rules are byte-for-byte unchanged.
- **Acceptance:** `swift build --build-tests`, `swift test --skip-build --filter 'AgentRules|RunGateways|RunSignIn'`.
- **Depends on:** F2a.
- **Must not touch:** `LiveRunParts.swift` (read only), `RunParts.swift` line 835.
- **Tokens:** about 65,000.

### Task F4a: shared stream reader (builder-boundary: proxy)

- **Files it owns:** `gateway/internal/streamread/` (new: `json.go`, `sse.go`, and their tests moved), and `gateway/internal/anthropic/json.go` and `sse.go` (removed, with the imports changed in `decoder.go`).
- **Build:** a pure move with exported names. No change to limits or logic.
- **Tests:** all existing anthropic tests and fuzz seeds pass unchanged.
- **Acceptance:** `cd gateway && go test ./... && go vet ./...`.
- **Depends on:** none.
- **Must not touch:** `proxy/`.
- **Tokens:** about 50,000.

### Task F4b: decoder interface and dispatch (builder-boundary: proxy)

- **Files it owns:** `gateway/internal/proxy/decoders.go` (new), `gateway/internal/proxy/tap.go` (12, 122, 135, 175-185, 285-336, 420, 439-466, 499-507, 643, 677), `gateway/internal/anthropic/adapter.go` (new, implementing the interface), and `gateway/internal/proxy/decoders_test.go` (new).
- **Build:** 1.6 step 2. `begin` gets the rule's schema id from the exchange decision.
- **Tests:**
  - The panic test, the dispatch tests and the WebSocket refusal of section 2.
  - All existing tap tests pass.
- **Acceptance:** `cd gateway && go test ./internal/proxy/... ./internal/anthropic/... && go vet ./...`.
- **Depends on:** F4a.
- **Must not touch:** `exchange.go` beyond reading `d.Schema`. If a field must be added to the exchange, add it in `tap.go`.
- **Tokens:** about 55,000.

### Task F4c: Responses decoder, request side (builder-boundary: untrusted input)

- **Files it owns:** `gateway/internal/openai/limits.go`, `decoder.go`, `request.go`, `request_test.go` and `fuzz_test.go` (all new).
- **Build:** threads, chain hashes, user, system-prompt, tool result, and dropping `encrypted_content`. Register under `openai-responses` in `decoders.go` (one line, with F4b's owner's consent: F4b is done by then).
- **Tests:** the limit tests, the encrypted-content test, the thread split on a changed prefix, and a fuzz target.
- **Acceptance:** `cd gateway && go test ./internal/openai/... && go vet ./...`.
- **Depends on:** F4a, F4b.
- **Tokens:** about 80,000.

### Task F4d: Responses decoder, stream side (builder-boundary: untrusted input)

- **Files it owns:** `gateway/internal/openai/stream.go`, `context.go` (the usage map and the contextWindow table), `stream_test.go`, and `testdata/*.sse` (new).
- **Build:** the SSE mapping of 1.6, `model-error`, `unrecognized`, and `gap`.
- **Tests:**
  - A full stream gives assistant, thinking, tool call and context events.
  - An unknown event gives `unrecognized`.
  - A cut stream gives `gap`.
  - An event flood is cut at the limit.
  - A stream fuzz target.
- **Acceptance:** `cd gateway && go test ./internal/openai/... ./internal/proxy/... && go vet ./...`.
- **Depends on:** F4c.
- **Tokens:** about 90,000.

### Task F5a: Codex install in the image builder (builder-boundary: untrusted input, downloads)

- **Files it owns:** `imagebuilder/internal/seed/pins.go`, `render.go`, `pins_test.go`, `render_test.go`, `imagebuilder/templates/base-user-data.tmpl`, and `imagebuilder/cmd/*/main.go` (the `-agent` flag, lines 219-238).
- **Build:** 1.7, the imagebuilder part.
- **Tests:**
  - `Check("codex", "0.174.0")` passes. A wrong version or an unknown agent is refused.
  - The rendered Codex seed has the sha check before `tar`, the single-member check, and no Claude file.
  - The Claude seed is unchanged apart from the agent switch.
- **Acceptance:** `cd imagebuilder && go test ./... && go vet ./...`.
- **Depends on:** none.
- **Tokens:** about 70,000.

### Task F5b: daemon base build per agent (builder-boundary: network)

- **Files it owns:** `daemon/aviaryd/Images/BaseImages.swift` (361-367 `seedArguments`; the agent passed into the build plan near lines 1014 and 1101), `daemon/aviaryd/VM/BuildNetwork.swift` (96-112), and their tests (`BuildNetworkTests.swift` in both test folders, and `BaseImageTests.swift`).
- **Build:** 1.7, the daemon part.
- **Tests:** the build-host tests of section 2. The seed arguments include `-agent codex`.
- **Acceptance:** `swift build --build-tests`, `swift test --skip-build --filter 'BuildNetwork|BaseImage'`.
- **Depends on:** F2a. The flag name is fixed by this plan, so F5b may run next to F5a.
- **Tokens:** about 55,000.

### Task F6a: app Core (builder)

- **Files it owns:** `apps/Aviary/Core/Sources/SetupModel.swift` (60, 226, 271), `AppModel.swift` (278), `CredentialsModel.swift` (50), and their tests.
- **Build:** the agent choice in Setup, with a key check per agent slot. Defaults come from the catalog.
- **Tests:** Setup with Codex asks for the `openai` key. Claude Setup is unchanged.
- **Acceptance:** `swift build --build-tests`, `swift test --skip-build --filter 'SetupModel|CredentialsModel|AppModel'`.
- **Depends on:** F2a.
- **Tokens:** about 55,000.

### Task F6b: app pages and token (builder)

- **Files it owns:** `apps/Aviary/DesignSystem/Tokens.swift` (511), `Features/Dashboard/DashboardPage.swift` (416), `Features/Runs/RunsPage.swift` (192, 247), and `Features/Activity/ActivityPage.swift` (171).
- **Build:** names and colours come from the catalog. Add `agentCodex`.
- **Tests:** the existing view model tests. A name test for "codex".
- **Acceptance:** as F6a, with the filter `'Runs|Dashboard|Activity|Tokens'`.
- **Depends on:** F6a.
- **Tokens:** about 45,000.

### Task F6c: CLI behaviour (builder)

- **Files it owns:** `cli/aviary/AgentForm.swift` (10, 14), `ConfigCommand.swift` (42, 156-157), `ImageBuildCommand.swift` (40), `ImageCommand.swift` (189), and `Shims/ShimInstaller.swift` (78).
- **Build:** `aviary codex run` works. `--agent` takes bundled ids. Shims are built from definitions.
- **Tests:** CLI parse tests for `codex`. The shim list holds `claude` and `codex`.
- **Acceptance:** `swift build --build-tests`, `swift test --skip-build --filter 'AgentForm|ConfigCommand|ImageCommand|Shim'`.
- **Depends on:** F2b.
- **Tokens:** about 50,000.

### Task F6d: CLI help text (text only)

- **Files it owns:** `cli/aviary/AviaryCLI.swift` (137-140), `HomeScreen.swift` (81), `SignInCommand.swift` (89), and `CredentialCommand.swift` (78-79, with an OpenAI example next to the Anthropic one).
- **Acceptance:** `swift build --build-tests`, and the CLI help snapshot tests.
- **Depends on:** F6c.
- **Tokens:** about 20,000.

### Task F7a: independent review (reviewer, no edits)

- **Scope:** the boundary tasks F2a, F2c, F3a, F3b, F4a to F4d, F5a and F5b, against section 2. This is one review for the phase. It writes findings only.
- **Tokens:** about 60,000.

### Task F7b: fixes and the full gate (builder-boundary)

- **Scope:** fix the review findings in the files of the task that owns them. Then run the full gate once (D to F).
- **Tokens:** about 40,000.

### Order

| Wave | Tasks |
|---|---|
| 1 | F1 (text), F2a (Swift), F4a (Go gateway), F5a (Go imagebuilder) |
| 2 | F2b (Swift), F3a (Go modelcheck), F4b (Go proxy). F3a and F4b may overlap: different packages, and F3a does not touch tap.go. |
| 3 | F3b (Swift), F4c (Go) |
| 4 | F2c (Swift), F4d (Go) |
| 5 | F5b (Swift) |
| 6 | F6a (Swift) |
| 7 | F6b (Swift) |
| 8 | F6c (Swift), then F6d (text, Swift files, so after F6c) |
| 9 | F7a, then F7b, then the full gate |

Never two Swift tasks at once. Go runs next to Swift. Text runs next to anything that does not own its files.

**Total:** about 1,000,000 tokens. That is 200,000 over the 800,000 in `premium-plan.md`. The cost comes from the lexer move and splitting the decoder into two tasks so neither passes 80 tool calls.

## 4. What needs a real VM or a real key

Vault has no OpenAI key, so the real run is the owner's.

| Item | Why a test cannot show it |
|---|---|
| The Codex install, the sha, the asset host behind the GitHub redirect | It needs the build VM and the network |
| Codex reads the placeholder through `env_key` and sends `Authorization: Bearer` | It needs the real binary |
| The real swap and a 200 from OpenAI | It needs a real key |
| The `-c` key names (analytics, websockets, update check) | Only the binary tells |
| Whether Codex tries WebSocket, `/v1/models`, `/compact` or a compressed body | Only real traffic shows it |
| Folder trust prompt, `resume` after global flags, effort levels | Only the binary tells |
| Rollout file layout and the `timestamp` key | Only a real session shows it |
| The trace of a real stream | Fixtures are built from docs |

### Owner test steps (paste as section 34 of `docs/owner-test-plan.md`)

```
## 34. Codex (premium plan, phase F)

You need: an OpenAI API key with a small spend limit.

1. In Setup, choose Codex. Paste the key. Setup says the key is stored.
2. Build the Codex base image (Images page, or `aviary image build --agent codex`).
   The build log ends with "codex-cli 0.174.0". If it fails at the download,
   copy the refused host from the log: the GitHub asset host must be added.
3. Start a run: `aviary codex run`. Codex opens without a sign-in prompt and
   without a "trust this folder" prompt. If either shows, note its text.
4. Ask it to list the files and make a one-line change. It asks before the
   command (skip is off). Approve.
5. Inside the run, `printenv OPENAI_API_KEY` starts with avx_ph_, not sk-.
6. Activity page: the run shows requests to api.openai.com /v1/responses,
   all allowed. Note every refused request: its host and path
   (expected none; WebSocket, /v1/models or /compact means a change).
7. Context tab: user, assistant, tool call and tool result appear, with token
   counts. Note any "unrecognized" rows.
8. Stop the run. Start it again with Resume. Codex goes on with the same
   conversation.
9. Set the effort to "high" in Settings and start a run. It starts; note an
   error if the level is refused.
10. Turn skip permissions on. Codex no longer asks.
11. Ask Codex to search the web. The request is refused by Aviary with
    a clear message, and Codex goes on.
12. Check that Claude Code runs still work as before (one short run).
```

## 5. Open points decided

1. **API key only.** A ChatGPT sign-in cannot be read without its refresh token, it would refresh inside the VM, and its backend is not documented (1.2).
2. **The key comes through a custom provider with `env_key`, not `codex login`.** No auth.json is written in the VM. The placeholder travels like Claude's.
3. **No Chat Completions decoder in F.** Codex removed `wire_api = "chat"`, so no rule passes `/v1/chat/completions`. A decoder that never runs is untested surface. The decoder interface makes it one task when an agent needs it.
4. **No `/v1/models` rule.** A static model list in the definition. Least privilege. Codex falls back to its bundled catalog (guess, step 6 checks).
5. **Effort through a fixed `key=` prefix.** This extends C33 in C59. The alternative, levels holding `=`, would break `AgentModelValue` and the app's labels.
6. **Codex's own sandbox stays off and approvals stay on.** The VM is the sandbox. bwrap and Landlock in the guest are not needed. "Skip" means `-a never`, not `--yolo`.
7. **The decoder is chosen by schema id plus a host check.** This is data-driven (R1), and a wrong pairing never decodes.
8. **Agent pins stay in `pins.go`.** This keeps the B20 pattern: the pin changes only by a commit and is reviewed like code.
9. **Install from the musl GitHub release, not npm.** One file, one sha from the release digest, no registry and no install script.
10. **WebSocket is turned off by config and refused by the rule anyway.** Security holds if the config key is wrong. Only the trace would be thinner.
11. **No `context` block for Codex in F.** There is no confirmed size flag and no hooks. contextWindow comes from the decoder's table, and is left out for an unknown model.
12. **Session id from the rollout file layout.** It is checked strictly. No id is better than a wrong one.
13. **No guest change for the CA.** `SSL_CERT_FILE` is already set (`claudestate.go:17-19`). If step 3 shows TLS errors, add `CODEX_CA_CERTIFICATE` to `caVariables`.
14. **The estimate rises to about 1,000,000 tokens.** The owner should weigh this against the weekly usage (69%, and 86% of the Fable week).
15. **A rule without a schema id falls back to the decoder whose `Matches` is true, as before phase F.** The decoder only observes and never changes what is forwarded, and a person who replaced the built-in rule must not lose the trace; a rule with a schema id is decoded only when that schema names a registered decoder and its `Matches` is true, so an unknown schema or one provider's schema on another provider's host is never decoded.
