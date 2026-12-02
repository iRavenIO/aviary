# M3 plan: the gateway

Written by the managing session on 2 December 2026. M3 is the controlled network of a run:
`av-netstack` in full, `av-proxy`, `av-injector`, the run CA, credential slots, the checks on
model API requests, the build network policy and the sandbox profiles (roadmap 3.3;
specification 10 and 7.7 to 7.9).

The facts this plan rests on, with `path:line` and page references, are in
`docs/plans/m3-survey.md`. A task block points into that file instead of repeating it. The
layout and conventions of `docs/plans/m2-plan.md` (sections 1, 3 and 4) still hold. Builders
follow `docs/plans/builder-rules.md`.

## 1. Rulings

Each one is a reading of the specification, the amendments or an ADR, unless it says
"amendment". The letter D with a number is the open decision of the survey, section D.

| # | Ruling |
|---|---|
| G1 | D1, Allow and `run.network.disable`. Allow adds the rule even when its id is listed in `disable`. The person asked for the rule by name, and that is the newer and more specific act. The `disable` list is not changed. The code already does this (`EffectiveConfig.swift:252-254`); the open point in the handover is closed by this ruling. |
| G2 | D2, two processes. `av-netstack` and `av-proxy` stay separate, as the specification says. A fault in the frame parser must not reach the run CA key. The hand-off is a Unix socket pair made by `aviaryd`. Amendment C3 is closed with this answer. |
| G3 | D3, no `av-egress` in v1 (ADR 0006). In open mode a DNS query that is not A gets an empty answer and a record. AAAA gets an empty answer in both modes. A connection to a direct address on an HTTP or HTTPS port goes through `av-proxy` and `av-injector`, and the injector does the address check. Any other TCP stream is reset and recorded as blocked, reason "protocol not supported in this version". UDP other than DNS and DHCP is dropped and counted. |
| G4 | D4, amendment B4 wins. Every A query gets a synthetic address in both modes, also for a name that is always blocked. The refusal happens in `av-proxy`: 403 for HTTP, and for HTTPS a 403 after the handshake when the name is one the proxy may mint for, a reset otherwise. The expectations of NP-1, S-4 and the sentence of spec 16.4 change: the name resolves and the request is refused. `docs/traceability.md` says so on those rows. |
| G5 | D5, amendment C8. v1 has no pause for a network alert (ADR 0006 defers monitor pause rules and canaries). A placeholder sent to the wrong place and a foreign credential on a model API are blocked, recorded as an alert and added to the run's notes; the run goes on. The placeholder is worth nothing outside the injector, so nothing leaks. A helper that exits ends the run as a Stop, "network gateway stopped" (ADR 0007). NP-13, NP-15, NP-16 and S-11 expect "blocked and recorded" in v1. |
| G6 | D6, names by the pattern of ADR 0001. Placeholder prefix `avx_ph_`; alias host `anthropic.aviary.internal`; CA common name "Aviary Run <run-id>"; the 403 body says Aviary. The prefix a slot shows to the agent is a field of the slot, so a format the agent insists on can be set after spike 3 with no code change. |
| G7 | D7, fakes first. Everything is built and gated against a fake model API and a fake upstream with a test CA. The run with a real credential is the last task and an owner step: on 2 December 2026 Vault names `kv/platform/anthropic` but holds no current value there. Until spike 3 runs, the Claude Code host list is the one of spec 10.4. |
| G8 | D8, records. M3 writes rows to `connections`, `exchanges` and `drop_counters` through one record sink. An exchange row holds method, host, path, status, sizes, the rule id and the decision. Bodies are not stored in M3; that and the trust labels of amendment A3 belong to M5. |
| G9 | D9, model API schema. One JSON file per endpoint in `apps/Aviary/Resources/rules/`, with a `checkedOn` date. The managing session reads the public API reference and puts the field list in the brief of task 8; a builder does not write it from memory. An unknown top-level field, a server-side tool and a file reference are denied and the answer names the field. No agent-definition switch for server-side tools in v1. |
| G10 | D10, sandbox profiles live in `sandbox/` and are bundled in `Contents/Resources/sandbox`. Helpers start through `sandbox-exec -f`. The tests in `tests/security/sandbox-*.sh` run the real `sandbox-exec` on this Mac (macOS 27.2.1) only; other versions are an open point in `docs/installer-notes.md`. |
| G11 | D11, builds go through the same three helpers in allowlist mode, with no credential. The host list is the base hosts (`ports.ubuntu.com`, `nodejs.org`, `downloads.claude.ai`) plus the hosts of `image.build.network`. A build gets its own CA through `ConfigureBuild.caCertificate`; the clean step removes it. The development relay and its build tag are deleted, so a Release build can build images. |
| G12 | D12, `aviaryd` makes the run CA. The key goes to `av-proxy` in the first control frame on its control descriptor. It is never written to disk, never logged, and `aviaryd` drops it after the send. |
| G13 | D13, the guest and template changes are task 18 of this plan. A changed template changes the image key, so one base rebuild follows (see the approval point). |
| G14 | D14, amendment C9. The daemon gains `setCredential`, `removeCredential` and `listCredentials`. The CLI gains `aviary credential set <slot>`, `list` and `remove`. `set` reads the secret from a terminal prompt with no echo, or from standard input; never from an argument, a file path or the environment. `list` never prints a secret. The Test button waits for the Settings screen (M6). |
| G15 | Framing (spec 14.4). Control and record channels between `aviaryd` and a helper use length-prefixed JSON with a strict schema: unknown field refused, 1 MiB per frame, a rate limit per run. `aviaryd` treats helper output as untrusted data. |
| G16 | Dependencies. No new Go module. `golang.org/x/net` (already in `go.sum`) may become a direct requirement for HTTP/2. A builder that needs another module stops and says so. |
| G17 | Numbers the specification does not give are starting values in named constants, in the manner of ADR 0007. |
| G18 | Reviews. Each wave gets one independent review and one round of fixes. A second pass happens only for a finding marked High or Medium, and it reads only that fix. Real VM scenarios run once per wave; after a fix only the scenario that failed runs again. |
| G19 | Review A (`docs/plans/m3-review-a.md`), one round of fixes. A-1: in open mode a rule that names a schema or a credential and matches the host blocks every request that misses its method, path, port or size. A-2: a rule that names a credential matches `https` only; an `http` request to it is blocked with a reason. A-3: a record host may not carry an IPv6 zone and must be in canonical form. A-4: the Keychain undo runs inside the same database write. A-6: the policy uses the openable ranges and the "plain form only" rule of the address guard, and `Validate` and the wire refuse an `allowPrivate` entry outside those ranges. A-7: the strict decoder stops at the first unknown field. A-8: the host rules of the policy (`CanonicalHost`) are the one set; `tlsmint`, `sniff`, the wire and the Swift slot host check accept nothing the policy refuses. A-9: a slot format is `<prefix>{secret}` with a prefix of at most 32 bytes, the header name is stored in lower case, and a secret on the wire is ASCII 0x20 to 0x7E. A-10: a leaf that ends at the CA's end is kept until it expires. A slot host is an exact name: no wildcard and no IP address, so a secret can only go to a host the person named in full. A-5 (a Keychain item with no row after a crash) is deferred to task 13: the supervisor's start removes items under the service prefix that have no row. The second pass found A-1 to A-4 closed and left one note for task 9: a record host refuses `localhost`, so `av-proxy` records a request blocked for such a name with an empty host and the name's reason in the decision text. |
| G20 | Review B (`docs/plans/m3-review-b1.md`, `m3-review-b2.md`: 0 High, 4 Medium, 15 Low), one round of fixes. Fixed: B1-1 and B1-2 (HTTP/2 and WebSocket buffers come under one named memory budget and grow only as data arrives), B1-3, B1-5, B1-6, B1-7, B1-8, B1-9, B1-10, B2-1 (the checker's parser allocates in proportion to the body, and `av-proxy` holds one named budget for all buffered bodies of a run), B2-2 (the injector asks upstream for no compression, refuses an answer that is compressed anyway on a credential rule, and masks across read and frame boundaries), B2-3, B2-8 (a compressed request body on a schema rule is refused by name), B2-9 (the injector refuses an allow-rule that names a credential). Accepted as they are, because a placeholder is worth nothing outside the injector and the secret only ever goes to the slot's own host: B2-4, B2-5. B1-4: NXDOMAIN stays for a name that is not a valid host name; a valid name always gets a synthetic answer (G4). Deferred: B2-6 (the injector does not repeat the schema check; it would need the rules folder and a second parser in the process that holds secrets) and B2-7 (the CA key as a string in memory) are recorded in `docs/HANDOVER.md` as known limits of v1. The second pass (`docs/plans/m3-review-b-pass2.md`) found B1-2, B2-1 and B2-2 closed, the sandbox profiles no wider than their intent, and B1-1 partly closed: HTTP/2 header lists had no run-wide bound (about 3.2 GiB). Fixed with a cap of 256 HTTP/2 requests in flight (503 when full), 16 streams per connection and a 16 KiB header list; the stated worst case is about 148 MiB, and about 648 MiB under heavy load. That fix had the managing session's checks and no third review. |
| G21 | Amendment C10 replaces G12. `av-proxy` creates the run CA at start and sends the certificate to `aviaryd` in a `ca-certificate` record, the first record on its record channel. The `ca-key` control message is removed from the wire. `aviaryd` never holds the key. This also ends the limit B2-7 for the path between the two processes. The wire for the injector stays as built (`injector-config`, then `start` with the policy); a separate alert kind is not added in v1. |
| G22 | Task 22 on real VMs uses real hosts, not a fake upstream. No shipped helper has a hook that points it at a fake upstream, and none is added: such a hook would be a way around the gateway in the product. The scenario `gateway` (`tests/integration/runner/GatewayScenarios.swift`) boots one bash run in each mode and checks: an allowed request through the run CA, a 403 from Aviary for another path and another host, no answer for an address, another port and a private address, an open mode request to a host with no rule, and the records in the database. Credential injection and the model API check stay covered by the Go tests against the fake upstream (G7) and by task 23. |
| G23 | The agent definition's own rules reach the run. `AgentDefinition` reads `rules`; `AgentRules.builtIn` turns the id `anthropic-messages` into two rules for `api.anthropic.com` port 443, method POST, credential `anthropic`: `anthropic-messages` for `/v1/messages` and `anthropic-count-tokens` for `/v1/messages/count_tokens`, each with the request schema of its id (a schema names one endpoint, so each endpoint has its own rule). Spec is silent on the size of a model request: these rules allow 32 MiB. The rules come first in the plan, `run.network.disable` cannot drop them, and a configuration rule that takes one of their ids is refused with `configInvalid`. So a Claude Code run needs the `anthropic` slot and is refused with the `aviary credential set` message without it. `anthropic-account` has no rule until spike 3 (amendment B13). The runner's bash agent definition leaves out `rules` and `credentials`, so its runs need no credential. |
| G24 | Wave C, review and the first real run. (1) Stream hand-over: on macOS a socket that its sender closes while it still waits in the channel reads end of file at the receiver, and its bytes are lost. The first base build through the build gateway lost requests this way (apt saw 400). `av-proxy` now keeps the sent end until `av-injector` answers with one byte on the channel; a stray answer breaks the channel. (2) Review C-1 (Medium), fixed: a pushed rule never replaces one. `aviaryd`, `av-proxy` and `av-injector` each refuse an id already in use; the daemon refuses before it sends, so nothing is saved to the project file. An Allow made while no run is live is still checked only at the next run's start, which names the id. (3) C-2 accepted for v1: the reader would need a stall of more than 5 seconds, and the case fails closed. (4) C-3: the single-writer rule is noted at the query. (5) C-4: the image builder's profile now denies every port of this Mac; the local network on port 443 stays behind the address guard alone, since a profile cannot name hosts. (6) C-5 is not verified and is in the owner test plan: which keychain holds the item on a signed build. (7) C-6 is a known limit: a project with 16 home files cannot also get the pre-seeded `~/.claude.json`; the run then fails at start with a message. (8) The second pass on the two fixes (`docs/plans/m3-review-c2.md`) found no High or Medium, so there is no third pass (G18). Its Low findings are accepted for v1 and fail closed: the channel's send holds its lock while it writes (C2-1), the list of unanswered streams has no limit of its own (C2-2), and a push does not count the 1024 rules or order two pushes at once (C2-3). C2-4 is fixed in the test. (9) A build VM has no run, so its refused connections left no trace; the daemon now logs up to 256 of them with host, port, status and reason. |
| G25 | Base build and the build CA. The first base build through the gateway failed at the Node.js download: `curl: (60)`, and the proxy recorded "TLS refused by the client". Cause: cloud-init ran the two HTTPS downloads (Node.js, Claude Code) before `aviary-guest` existed, so before the host could send the gateway's CA in `configureBuild`. The apt packages were not affected, since `ports.ubuntu.com` is plain HTTP with signed lists. Ruling: cloud-init installs only the packages and `aviary-guest`. The host then sends `configureBuild` and runs three build steps: `base.node` (the seed's `aviary-install-node`), `agent.install` (the agent's install script with the pinned version) and `agent.verify`. Both install scripts still check a pinned SHA-256 before they install anything. `cleanImage` removes the CA as before. The seed template changed, so the base image key changes and every base is rebuilt. Not chosen: putting the CA in the seed (the helper makes its key and the seed is written before the gateway starts) and an uninspected tunnel for build hosts (a new rule kind in the proxy). |

## 2. Approval point

Covered by the standing go-ahead once this plan is committed:

- One base image rebuild after task 18: about 592 MB of downloads and 13 GB of free disk.
- Real VM boots for the scenarios of task 22.

Not covered, left for the owner: the run with a real Claude credential (task 23).

## 3. Task table

Numbers follow `docs/plans/m3-survey.md` section F, which lists the files each task owns.

| Task | What | Agent | Wave | After |
|---|---|---|---|---|
| 2 | Policy engine, pure Go, property tests | builder-boundary | A | |
| 3 | Address guard with `allowPrivate` | builder-boundary | A | |
| 4 | Wire format for control and records, fuzz targets | builder-boundary | A | |
| 6 | Run CA, leaf minting, TLS termination, stream identification | builder-boundary | A | |
| 12 | Credential store behind a protocol, placeholder minting | builder-boundary | A | |
| A-check | Checks, one review of wave A, fixes, commit | managing session, reviewer | A | 2, 3, 4, 6, 12 |
| 5 | `av-netstack` in full; the development relay is deleted | builder-boundary | B | A-check |
| 7 | HTTP/1.1 and HTTP/2 canonical form, WebSocket, fuzz targets | builder-boundary | B | A-check |
| 8 | Model API checker, schema and rule files | builder-boundary | B | A-check |
| 9 | `av-proxy` command | builder-boundary | B | 7, 8 |
| 10 | `av-injector` command | builder-boundary | B | 9 |
| 11 | Sandbox profiles and their tests | builder-boundary | B | 5, 9, 10 |
| B-check | Checks, one review of wave B, fixes, commit | managing session, reviewer | B | 11 |
| 13 | Gateway supervisor in `aviaryd` | builder-boundary | C | B-check |
| 14 | Record sink | builder-boundary | C | 13 |
| 15 | Run wiring, banner, Stop on helper death | builder-boundary | C | 13 |
| 16, 17 | Allow push and credential methods: one owner for the XPC files, then the CLI | builder-boundary, then builder | C | 13 |
| 18 | Guest and image template changes | builder | C | 15 |
| 19, 20 | Build network policy and image builder sandbox | builder-boundary | C | 13 |
| 21 | Packaging and the release guard | builder | C | 11 |
| 22 | Integration scenarios on real VM boots (G22) | managing session | C | 15, 18, 19 |
| 24 | `make m3-gate`, one review of wave C, fixes, commit | managing session, reviewer | C | 22 |
| 23 | Run with a real credential | owner | after M3 | 24 |

One owner per file. A file a task owns belongs to that task alone until the task is accepted.

## 4. Rules for every task

- Read the rulings above, then the survey rows named in the brief, then the code it names.
- The guest and everything it sends is untrusted. So is every upstream server. A task marked
  `builder-boundary` ships negative tests: malformed input, oversized input, wrong order, and
  the bypass each check exists to stop.
- Go tests run with the race detector. No test uses the real network, the real Keychain, a VM
  or the real home folders.
- A secret never appears in a log line, an error text, a test fixture or a record. Tests use a
  marker value and assert that it is absent from every output.
- Acceptance, from the repository root: `(cd gateway && go vet ./... && go test -race ./...)`
  for Go tasks; `swift build --build-tests` and the package's own test filter for Swift tasks;
  `make lint` for both.

## 5. Done when

- `make m3-gate` passes: Go tests with the race detector, the fuzz targets for 30 seconds
  each, the sandbox tests, the release guard, the Swift suite, the integration self-test.
- The gateway scenario passes on real VMs in both modes (ruling G22: real hosts that need no
  credential; the fake upstream stays in the Go tests).
- Every M3 row of `docs/traceability.md` names its test or says why it is deferred.
- `docs/owner-test-plan.md` lists the hand steps, with task 23 first.
