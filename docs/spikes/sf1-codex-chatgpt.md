# SF-1: Codex with a ChatGPT subscription

Date: 11 December 2026. Plan: `docs/plans/next-version-plan.md`, stage F. Codex on the Mac:
`codex-cli 0.177.1` (Homebrew). No secret value was printed; only key names, lengths and claims.

## The sign-in file

`~/.codex/auth.json`, owner the user, mode 0600, about 4 KiB.

| Key | Holds |
| --- | --- |
| `auth_mode` | `chatgpt` |
| `OPENAI_API_KEY` | null |
| `tokens.access_token` | the bearer token, a JWT (about 1.8 KB) |
| `tokens.id_token` | a JWT with the plan and account claims |
| `tokens.refresh_token` | the refresh token |
| `tokens.account_id` | the ChatGPT account id (36 characters) |
| `last_refresh` | when Codex last renewed the token |

There is no expiry key. The expiry is the `exp` claim of the access token (about 10 days after
a sign-in). The claim `https://api.openai.com/auth` holds `chatgpt_account_id` and
`chatgpt_plan_type`.

## Hosts and headers (from the Codex binary)

- Model calls: `https://chatgpt.com/backend-api/codex/...` (the Responses API under that base).
- Token: `Authorization: Bearer <access_token>`. Account: header `chatgpt-account-id`.
- Renewal: `https://auth.openai.com/oauth/token`.

## Decisions for F1 to F4

- `tokenPath` is `tokens.access_token`; `accountPath` is `tokens.account_id`; the expiry is read
  from the token's `exp` claim (no `expiresAtPath`).
- The VM gets a placeholder `auth.json` with `auth_mode: chatgpt`, placeholder JWTs that carry
  the real account id and plan claims but no signature, and no refresh token. The gateway puts
  the real bearer token on requests to `chatgpt.com` only.
- Requests to `auth.openai.com/oauth/token` from the VM are refused: the Mac's Codex renews
  the token, and Aviary reads the file again at each run start.

## Not proven yet

Whether Codex in the VM accepts the placeholder file, and the exact paths it calls, are checked
by the real run of task F5 (it needs the owner's subscription, which is signed in on this Mac).
