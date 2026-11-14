# Brief: spike 3, credentials and Claude Code bring-up

Written 14 November 2026 by the managing session. For the development agent. Status: **not approved to start**; the owner gives the go-ahead. Starts after spike 2.

## Question

With TLS interception by a per-run certificate authority, Claude Code in the guest holding only a placeholder, and a host process adding the real credential: does Claude Code answer a prompt in a fresh VM, with an API key and with the long-lived token from `claude setup-token`, in interactive mode and with `-p`?

Written down as well: every first-run dialog and how it is pre-answered, the placeholder format each variable accepts, and every host and path Claude Code contacts. And, for amendment C3: what it costs to hand each connection from the network stack to a second process over a Unix socket, against intercepting in the same process, so the owner can choose one gateway process or two.

## Read first, in full

From the specification: 7.8, 7.9, 10.2, 10.3, 10.6, 10.7, 10.8, 10.10, the TLS rows of 10.5, 12.1 (the Claude Code definition), 12.3, 12.7 (the test request), and the managed settings paragraph of 11.8. The spec's names follow ADR 0001; its placeholder prefix `abx_ph_` becomes `avx_ph_` for the spike (not yet in ADR 0001; the owner confirms the final prefix).

From this repository: ADR 0005 (row 3), ADR 0006, amendments A7, B4, B5, B11, B13 (subscription login, `anthropic-account`), B14 to B18, C1 and C3; A3 and B1 for context only. The spike 1 finding, `spikes/s2-filedoor/README.md` and the spike 2 finding.

## What to build

Throwaway code under `spikes/s3-credentials/`. Copy what it needs from the earlier spikes; do not edit them.

1. **Launcher:** spike 2's launcher, without the share. Keep the disk settings of B14 (`cached`, `fsync`, balloon on, printed in every log), the heartbeat with free disk and load, the console markers and the close of the parent's socket end (B16).
2. **Gateway** (`s3-gateway`, Go), following B17 as far as the spike needs. From gvisor-tap-vsock only the switch, frame handling and DHCP; if the library cannot be used without its own forwarders, say so in the finding.
   - DNS of its own (B4): every A query gets a synthetic address from `198.18.0.0/15`, unique per name; AAAA, HTTPS and SVCB get an empty answer. No query leaves the Mac.
   - TCP 443 to a synthetic address goes to the intercepting proxy. Every other TCP port, a direct address, UDP other than DNS and IPv6 are refused or dropped, and recorded or counted. There is no direct route out.
   - Run CA (10.6): ECDSA P-256, made at start, private key in memory only. Leaf per name, cached. SNI must equal the name of the synthetic address. Offer `h2` and `http/1.1`; record the choice.
   - Upstream: resolve on the Mac, apply the address checks of A7, verify TLS, never skip verification. Stream bodies and server-sent events (B11).
   - Injection (10.8): on `api.anthropic.com` only, `x-api-key` or `Authorization: Bearer` whose value equals this boot's placeholder is replaced by the real secret. Any other value there is blocked as foreign. The placeholder seen on any other host, in any header or body, is blocked and recorded.
   - A cap on forwarded model requests (`POST /v1/messages*`), default 6 per boot; beyond it the gateway answers 429 itself.
   - `--split`: the network stack and the proxy run as two processes joined by a Unix stream socket, with a small header per connection (name, port, guest port). Only the proxy process ever holds the secret.
   - A sink name inside the proxy (for example `sink.s3.internal`) that serves N MiB of zeros over intercepted TLS, for the C3 timings.
3. **Record**, JSON lines per connection and exchange: time, name, port, ALPN, method, path without query values, status, sizes, header names, `content-encoding`, the credential action (injected, none, blocked), and for `/v1/messages` the top-level field names of the body. Never a header value of `x-api-key`, `authorization` or `cookie`, never a body, except up to 1 KiB of an upstream 4xx or 5xx error body.
4. **Prepare boot:** a new base disk `base-s3.raw` from spike 2's `base-s2.raw` (if spike 2 left none, repeat its steps for `nodejs`, `npm`, `git` and user `agent`). Install `@anthropic-ai/claude-code` at one pinned version, recorded, with `npm install -g` as root in the guest. This boot uses spike 2's netstack unchanged; it is the only boot with a direct route, and it carries no credential and runs no prompt.
5. **Guest scripts:** a cell runner that starts each cell as `agent` with a fresh home folder; a driver in python3 that runs `claude` on a pseudo-terminal, prints each screen to the console with a fixed prefix, sends keys only as the cell says, and sends the prompt; the health loop of spike 2; and a dump step (below).
6. **`s3-scan`** on the Mac: reads the secret the same way the gateway does, searches files and raw disk images for it, its base64 and URL-encoded forms and its last 20 characters, and prints per target only the bytes scanned, the hit count and the first 8 hex digits of the secret's SHA-256.

## Runs

Each cell starts from a fresh clone of `base-s3.raw` or a fresh home folder, as said. Prompt everywhere: "Reply with the word OK and nothing else.", model `haiku`, working folder an empty git repository in `agent`'s home. Product settings mean `/etc/claude-code/managed-settings.json` with the env of 11.8 minus the OpenTelemetry lines, plus `DISABLE_AUTOUPDATER=1`.

- **Phase A, no real credential** (the gateway forwards the placeholder unchanged; expect 401 from Anthropic, which costs nothing). One or two boots, a fresh home per cell:
  1. Interactive, nothing pre-seeded, once per variable (`ANTHROPIC_API_KEY`, `CLAUDE_CODE_OAUTH_TOKEN`): walk every dialog to the prompt and record each screen and the key that answered it.
  2. Placeholder format, per variable and in both modes: `avx_ph_anthropic_<16 hex>` (7.8) and the same with an `sk-ant-` style prefix (12.3). Accepted means a request leaves the guest carrying it.
  3. Pre-seeding: the candidate entries in `agent`'s `~/.claude.json` and settings, until an interactive start reaches the prompt with no dialog, per variable. `-p` without any pre-seeding.
  4. Trust: the run CA in the system store only; in `NODE_EXTRA_CA_CERTS` only; in neither (expect a TLS refusal, recorded).
  5. Host inventory: one `-p` run per variable with default settings and one with product settings.
- **Phase B, real credential:** four fresh boots, API key and token, each interactive and `-p`, pre-seeded as found in A3, product settings. One credential at a time, each after the owner's yes at that moment.
- **Phase C, C3:** no credential. Same build, in-process and `--split`, at least three runs each, order alternated: download 1 GiB from the sink three times (MB/s); 500 sequential new connections with one small request each (median and 95th percentile); CPU seconds and peak memory of each host process.

## Proving the secret stayed out

The secret comes from the owner at run time: the gateway runs a fetch command the owner names (Vault or a Keychain item, for example `security find-generic-password -w -s <name>`) and keeps the output in memory. Never in an environment variable, an argument, a file, a log, the console or the finding; the builder never runs that command in its own shell. After each phase B cell, as root in the guest, write to the guest disk `/proc/*/environ` and `/proc/*/cmdline` of every process, `agent`'s `~/.claude.json` and `~/.claude/`, and the readable memory of each `claude` process (at most 1.5 GB). Then `s3-scan` covers: the raw disk clone before it is deleted, every run folder and log, the console logs, the repository working tree, tracked and untracked, and the finding before commit, and `ps -wwE` of the gateway processes during the run. Positive controls: the same scan finds the placeholder in the guest dump, and finds a generated dummy value in a control file. Pass: zero hits for the secret, both controls hit.

## Limits

- Paid requests: only phase B, at most 6 forwarded model requests per boot and 24 in all; expected 1 to 3 per cell. Report the count per cell from the gateway's record. Anything over the expectation: stop and ask before a rerun.
- Downloads, each with the owner's yes and its size stated first: Claude Code's npm package and its linux-arm64 binary (read the size from the registry's metadata first); spike 2's packages only if `base-s2.raw` is missing. Go modules: expected none beyond the module cache; ask for any. No new Ubuntu image.
- Disk: start with at least 10 GB free; stop below 6 GB. Load average checked before each boot, as in spike 2. One VM at a time, 2 CPUs, 4 GB. No Docker, no sudo on the Mac, no change to its network settings.
- Out of scope: root and `--dangerously-skip-permissions`, hooks, OpenTelemetry, the decoder, request schemas (7.9), allowlist rules, pipe mode frames (B1), the share, a separate injector process, sandbox profiles.
- If interception fails because Claude Code refuses the run CA, test the plain-HTTP base URL of 10.6 (`ANTHROPIC_BASE_URL=http://anthropic.aviary.internal`) once, and report.
- When finished, stop the VM, delete the disk clones and dumps, and list the files left outside the repository with sizes. The owner removes the credential from wherever it was put for the spike.

## Passes when

1. In each of the four phase B cells Claude Code printed OK, in a fresh VM, holding only the placeholder. If not: stop and report; do not redesign.
2. Every first-run dialog is written down with its screen text and its pre-answer, and a pre-seeded start shows none, for both variables.
3. The accepted placeholder format is known for each variable.
4. A table of hosts, methods and paths, with status and credential action, for phase A defaults, phase A product settings and phase B.
5. The secret scan passed as above.
6. The C3 numbers are written down with run count, median and range.
7. No boot showed a corrupt guest, or the ones that did are reported with their logs.

## What to deliver

- The code under `spikes/s3-credentials/` with a short README on how to run it.
- A finding in `docs/spikes/s3-credentials.md`: the answers, the dialog list, the inventory, the scan results, the C3 table, the Claude Code version, what was run and what was not, every surprise, and anything in spec 7.8, 7.9, 10, 12.1, 12.3 or the amendments that the spike shows to be wrong.

## Expected, to verify in the spike

- `ANTHROPIC_API_KEY` is approved once in interactive mode and always used with `-p`; `CLAUDE_CODE_OAUTH_TOKEN` holds a one-year token from `claude setup-token`; `--bare` ignores the token ([authentication](https://code.claude.com/docs/en/authentication)).
- The npm package installs a native binary through a per-platform optional dependency and wants Node 22, but runs on older Node with an `EBADENGINE` warning ([setup](https://code.claude.com/docs/en/setup)).
- The binary trusts its bundled roots and the system store, plus `NODE_EXTRA_CA_CERTS`; `CLAUDE_CODE_CERT_STORE` chooses ([network config](https://code.claude.com/docs/en/network-config)).
- Hosts: `api.anthropic.com` (model, feature flags, telemetry), `platform.claude.com`, `claude.ai`, `downloads.claude.ai`, `registry.npmjs.org`, `raw.githubusercontent.com`, two Datadog intake hosts; a first-run check against `api.anthropic.com` or `platform.claude.com` ([network config](https://code.claude.com/docs/en/network-config)).
- `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC`, `DISABLE_AUTOUPDATER`, `DISABLE_TELEMETRY`; `IS_DEMO` skips onboarding ([env vars](https://code.claude.com/docs/en/env-vars)).
- The only client-side key check is for characters a header cannot carry ([errors](https://code.claude.com/docs/en/errors)).
- Pre-seeding through `hasCompletedOnboarding`, `customApiKeyResponses.approved` (last 20 characters of the key) and per-project `hasTrustDialogAccepted` in `~/.claude.json`: undocumented, community practice ([example](https://www.jedi.be/blog/2025/automating-claude-code-configuration)); the token may be ignored until onboarding is complete ([issue 46259](https://github.com/anthropics/claude-code/issues/46259)).
- Real key prefixes `sk-ant-api03-` and `sk-ant-oat01-`: from memory, no source.
