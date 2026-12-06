# Codex facts

Checked on 6 December 2026, on the web. A fact that could not be confirmed is marked
"guess, check in a VM". Task F5 and the VM checks of `docs/plans/premium-f-plan.md` settle
each guess. The plan is the source of this table (section 1.1).

Model names: not confirmed, check in a VM. This file lists none. The slugs of the catalog
bundled with release `rust-v0.174.0` are read in a VM, and only then go into `codex.json`.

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
| Model list | Not confirmed, check in a VM. How it works: a catalog from `/models` under the provider's base_url. An API key alone does not start discovery at the default path. `model_catalog_json` (an absolute path) replaces the bundled catalog and stops fetching. Entries hold `slug`, `display_name` and `supported_reasoning_levels`. | https://learn.chatgpt.com/codex/model-catalogs |
| ChatGPT-mode hosts | `chatgpt.com/backend-api/codex/responses` and `/models`. These are not documented as an API. | same |
| Telemetry | Codex sends anonymous usage and health data. `[analytics] enabled=false` and `[feedback] enabled=false` turn it off. The host is a guess, check in a VM. The update-check host is also a guess, check in a VM. | https://learn.chatgpt.com/docs/config-file/config-advanced.md |
| Flags | `-m/--model`, `-a/--ask-for-approval on-request\|never`, `-s/--sandbox read-only\|workspace-write\|danger-full-access`, `--dangerously-bypass-approvals-and-sandbox` (`--yolo`), `-c key=value` (TOML), `-C/--cd`, `-p/--profile`. `codex resume <SESSION_ID>` or `--last`. `codex exec` has `--json`, `--ephemeral` and `--skip-git-repo-check`. | https://learn.chatgpt.com/docs/cli/reference.md |
| Effort | `-c model_reasoning_effort=<level>`. The levels `medium` and `xhigh` were seen. The full list (minimal, low, medium, high, xhigh) is a guess, check in a VM. | same |
| Files | Config is `~/.codex/config.toml`. History is `~/.codex/history.jsonl`. Sessions live under `~/.codex/sessions/`. The rollout layout `YYYY/MM/DD/rollout-<time>-<uuid>.jsonl` is a guess, check in a VM. | https://learn.chatgpt.com/docs/config-file/config-advanced.md |
| Other guesses, check in a VM | Whether `-c` applies before a `resume` subcommand. Whether a first run asks to trust the folder. Whether request bodies are zstd-compressed with an API key. Whether Codex calls `/v1/responses/compact`. | none |
