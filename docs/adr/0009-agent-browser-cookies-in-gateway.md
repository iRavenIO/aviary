# ADR 0009: the agent browser keeps session cookies in the gateway

Date: 7 December 2026. Status: idea accepted by the owner on 7 December 2026; on 19 December
2026 the jar became placeholders swapped by the gateway (`docs/plans/agent-browser-plan.md`,
section 7); the scopes are in section 7.4 of that plan. Decided by: Kousha Ghodsizad. Plan entry: `docs/plans/coming-features-plan.md`,
section "Agent browser".

## Context

The owner wants each agent to have one browser tab it controls from inside the run's VM. The
person can take over the same tab. Sign-ins made in one run should be usable by later runs:
what a project's session saves should also be available to all projects, while a sealed run
shares nothing.

A browser keeps sign-ins in cookies. Whoever holds a session cookie is signed in as that
person. If the cookies sit in the VM, the agent can read them and send them out, and a page
that tricks the agent can plant its own cookies, which then spread to other runs.

## Options considered

| Option | For | Against |
|---|---|---|
| Three named Chromium profiles (all projects, this project, this run), copied into the VM | Every kind of site data is kept, including localStorage | The agent sees every cookie of the profile; two runs cannot open one profile folder at the same time; a planted cookie spreads to every project |
| Session cookies held by the gateway on the Mac, injected into requests; a throwaway Chromium profile per run | The agent never sees a session cookie; no profile lock; the scope is a field on each cookie, not a profile; same model as credentials today | The gateway must follow the cookie rules exactly; cookies that page scripts read, and tokens in localStorage, are not covered |

## Decision

Session cookies live outside the VM and the gateway injects them, as it does for credentials.

- The gateway removes each HttpOnly cookie from `Set-Cookie` before the response reaches the
  VM, keeps it on the Mac, and adds it to later requests that match it by Domain, Path,
  Secure, SameSite and expiry.
- Cookies that page scripts must read (not HttpOnly) and tokens in localStorage or IndexedDB
  stay in the run's browser and are deleted with it.
- Each kept cookie has a scope: this run, this project, all projects. What a project's run
  saves is saved for all projects as well, automatically. A run with scope "this run" is
  sealed: nothing comes in and nothing goes up. Permissions never pass from a higher scope to
  a lower one.
- The person chooses the scope at the Allow prompt.
- The Chromium profile inside the VM is thrown away at the end of every run.
- Chromium in the VM does not use QUIC, so all its traffic passes the gateway.
- The tab opens `https://iraven.io` by default.

## Safeguards

- A cookie page lists what went up to "all projects", from which run, with an undo.
- The person names the sites whose cookies may go up to "all projects" at all.
- The gateway's cookie code is security code: negative tests and an independent review before
  its commit.
- Passwords are never stored in Chromium. They stay in Aviary's credentials; filling a sign-in
  form needs its own amendment, because C79 never swaps a placeholder in a body.

## Consequences

- The gateway part of the specification needs an amendment for the cookie jar.
- The trace contract needs a `browser` event, written by an Aviary-owned relay between the
  agent and Chromium's DevTools Protocol, not by the agent.
- The base image grows by Chromium.
- Sites that keep their sign-in only in localStorage must be signed in to again in each run.
