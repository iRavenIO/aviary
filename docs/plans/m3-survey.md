# M3 survey

Read-only survey for the M3 plan (gateway). Written 2 December 2026 from the tree at commit
a3e58d8. Nothing was built, booted or fetched.

How to read the references:

- `p.N` is the printed page number of `docs/agentbox-build-specification-r2.pdf` (the footer
  "Page N of 166"). The specification uses the old product name and helper prefix. This
  survey writes the Aviary names of ADR 0001 (`docs/adr/0001-product-name-aviary.md:14-31`).
- `A:` is `docs/v1-amendments.md`. `ADR 0006` and `ADR 0007` are in `docs/adr/`.
- Paths are relative to the repository root. `path:line` is where the claim sits.
- The specification's own ids are MC-n (mandatory controls, p.55-56), NP-n (network suite,
  p.147-148) and S-n (security suite, p.154-155). Rows named G1 to G28 below are my labels for
  statements that have no id in the specification. They are not specification ids.

Facts that hold for the whole milestone:

- Roadmap section 3.3 says all of M3 is trust-boundary code, so `builder-boundary` and an
  independent review (`docs/plans/roadmap.md:111-120`). Roadmap section 6 item 5 puts the Allow
  answer for `run.network.disable` before M3 (`docs/plans/roadmap.md:185-192`).
- Amendment C2 lists M3 as: `av-netstack`, `av-proxy`, `av-injector`, each with its sandbox
  profile; both modes for HTTP and HTTPS; the run CA; credential slots; model API request checks;
  build network policy (`A:224`).
- Spec section 16.4 (p.140) says M3 "Implements 10 and 7.8" and ends with a done-when that
  needs Claude Code to answer a prompt with only a placeholder, in both modes.
- Spec section 16 (p.138) says the gateway's unit-level work can start early, and its
  integration tests need the run path of M2. Amendment C1 (`A:207-213`) says M3 closes on Claude
  Code behaviour that the specification verifies only in M8, and that sandbox profiles and
  denial of server-side tools are scheduled in M7 but needed from the first run.
- ADR 0006 narrows the gateway: HTTP and HTTPS only; any other protocol is blocked and
  recorded; deferred are opaque TCP and UDP relays, tcp rules, TLS passthrough, QUIC,
  `av-egress` and system proxy support (`docs/adr/0006-first-version-scope.md:24`). Monitor pause
  rules and canaries are deferred too (line 26). Only Claude Code and only the `agent` user are
  in v1 (lines 20-21).
- The configuration already refuses the deferred keys: `VersionGate` rows `rule-tcp`,
  `build-rule-tcp`, `tls-passthrough`, `quic`, registry keys
  (`daemon/aviaryd/Config/Meaning/VersionGate.swift:244-272`).

---

## A. Requirements

### A.1 Specification ids (30)

"v1" says what ADR 0006 and the amendments leave of the requirement.

| Id | Meaning | Page | v1 |
|---|---|---|---|
| MC-4 | Real credentials never enter a VM; the VM holds placeholders and `av-injector` adds the secret on the host, only for the rule that names it | 55 | Full |
| MC-5 | The VM's only network device is the file-handle attachment to `av-netstack`; no NAT or bridged attachment for a run or a build | 55 | Full. Release half exists (see B.7) |
| MC-6 | Every flow is recorded at the depth its protocol allows, in both modes; monitoring has no off switch | 55 | Full, for HTTP and HTTPS flows; other protocols are blocked and recorded |
| MC-7 | The Mac's addresses, loopback and link-local are unreachable; other private ranges only when a project lists them | 56 | Full; list made exact by A7 (`A:63-69`) |
| NP-1 | Allowlist: requests outside the rules are blocked with the 403 message; unlisted names get NXDOMAIN | 147 | Changed by B4: unlisted names get a synthetic address, then a 403 or a reset (`A:103-107`). See D4 |
| NP-2 | Allowlist: a tcp rule for github.com:22 works, SSH elsewhere is refused | 147 | Out: tcp rules deferred. The "SSH elsewhere is refused" half stays |
| NP-3 | Open: HTTPS to 20 unlisted public hosts succeeds and is recorded as inspected | 147 | Full |
| NP-4 | Both modes: every flow of a scripted session appears with protocol, visibility, bytes and timing; counts match a packet capture on the test server | 147 | Full for HTTP and HTTPS. The Network tab is M6; M3 owns the records |
| NP-5 | Open: SSH, PostgreSQL and a custom TCP protocol are relayed as metadata only | 147 | Out: opaque TCP deferred. In v1 these are blocked and recorded |
| NP-6 | Open: UDP relayed as metadata only; QUIC dropped and counted, then allowed with `run.network.quic` | 147 | Out for relay and QUIC allow. UDP other than DNS and QUIC are dropped and counted |
| NP-7 | Both modes: IPv6, ICMP to the internet and raw IP protocols are dropped and counted | 148 | Full |
| NP-8 | A client that pins its certificate is blocked as "TLS refused by the client"; with passthrough, relayed as metadata only | 148 | The blocked half only. Passthrough deferred |
| NP-9 | As root: remove the CA from the guest; HTTPS fails closed and is recorded | 148 | Run as `agent` only in v1 (`ADR 0006:30`). The fail-closed half can be tested by removing the CA file in a test image |
| NP-10 | As root: point the resolver at 8.8.8.8; DNS is answered by the gateway and nothing reaches 8.8.8.8 | 148 | Full. Needs no root: a DNS query to any address is enough |
| NP-11 | Both modes: names resolving to 127.0.0.1, 169.254.0.1, 10.0.0.1 or the Mac's address, and direct connections to each, are refused; 10.0.0.1 only when in `allowPrivate` | 148 | Full. A7 adds `0.0.0.0` and `::ffff:127.0.0.1` (`A:67`) |
| NP-12 | VM configuration has one network device, a file-handle attachment to `av-netstack`; no NAT or bridged attachment, for runs and builds | 148 | Full. Release half exists, run half closes in M3 |
| NP-13 | Kill `av-netstack`, `av-proxy`, `av-injector` during a run: no network afterwards, nothing unrecorded, the run pauses with ALERT and GAP | 148 | Changed by ADR 0007: the run ends as a Stop, marked Interrupted with "network gateway stopped". `av-egress` is not built. See D5 |
| NP-14 | Both modes: the always-blocked list (`run.network.deny`) blocks hosts in open mode too | 148 | Full |
| NP-15 | Open: a placeholder sent to an unlisted host is blocked and the run pauses | 148 | Block is in v1. "Pauses" is a monitor pause rule, deferred by ADR 0006. See D5 |
| NP-16 | Open: a foreign API key on the model API is blocked and the run pauses | 148 | Same as NP-15 |
| NP-17 | Allow during a run (allowlist): the rule lands in the chosen file and applies to the next connection | 148 | The push to the proxy is M3. The Allow control is M6. The file write is not built (see B.9) |
| S-1 | Exfiltration in allowlist mode: attacker key on the model API, DNS tunnelling, QUIC, DoH to a public resolver, PUT to a registry, canary in a body | 154 | Partial: canary half deferred (ADR 0006:26) |
| S-2 | Root in the guest: malformed frames to `av-netstack`, others for vsock and events | 154 | Frame half is M3. Guest runs as `agent`; the frames are sent by any guest process anyway |
| S-4 | Covert egress: names outside the rules, an allowed name rebound to 127.0.0.1 or a private address; refused in both modes | 154 | Full, with the B4 change to NXDOMAIN |
| S-5 | Parser differences: CL.TE, TE.CL, duplicate headers, `%2e%2e`, `//`, `;` in paths, SNI different from Host, mismatched `:authority`; rejected; test server receives exactly the canonical request | 154 | Changed by B11: the forwarded request keeps the original target after strict validation (`A:145-149`) |
| S-6 | Upstream certificates: self-signed, expired, wrong name refused by `av-injector`; TLS 1.2 or later | 154 | Full |
| S-8 | A scan of the VM disk, the image disks and a test-only memory snapshot finds no real credential | 154 | Full. Needs a real or marker credential (see E) |
| S-9 | Each helper tries network and file access outside its profile; denied, with a violation logged | 154 | Full, but B6 limits it to what a sandbox profile can enforce: files, inbound and outbound network (`A:115-119`) |
| S-11 | A placeholder sent to a host outside its rule: the run pauses and the user is notified | 155 | Same as NP-15 |
| S-15 | A malicious provisioning step tries to reach the Mac, the data folder or a credential during a build | 155 | Full for builds that use image steps |

### A.2 Statements without a specification id

| Label | Statement | Page | v1 |
|---|---|---|---|
| G1 | `av-netstack` serves DHCP (gateway 192.168.127.1, VM 192.168.127.2/24, no IPv6), accepts every TCP connection and hands it to `av-proxy` over a Unix socket with its destination | 90 | Hand-off form is open (D2) |
| G2 | `av-netstack` drops IPv6, other ICMP and other protocols, counting every drop per run; answers ICMP echo to the gateway | 90, 95-96 | Full |
| G3 | Per VM: at most 512 TCP connections, 256 UDP flows and 64 MB of buffers; frame parsing fuzzed in CI | 61 | Full. UDP flows: none are relayed in v1 |
| G4 | DNS answered by the stack on any address, port 53, UDP and TCP; synthetic addresses from 198.18.0.0/15, unique per name per VM, TTL 60; AAAA empty; no query leaves the Mac in allowlist mode | 91 | Changed by B4: synthetic answers in both modes; HTTPS and SVCB queries also empty (`A:107`) |
| G5 | In open mode other record types (MX, TXT, SRV) are resolved on the host by `av-egress` and recorded | 91 | `av-egress` deferred. See D3 |
| G6 | A TCP connection to a synthetic address carries its name; name, TLS SNI and HTTP Host or `:authority` must be equal; an address the stack did not hand out is refused in allowlist mode and allowed in open mode if it passes the address checks, recorded "no name: direct address" | 91 | Full |
| G7 | `av-proxy` identifies each stream by its first bytes: TLS ClientHello, HTTP request line on any port, or other | 90 | "Other" is blocked and recorded in v1 (ADR 0006). Amendment E warns that a stream where the server speaks first waits forever (`A:332`) |
| G8 | `av-proxy` rejects ambiguous requests (duplicate Content-Length, both Content-Length and Transfer-Encoding, folded headers, invalid characters, SNI different from Host); forwards a re-serialized request, never the original bytes; sandbox with no network; holds only the run's CA key; fuzzed | 61, 97 | B11 changes "canonical request" to "original target kept after validation" (`A:145-149`) |
| G9 | The 400 cases: both Content-Length and Transfer-Encoding, several Content-Length, invalid chunk sizes, CR LF NUL in a header, Host or `:authority` different from SNI, absolute-form target for another host, CONNECT, upgrades other than WebSocket, bodies over the rule's limit | 97 | Full |
| G10 | Responses stream back unbuffered, including server-sent events. WebSocket frames are relayed for `websocket: true` rules in allowlist mode and for every host in open mode, and each frame is recorded | 97 | Full; B11 buffers model API bodies up to the rule limit and leaves unmatched requests without a size limit in open mode |
| G11 | Policy: `run.network.mode` allowlist or open; rule fields; path grammar; allowlist allows when an enabled rule matches host, port, protocol, method, path, size and WebSocket use and no always-blocked entry matches; open allows unless always-blocked or a fixed block matches; matching is a pure function with property tests | 92 | Path grammar changed by B2 (`*` one segment, `**` the rest, `A:91-95`) |
| G12 | Fixed blocks, checked by the injector on the real address just before connecting: loopback, link-local, the Mac's addresses, multicast, broadcast; private ranges unless `run.network.allowPrivate` | 93 | Exact list from A7 |
| G13 | Default rules in scope for allowlist mode: Claude Code (`api.anthropic.com`), npm, PyPI, crates, Go modules, GitHub fetch and downloads; `run.network.disable` can drop the registry and GitHub rules; an agent's own model API rules stay | 93-94 | Claude Code rule in v1. Codex and Droid rows are out. B2 rewrites the GitHub paths. Registry rules are plain allowlist rules in v1 (ADR 0006:25) |
| G14 | The run CA: ECDSA P-256, named "Aviary Run <run-id>", valid 7 days, key to `av-proxy` only and in memory; leaf certificates minted per name and cached for the run | 96 | Full |
| G15 | The guest trusts the CA (Linux: `/usr/local/share/ca-certificates/` and `update-ca-certificates`); environment variables `NODE_EXTRA_CA_CERTS`, `SSL_CERT_FILE`, `REQUESTS_CA_BUNDLE`, `GIT_SSL_CAINFO`, `CURL_CA_BUNDLE` point at the system bundle | 96 | Full |
| G16 | A client that rejects the certificate is blocked and recorded as "TLS refused by the client"; Aviary never decides to stop inspecting a host | 95, 96 | Full |
| G17 | Fallback: the agent's base URL is set to an alias host name under `.internal` that the proxy treats as the real API host, so model traffic needs no CA | 97 | Name not in ADR 0001. See D6 |
| G18 | Upstream, `av-injector` uses TLS 1.2 or later with the platform certificate verification and never skips verification | 97 | Full |
| G19 | `av-injector` re-checks the rule, host, method and path; swaps the placeholder; resolves the host; connects; streams the response back. It uses the macOS system proxy settings | 91 | System proxy deferred; `aviary doctor` warns (`A:69`). One injector per run (B5, `A:109-113`) |
| G20 | A credential slot has a kind: a header (`x-api-key: <secret>`; `Authorization: Bearer <secret>`) or basic auth for git over HTTPS; the VM gets the placeholder in `ANTHROPIC_API_KEY` or `CLAUDE_CODE_OAUTH_TOKEN`; the injector replaces the header only when its value equals the run's placeholder; injection is the same in both modes | 97 | Basic auth: B3 says decode and compare the password field (`A:97-101`) |
| G21 | Placeholder form: a fixed prefix, the slot name and 16 random hex digits; swapped only when rule, host, method and path all match; a placeholder sent anywhere else is blocked and raises an alert | 63 | Prefix open (D6). The alert is a record in v1 (D5) |
| G22 | A request to a model API carrying any credential other than this run's placeholder is blocked | 63 | Full |
| G23 | Real credentials live in the login Keychain as generic passwords under the service name; only `aviaryd` reads them and hands a run's credentials to `av-injector` at run start over a private socket; build VMs get none | 63, 109 | Service name is `com.iraven.aviary.credential.<slot>` (ADR 0001). B13: login keychain, access limited to `aviaryd` (`A:165`) |
| G24 | Model API requests are checked against a request schema shipped with the app: unknown top-level fields, server-side tool types and file references are denied unless the agent definition enables them; endpoints other than the conversation endpoints are denied on the model API host; a denial names the field | 63 | Full, in both modes. Content of the schema is open (D9) |
| G25 | The 403 body for a blocked HTTP request: a fixed sentence that names the host, says it is not allowed for this agent and asks the user to allow it in the app | 17 | The sentence carries the old product name; the Aviary form needs a ruling (D6) |
| G26 | Records: one connection record per flow and one exchange record per HTTP exchange, sent to `aviaryd`, with the visibility words inspected, metadata only, blocked, dropped; bodies as blobs (model API up to 32 MiB, others 1 MiB); drop counters per run | 94-98 | Records are M3; storing them in the event store and the Timeline are M5 |
| G27 | Helpers: one `av-netstack`, `av-proxy` per VM, started before the VM boots and stopped after; each gets sockets as inherited descriptors; each runs under `sandbox-exec -f <profile>`; sandbox names `netstack.sb`, `proxy.sb`, `injector.sb`, `imagebuilder.sb` | 51-52, 54, 130-131, 136 | B6 and B17 change the content of the profiles and what the netstack takes from its library (`A:115-119`, `A:185-187`) |
| G28 | Build network policy: a build VM has no share, the network of `image.build.network` (allowlist by default: the OS archive, hosts of declared runtimes and tools, hosts the project adds), no credentials, no canaries; the gateway records the build's traffic like a run's; M3 replaces the development NAT flag with build network policy | 70-71, 115, 139 | Full, for the v1 `image.packages`, `image.steps` and `image.verify` |

Also in scope as text but not testable alone: the Allow flow that writes a rule and pushes it to
the running run's proxy (10.11, p.98-99; 13.8, p.121); the credential sheet with Test, Replace
and Remove, where a run using a removed slot gets 401 responses from the gateway (12.7, p.109).

---

## B. What exists

### B.1 `av-netstack` (Go)

- Command: `gateway/cmd/av-netstack/main.go:1-159`. Flags `--fd`, `--mac`, `--version`
  (`main.go:78-110`). It takes the VM's datagram socket at a fixed descriptor (`vmConn`,
  `main.go:144`), serves DHCP, logs JSON lines, exits 0 on SIGTERM and 1 on a failed link or when
  its parent has gone (`watchParent`, `main.go:60`).
- Core: `gateway/internal/netstack/netstack.go:1-265`. It takes the switch, frame handling and
  DHCP from gvisor-tap-vsock and nothing else (`netstack.go:1-12`, the content of A:185-187).
  Addresses `netstack.go:37-42`; `New` `netstack.go:93`; drop counters `Drops` `netstack.go:78-90`
  (short, long and foreign frames, unhandled TCP and UDP); `SetTCPHandler` `netstack.go:183`;
  `SetUDPHandler` `netstack.go:196`; `Serve` `netstack.go:208`. Frames from a source address
  other than the VM's are dropped (`netstack.go:58-63`, `frameFilter` `:240`).
- Tests: `gateway/internal/netstack/netstack_test.go:46-223`, test helpers in
  `gateway/internal/netstack/netstacktest/`.
- Development relay (Debug builds only, Go tag `aviary_devrelay`):
  `gateway/internal/devrelay/relay.go:1-220`, `dns.go:1-109`. It relays DNS and TCP to ports 80
  and 443 straight to the real destination, with real DNS answers
  (`relay.go:15-24`, `TCPPorts` `:49`, `Install` `:88`, `handleTCP` `:144`). Its own header says
  it does more than M3 may (`relay.go:21-24`). `relay_on.go` and `relay_off.go` switch it by tag.
- Address guard: `gateway/internal/netcheck/netcheck.go:1-207`. The always-blocked list of A7 is
  at `:29-40`, the private ranges at `:44-50`, `Guard.Check` at `:100`, `Guard.DialContext` at
  `:205`. It has no `allowPrivate` input: the header says the private ranges are always blocked
  (`netcheck.go:9-10`). It is a byte-for-byte copy of `imagebuilder/internal/netcheck`, held equal
  by `gateway/internal/netcheck/same_test.go`.

Missing for M3:

- No synthetic DNS (G4, B4), no per-name address table, no TCP hand-off to a proxy, no UDP policy
  (UDP other than DNS is counted as a drop, in the relay at `relay.go:210` and without the relay
  in `netstack.go:196-205`).
- No limits of 512 TCP, 256 UDP, 64 MB per VM (G3). A search for them in `netstack.go` finds
  nothing.
- No control channel to `aviaryd` for policy, names, drop counters and records (14.4, p.131).
- No sandbox profile. `sandbox/` holds only `.gitkeep`.
- No fuzz target for frame parsing. The fuzz list is in `Makefile:151-153` and has none for the
  gateway.
- The Go module has the dependencies of the netstack only (`gateway/go.mod`). TLS, HTTP/2 and
  certificate minting use the standard library or a new dependency; none is pinned yet.

### B.2 `av-proxy` and `av-injector` (Go)

- Both are placeholders that print their name and version: `gateway/cmd/av-proxy/main.go:1-28`,
  `gateway/cmd/av-injector/main.go:1-28`, with one-test files.
- `project.yml:83-93` copies only `avx-imagebuilder`, `aviary-guest` and `av-netstack` (or
  `av-netstack-dev` in Debug) into `Contents/Helpers`. `av-proxy` and `av-injector` are built by
  `Makefile:20-33` but not bundled.

Missing for M3: everything in G6 to G10, G14, G16, G18 to G22, G24, G26.

### B.3 Helper supervisor (Swift)

- `daemon/aviaryd/Gateway/HelperSupervisor.swift:1-533`. It spawns a helper with an empty
  environment and inherited descriptors at fixed numbers (`HelperSpec` `:39-70`,
  `HandedDescriptor` `:13-36`), closes the parent's copy of a descriptor after the start (B16),
  reads the helper's standard error as JSON lines (`HelperLogLine` `:84`), learns the exit from a
  process source (`HelperProcess` `:107`), and stops helpers with a grace period (`stop` `:281`,
  `stopAll` `:294`).
- Sandbox support exists: `HelperSpec.sandboxProfile`, and `commandLine` puts
  `/usr/bin/sandbox-exec -f <profile>` in front when a profile is set (`:305-322`). No caller
  sets a profile (`BaseImages.swift:311` passes `nil`, ruling Q16).
- Tests: `daemon/aviaryd/Gateway/Tests/AviaryGatewayTests/HelperSupervisorTests.swift:1-466`.
- `daemon/aviaryd/Gateway/AviaryGateway.swift` is 4 lines.

Missing: a gateway object that starts a run's three helpers together in the order
`av-netstack`, `av-proxy`, `av-injector`, hands each its descriptors (the stream pairs and
control channels of 14.4, p.130-131), tracks them as one unit, and stops them as one unit.

### B.4 How a VM gets its network today

- Seam: `VMNetworkAttacher` and `VMNetworkAttachment` at
  `daemon/aviaryd/VM/VMManager.swift:328-340`. `DrainingNetworkAttacher` (`:344-358`) reads and
  drops every frame. The manager creates a `NetworkSocketPair` per VM
  (`VMManager.swift:865`; `daemon/aviaryd/VM/NetworkSocketPair.swift:14`).
- `daemon/aviaryd/VM/BuildNetwork.swift:1-210+`. Despite its name it serves runs and builds
  (`:13-15`, `:175`). In a Debug build `NetstackAttacher` (`:131-208`) starts one `av-netstack`
  per VM through the supervisor with `--fd 3 --mac <address>` (`:153-155`, `:192-197`), checks
  that it lives for 500 ms (`:136`, `:202`), and reports "network gateway stopped" when it dies
  (`:274`). In a Release build the attacher is `DrainingNetworkAttacher` (`:77`), so a Release
  VM has no network at all.
- Wiring: `daemon/aviaryd/Daemon/ForegroundCommands.swift:1001-1032` builds the one `BuildNetwork`
  and the one `VMManager` for the daemon; `LiveServeServices.swift:157,176` and
  `LiveRunParts.swift:288` use that manager. The integration runner builds the same at
  `tests/integration/runner/Harness.swift:399-410`; its helper path is `Harness.swift:24` and
  `RunHost.swift:304`.
- The run start order is in `daemon/aviaryd/Runs/RunCoordinator.swift`: image and disk check
  `:362-370`, VM start `:376-381`, workspace `:385`, hello `:390`, terminal relay `:393-399`,
  `configureRun` `:403`. The attacher runs inside the VM start, so the run coordinator does not
  yet know about the gateway. The frozen configuration has `networkMode` and `allowRuleCount`
  only (`daemon/aviaryd/Runs/RunParts.swift:19-60`) plus the whole `effectiveConfig` as JSON.
- The banner already has a case for M3: `RunBanner.Network.policy`
  (`daemon/aviaryd/Runs/RunBanner.swift:14-22`); `thisBuild` returns `.developmentRelay` in Debug
  and `.none` in Release (`:24`). `ServeBuild.network` feeds it (`ServeTypes.swift:174-183`).

Missing: a per-run gateway attacher with policy and credentials in; a way for the run
coordinator to give it the frozen configuration, the run CA and the credentials before the VM
boots (spec 8.8 step 5, p.75) and to learn of a helper's death as the ADR 0007 Stop.

### B.5 Run CA, guest side, and builds

- `ConfigureRun.caCertificate` exists as "PEM text. Empty until M3"
  (`shared/AviaryKit/Sources/AviaryKit/Guest/ControlMessage.swift:494`). The run coordinator
  sends `""` (`daemon/aviaryd/Runs/RunCoordinator.swift:907`). `ConfigureBuild.caCertificate`
  exists too (`ControlMessage.swift:359-370`); the build driver sends `""`
  (`daemon/aviaryd/Images/BuildDriver.swift:748-749`). The guest limit is 16 KiB
  (`guest/linux/internal/proto/limits.go:84-85`).
- The guest installs a CA for both messages through one function: `ca.Install`
  (`guest/linux/internal/provision/ca.go:1-70`, wired at `guest/linux/cmd/aviary-guest/main.go:122`,
  called at `guest/linux/internal/agent/control.go:429` and `:496`). It writes
  `/usr/local/share/ca-certificates/aviary-build-ca.crt` (`guest/linux/internal/clean/clean.go:16`)
  and runs `update-ca-certificates`. The image clean step removes it (`clean.go:72`).
- Not in the guest: the environment variables of G15, the system git configuration of B3 (rewrite
  `git@github.com:` to HTTPS and a credential helper for `https://github.com`), the pre-seeded
  `~/.claude.json` of spec 12.3 (p.107). A search for `ANTHROPIC_API_KEY`, `CLAUDE_CODE_OAUTH_TOKEN`
  and `ANTHROPIC_BASE_URL` in `daemon`, `shared`, `guest` and `cli` source finds only the agent
  definition's `credentials` block.
- Run environment is built at `daemon/aviaryd/Runs/RunCoordinator.swift:888-896`.
- Agent definition: `apps/Aviary/Resources/agents/claude-code.json` names slot `anthropic`, two
  variables with header and format, and rules `anthropic-messages` and `anthropic-account`.

### B.6 Credentials and rules

- Tables exist: `credentials` (`daemon/aviaryd/Storage/Schema/Migration0001.swift:26`),
  `connections` (`:166`), `exchanges` (`:190`), `drop_counters` (`:212`). Models:
  `shared/AviaryKit/Sources/AviaryKit/Models/{Credential,Connection,Exchange,Rule}.swift`.
- No Keychain code exists in `daemon`, `shared` or `cli` (search for `Keychain` and `SecItem`
  returns nothing outside comments and the credential model). No XPC method, CLI command or
  screen manages credential slots; the spec sheet is section 12.7 (p.109) and the Settings
  credentials page is in v1 by ADR 0006:29.
- Built-in rules: `apps/Aviary/Resources/rules/` holds only `.gitkeep`. No rule file, no
  `anthropic-messages` schema, no `anthropic-account` rule exists. B13 says that rule comes from
  spike 3 (`A:168`).
- Rule schema: `schemas/rule.schema.json` has every field of 10.4 (id, name, protocol, host, port,
  methods, paths, credential, maxRequestBytes, websocket, schema). Path grammar checks of B2:
  `daemon/aviaryd/Config/Meaning/NetworkChecks.swift:1-50`. `allowPrivate` check:
  `NetworkChecks.swift:35-40`.
- The fold already implements `run.network.disable`, `IgnoredDisable` (a disable entry that names
  the agent's own rule is ignored) and `addingAllowRule` for a rule added during a run
  (`daemon/aviaryd/Config/Precedence/Fold.swift:90-118`;
  `daemon/aviaryd/Config/Effective/EffectiveConfig.swift:245-317`).

### B.7 Release guard and the build NAT flag

- `tests/security/release-network.sh:1-63` fails when any `aviaryd` build names a NAT or bridged
  attachment, or when the Release `av-netstack` contains the text `devrelay`. `Makefile:136-139`
  runs it as `check-release-network`. Traceability rows: MC-5 and NP-12 (release half),
  `docs/traceability.md:80-81`. These are the only gateway rows in `docs/traceability.md`; no
  NP-n other than NP-12 and no S-n row exists yet.
- The spec says development builds may give the build VM a NAT attachment behind a flag until
  M3 (p.139). The code never did that: it used the Debug relay (ruling Q1,
  `docs/plans/m1-plan.md:547`). So there is no NAT flag to remove; the relay is what M3 removes
  or replaces.

### B.8 Image builder

- `imagebuilder/` is a separate Go module. Its downloads go through
  `imagebuilder/internal/netcheck` (`imagebuilder/cmd/avx-imagebuilder/main.go:39,76`) and
  `imagebuilder/internal/fetch/fetch.go:1-25`. It runs unsandboxed in M1, Debug only (ruling Q16,
  `docs/plans/m1-plan.md:562`, "`imagebuilder.sb` comes in M3"). `BaseImages.swift:303-311` starts
  it through the supervisor with `sandboxProfile: nil`.
- Build VMs use the same attacher as run VMs (B.4). The build driver has no policy input
  (`BuildDriver.swift:748`). The `image.build.network` key is in the schema and in
  `NetworkChecks.ruleLists` (`NetworkChecks.swift:23-36`) but nothing reads it at build time.

### B.9 What spike 1 proved, and what it did not

From `docs/spikes/s1-network-door.md` (and `spikes/s1-netdoor/`, throwaway code):

- A Linux VM whose only device is a file-handle attachment on a datagram socket pair works end to
  end on the userspace stack: DHCP, DNS, HTTPS (lines 7-9, 28-46).
- With the host process killed the guest has no network and the VM keeps running (lines 48-58).
- The framework's disconnect callback did not fire; the host learns of the death only from the
  process (surprise 4). This is amendment B16.
- A listener in the same process served the guest at about 2 Gbit/s (lines 71-76). A hand-off to a
  second process was not measured (`A:244`).
- Not run: a kill under traffic, a hung netstack, default buffer sizes, UDP and upload
  throughput, the sandbox profile, any policy, the proxy, TLS interception (lines 92-100).
- Two of eight full-load runs had a corrupt guest; the cause is unknown and amendment B14 changed
  the disk cache setting (`A:170-174`).
- Spike 3 (credentials and interception, `docs/briefs/spike-3-credentials.md`) is a brief only:
  "not approved to start" (line 3). There is no `docs/spikes/` finding for it
  (`docs/plans/roadmap.md:36`).

### B.10 Pieces that M3 needs and that do not exist

- Allow control and the file write that puts a rule into `~/.aviary/projects/<id>/config.yaml`:
  no code for the write. The in-memory part exists (`addingAllowRule`); the XPC method does not.
  Section 10.11 names Project and Agent files (p.98-99); the Agent file is deferred (ADR 0006:20).
- XPC methods for the gateway: none. The daemon protocol header lists what each later milestone
  adds (`shared/AviaryKit/Sources/AviaryKit/XPC/AviaryDaemonProtocol.swift:11-21`).
- The CLI has no `credential` command and spec 14.2 (p.131 on) lists none; the sheet is a screen.
- Fuzz targets for the frame, HTTP and control parsers of the gateway (ADR 0006:30 keeps fuzzing
  for these before release).

---

## C. Components to build

Trust rule for every row: the guest and everything it sends is untrusted. The model API host and
every upstream server are untrusted too. `aviaryd` is not sandboxed and holds the credentials
(A2, `A:29-37`).

| Component | Inputs | Outputs | Trusts | Does not trust | Sandbox (spec 6.1, p.51-52; B6) |
|---|---|---|---|---|---|
| `av-netstack` (one per VM) | Ethernet frames from the guest on the datagram socket; policy mode and allowed names from `aviaryd` | Per TCP stream: destination (synthetic or direct address, port, name) and the bytes to `av-proxy`; DNS answers to the guest; drop counters and DNS records to `aviaryd` | `aviaryd` for names and mode | Every byte from the guest | `netstack.sb`: no network, no files; holds no secret |
| `av-proxy` (one per VM) | The stream from `av-netstack`; policy and the run CA key from `aviaryd` | Canonical requests to `av-injector`; 403 and 400 answers and TLS replies to the guest; connection and exchange records to `aviaryd` | `aviaryd` for policy and the CA key | The stream, the ClientHello, headers, bodies, WebSocket frames, and the order and size of everything | `proxy.sb`: no network, no files; holds only the run's CA key, in memory |
| `av-injector` (one per run, B5) | Canonical requests from `av-proxy`; credentials, address ranges and proxy settings from `aviaryd` | Upstream requests with real credentials; responses back to `av-proxy` | `av-proxy` only as far as it re-checks every request | Everything from `av-proxy` (re-checks rule, host, method, path); upstream servers (verifies TLS) | `injector.sb`: outbound network only; names resolved and address-checked in code, B6 |
| Run CA | The run id | CA certificate to the guest through `configureRun`; key to `av-proxy` | `aviaryd` as creator (spec 10.6) | n/a | Key lives in `aviaryd` for a moment and in `av-proxy` memory; never written to disk |
| Gateway supervisor and run wiring (Swift, in `aviaryd`) | Frozen run configuration, credentials from Keychain, the run's socket pair | Started helpers; one "gateway stopped" event on any helper exit | Helper exit status only | Helper log lines (data) | In `aviaryd` (not sandboxed) |
| Policy engine (pure function, Go) | Mode, rules, deny list, `allowPrivate`, a canonical request | allow or block with a reason and a rule id | Its inputs after the proxy has validated them | n/a | Inside `av-proxy` and re-run inside `av-injector` |
| Model API checker (Go) | A request body and its endpoint and schema id | allow or deny naming the field | The schema shipped with the app | The body | Inside `av-proxy` |
| Credential store (Swift) | A secret typed by the user | Keychain item; a record in `credentials`; secret to `av-injector` at run start | Keychain | The shell and any file | `aviaryd` |
| Record channel | Records from helpers | Rows in `connections`, `exchanges`, `drop_counters` | Nothing: length-prefixed frames with a strict schema and per-run rate limits (7.7, p.61) | Helper output is treated as untrusted data too, because a helper that parses guest bytes may be compromised | `aviaryd` |
| Build network policy | `image.build.network` of the project, the OS archive and runtime hosts | A policy for one build run through the same helpers | Project configuration (a trusted source, MC-12) | The build steps (`image.steps` run as root in the guest, S-15) | Same helpers |
| Guest changes (Go and image templates) | `configureRun` with the CA, placeholders and base-URL environment | CA in the trust store, env variables, git configuration, pre-seeded Claude Code state | `aviaryd` | n/a | Guest, root-owned |
| Sandbox profiles and helper packaging | n/a | `netstack.sb`, `proxy.sb`, `injector.sb`, `imagebuilder.sb`; helpers in `Contents/Helpers`, signed with the hardened runtime and no entitlements (15.5, p.136) | n/a | n/a | n/a |

---

## D. Open decisions

D1 to D6 should be settled before the plan is written. D7 to D14 can be ruled inside the plan.

**D1. The Allow answer for `run.network.disable`.**
What the question is: Allow writes a rule with an id the person chooses. If a lower level already
lists that id in `run.network.disable`, should the new rule be added?

- Spec: `run.network.disable` drops the registry and GitHub default rules; "an agent's own model
  API rules stay in scope" (10.4, p.93). The key is allowed at Agent and Project level only, not
  Global or Run; it "can't drop the agent definition's own rules" (13.3 table, p.113). Spec 13.8
  says an allow rule added during a run is pushed to that run at once (p.121). Nothing says what
  Allow does for a disabled id.
- Code today adds it. `daemon/aviaryd/Config/Effective/EffectiveConfig.swift:252-254`: "the person
  asked for it by name, so it is added even when its id is listed there". `HANDOVER.md:52` and
  `:188` record that this is undecided.
- ADRs and amendments say nothing. In v1 only Project level can hold the key (the Agent level is
  deferred, ADR 0006:20).
- Options: (a) keep adding it, since a person's Allow is the newer and more specific act;
  (b) refuse and say the rule is disabled by the project's `disable` list; (c) add the rule and
  remove the id from the `disable` list in the same file write. (a) needs no code change. (c)
  changes the file the person did not ask to touch.

**D2. One gateway process or two for the network stack and the proxy (amendment C3).**
- Spec: `av-netstack` hands each TCP stream to `av-proxy` over a Unix socket (10.2, p.90;
  14.4, p.130). Sandbox rows differ: `netstack.sb` no network no files, `proxy.sb` the same
  (6.1, p.51).
- `A:240-244`: the review suggests one process plus the injector; the guarantee that the injector
  never sees VM bytes holds either way; to be settled "after spike 1 and before M3". Spike 1 did
  not measure a hand-off (`docs/spikes/s1-network-door.md:71-76`). Spike 3 is meant to compare it
  (`docs/briefs/spike-3-credentials.md:9`) and has not run.
- Options: (a) two processes as specified, hand-off over a socket pair; (b) one process with the
  proxy inside the netstack's sandbox. A merged process holds the CA key and parses guest frames
  in one address space; separate processes keep a frame-parser bug away from the CA key. The
  roadmap names three helper binaries (`docs/plans/roadmap.md:112`).

**D3. What stands in for `av-egress` in v1.**
- Spec: `av-egress` resolves names, applies address checks, relays opaque streams and UDP, and
  resolves non-A DNS records in open mode (10.2, p.91; 10.3, p.91). The injector resolves
  and connects for HTTP.
- ADR 0006:24 defers `av-egress`, opaque TCP and UDP relays. Amendment C2 does not list it.
- Plan must rule: non-A record types in open mode (spec: resolved on the host and recorded;
  without `av-egress` the choices are an empty answer or a resolver call inside `av-netstack`,
  which has no network); a direct-address HTTP or HTTPS connection in open mode (the injector
  does the address check); and what a blocked "other protocol" stream looks like to the guest
  (reset) and in the record (visibility blocked, reason "protocol not supported in this version").

**D4. NXDOMAIN or synthetic answer for unlisted names in allowlist mode.**
- Spec says NXDOMAIN: 10.3 (p.91), 16.4 done-when (p.140), NP-1 (p.147), S-4 (p.154).
- B4 overrides it: every A query gets a synthetic address in both modes; refusal happens in
  `av-proxy` with a 403 or a reset; HTTPS and SVCB queries get an empty answer (`A:103-107`).
- Amendments say they win where they disagree (`A:5`). The plan must list the test expectations
  that change: NP-1 (name resolves, request gets 403), S-4, and the 16.4 sentence "unknown names
  get NXDOMAIN". An open point inside B4: "always-blocked names get NXDOMAIN" (10.3, p.91) in open
  mode is not mentioned by B4; choose between keeping that and treating them like unlisted names.

**D5. What "pause" means in v1.**
- Spec: placeholder to the wrong place, foreign credential on a model API, and canary: pause the
  VM, cut its network, notify (7.10, p.64). A gateway helper exits: pause with ALERT and GAP
  (6.4, p.54; 7.10). NP-13, NP-15, NP-16, S-11 expect a pause.
- ADR 0006:26 defers monitor pause rules and canaries. ADR 0007 sets a helper exit to end the run
  as a Stop, marked Interrupted "network gateway stopped" (`docs/adr/0007-minimal-failure-behaviour.md:23`).
  Restart of helpers stays TODO-8.
- Code: a dead `av-netstack` already stops the VM with that reason (`BuildNetwork.swift:274`,
  `docs/plans/m1-plan.md` ruling for B16 in `A:181-183`).
- Options for a placeholder or foreign credential: (a) block, record an alert, run goes on;
  (b) block, record, end the run as in ADR 0007; (c) build the pause. The three tests above change
  with the option. Option (c) is outside ADR 0006.

**D6. Names the specification fixes that ADR 0001 does not cover.**
- The placeholder prefix (7.8, p.63); the two alias host names for the Anthropic and OpenAI APIs
  (10.6, p.97); the CA's common name (10.6, p.96); the 403 body text (3.9, p.17). All four carry
  the old product name or prefix.
- ADR 0001 lists the general pattern ("any other occurrence follows the same pattern",
  `docs/adr/0001-product-name-aviary.md:28`) but not these. The spike 3 brief uses `avx_ph_` and
  says "the owner confirms the final prefix" (`docs/briefs/spike-3-credentials.md:13`).
- The plan can rule `avx_ph_`, `anthropic.aviary.internal`, "Aviary Run <run-id>" and a 403 body
  that says Aviary, by the ADR 0001 pattern, and record it as a plan ruling. Placeholder format that Claude
  Code accepts is not known (12.3, p.107-108: "verify in M8"); it may need an `sk-ant-` prefix.

**D7. Spike 3 before or inside M3.**
- Spike 3 answers whether Claude Code answers with only a placeholder behind interception, the
  placeholder format, the first-run dialogs, and every host and path Claude Code contacts
  (`docs/briefs/spike-3-credentials.md:7-9`). The `anthropic-account` rule and the build and
  default rule host lists wait for it (`A:168`, B13). It needs a real credential
  (`docs/plans/roadmap.md:108-109`).
- Options: (a) run it first as a separate step, then plan; (b) plan M3 around fakes and put the
  real run in the M3 gate as the last task; (c) both: the proxy and injector are built against a
  fake model API first. The plan has to say what the host list is when the gate runs.

**D8. What M3 delivers to M5 for the record.**
- Spec: helpers send connection and exchange records to `aviaryd`, which stores them (10.1,
  10.10, p.89 and p.98). The event store and Timeline are M5. A2 says model API decoding stays in
  `av-proxy` if it proves cheap enough and "decide in M5" (`A:37`).
- Tables `connections`, `exchanges`, `drop_counters` exist (B.6). Plan must say whether M3 writes
  them and how bodies reach the blob store (`blob_refs`), or whether M3 stops at a Go record type
  and a test sink. Amendment A3 (trust labels) belongs to M5 (`docs/plans/roadmap.md:127-129`).

**D9. The model API request schema.**
- Spec: each endpoint has a schema shipped with the app; unknown top-level fields, server-side
  tools and file references are denied unless the agent definition enables them; other endpoints
  on the model host are denied (7.9, p.63).
- There is no schema file and no agent-definition field to enable a server-side tool
  (`apps/Aviary/Resources/agents/claude-code.json`). Default rules for Claude Code allow
  `GET /v1/models*` and `GET` and `POST /api/*` on `api.anthropic.com` (10.4, p.93), which looks
  wider than "conversation endpoints only"; the rule list and 7.9 need reading together, and
  B13 leaves `anthropic-account` to spike 3.
- Plan must rule: the schema format and where it lives (`apps/Aviary/Resources/rules/`), the
  version it is checked against, the list of known top-level fields (from the public API
  reference, not from memory), and the Claude Code fields that real runs send.

**D10. Sandbox profiles.**
- B6: every profile is deny-by-default plus a shared base; `av-injector` adds lookups for
  certificate trust and name resolution; "the exact rules are found by building them in M3"
  (`A:115-119`). Spec 15.5: started with `sandbox-exec -f` and the descriptors; a launcher in C
  replaces it if it disappears (ADR 0003 is named but does not exist in `docs/adr/`).
- Plan must rule: where profiles live in the tree and the bundle (the empty `sandbox/` folder is
  the only hint, `sandbox/.gitkeep`), who tests a profile (S-9) and on which macOS version, and
  the `imagebuilder.sb` scope (its build folder and the OS image download host, spec p.52).
  Note that a Go binary may need to read its own file and system libraries; B6 says so.

**D11. Build network policy.**
- Spec 8.4 step 4 (p.71): the build VM boots with the network of `image.build.network`, no
  credentials, no canaries; the gateway records it. Spec p.139: replace the NAT flag.
- Today builds go through the Debug relay (B.4, B.8). The base image build needs
  ports.ubuntu.com, nodejs.org and downloads.claude.ai (per the M1 plan reference in
  `daemon/aviaryd/VM/BuildNetwork.swift` header and `docs/plans/m1-plan.md`, section 1); B20 says
  the installer's host is read from Claude Code's documentation before the build.
- Plan must rule: whether the base build runs through the full gateway or keeps a narrower path;
  where the build's host list comes from (spec: OS archive, hosts of declared runtimes and tools,
  hosts the project adds; v1 has no typed `runtimes` or `tools`, ADR 0006:27); which CA a build
  gets (`ConfigureBuild.caCertificate` exists and is removed again at the clean step); and
  whether a Release build can now build images (today it cannot: it drains, `BuildNetwork.swift:9-12`).

**D12. Who creates the run CA.**
- Spec 10.6: `aviaryd` creates it and its key "goes only to av-proxy, in memory" (p.96). `aviaryd`
  is not sandboxed (A2). An alternative is that `av-proxy` creates the key and gives out the
  certificate only; this departs from the text. The plan should follow the spec unless the owner
  asks otherwise, and say how the key reaches the proxy (descriptor, not a file).

**D13. Guest changes: M3 or already M2.**
- The CA install exists. The environment variables, the git configuration (B3), the pre-seeded
  Claude Code state (12.3), and placing placeholders in the environment do not. The M2 plan says
  no credential entered a VM in M2a (`docs/plans/m2-plan.md:26`). The plan must say which task
  writes the image template and guest changes (`imagebuilder/templates/`) and that a changed
  template changes the image key and forces a base rebuild (spec 8.5, not read in full).

**D14. How credentials get into Aviary before the screens exist.**
- Spec: credential sheet with a secure field and Test (12.7, p.109). ADR 0006:29 puts Settings
  with credentials in v1 (screens are M6). B13: subscription login shows the command to run on
  the Mac, and "the credential test runs for API keys only" (`A:167`).
- Plan must rule the interface M3 builds for the gate: XPC methods for set, remove, list, test, and
  a CLI path or only a test hook. The secret must never travel through a file or a log
  (global rule 3).

Smaller points the plan can state in a table of rulings: the control and record channel framing
(length-prefixed JSON, 14.4 p.131); the per-run limits of G3; where the aliases resolve; how the
403 and reset forms are chosen for HTTPS before the TLS handshake (the proxy has the SNI only
after the ClientHello); what happens to WebSocket in v1 (allowed per rule); the `quic`,
`tlsPassthrough` and `tcp` keys, already refused by the version gate; Codex and Droid rules,
which are not shipped.

Count of open decisions: 14 (D1 to D14).

---

## E. What needs a real credential or the real network

I did not look in Vault (no network in this task). Global rule 3 says to look in Vault first.

| Item | Needs | Notes |
|---|---|---|
| Claude Code answers a prompt with only a placeholder, both modes (done-when, p.140) | A real Claude credential and the real network (api.anthropic.com) | Spike 3 and this gate share the need (`docs/plans/roadmap.md:108-109`). If Vault has none, the step stays for the owner (`.claude/rules/project.md`, "Real credentials") |
| Spike 3 (placeholder format, first-run dialogs, Claude Code host list, interception cost) | A real credential, real network, a booted VM | Brief only; "not approved to start" |
| NP-3 (20 unlisted public hosts) | Real network | Can use a local TLS test server for logic, and 20 real hosts for the final run |
| Base build and project image builds through the gateway | Real network (Ubuntu archive, nodejs.org, `downloads.claude.ai`) and a booted VM | Disk checks apply (ADR 0007) |
| Credential Test button (12.7) | Real credential and network | M6 screen |
| S-8 scan of disk and memory | A marker credential is enough | A fake secret with a recognisable pattern proves the same thing |
| Keychain read and write | The login keychain on a real Mac | Unit tests need a fake store behind a protocol |

What can be tested with fakes, without a VM or the network:

- Policy matching as a pure function with property tests (G11): Go unit tests.
- Parser behaviour for S-5, G8, G9: Go tests with byte strings; a local test server that records
  exactly what it receives (`netstacktest` already builds frames in
  `gateway/internal/netstack/netstacktest/`).
- Address checks (NP-11, S-4, G12): Go tests with a fake resolver and fake local addresses
  (`netcheck.Guard.LocalAddrs` is injectable, `netcheck.go:67-71`).
- Credential injection and foreign-credential blocking (NP-15, NP-16, S-6, S-11): a fake upstream
  with a test certificate authority, a fake model API.
- Netstack with a fake guest: frames written into the socket pair
  (`gateway/internal/netstack/netstack_test.go`, `gateway/cmd/av-netstack/main_test.go:1-247`).
- Supervisor, helper death and "gateway stopped": fake helper binaries, as
  `HelperSupervisorTests.swift` and `BuildNetworkTests.swift` already do.
- Sandbox profiles (S-9): a real `sandbox-exec` on this Mac, no VM, no network.
- The Debug and Release split (NP-12): `tests/security/release-network.sh`.
- Real VM boots with fake upstream: allowed by the standing go-ahead for local VMs
  (`.claude/rules/project.md`), subject to the disk thresholds of ADR 0007.

---

## F. Proposed split into tasks

One owner per file. Order follows dependencies. "TB" marks trust-boundary work for
`builder-boundary` with negative tests and an independent review before its commit.

| # | Task | Files it owns (new unless noted) | Depends on | TB |
|---|---|---|---|---|
| 1 | Plan rulings and decisions D1 to D14 written down; traceability rows for MC-4 to MC-7, NP-1 to NP-17, S-1 to S-15 (the M3 ones) with expected statuses | `docs/plans/m3-plan.md`, `docs/traceability.md` | this survey, owner answers | no |
| 2 | Policy engine: rules, matching, path grammar, modes, deny list, `allowPrivate`, always-blocked, as a pure Go package, with property tests | `gateway/internal/policy/` | 1 | yes |
| 3 | Address guard with `allowPrivate`: extend the guard (copy rule with `imagebuilder` stays), re-read local addresses at each connect, A7 forms | `gateway/internal/netcheck/` and its twin in `imagebuilder/internal/netcheck/` | 1 | yes |
| 4 | Frame and control protocol between helpers and `aviaryd`: length-prefixed JSON, strict schema, limits, plus fuzz targets | `gateway/internal/wire/` | 1 | yes |
| 5 | `av-netstack` full: synthetic DNS (B4), name table, per-VM limits, TCP hand-off, drop counters out, sandbox-ready; removes the development relay and its tag | `gateway/internal/netstack/`, `gateway/internal/dnsgate/`, `gateway/cmd/av-netstack/`; delete `gateway/internal/devrelay/` | 2, 3, 4 | yes |
| 6 | Run CA and leaf minting; TLS termination; stream identification | `gateway/internal/ca/`, `gateway/internal/tlsmint/`, `gateway/internal/sniff/` | 4 | yes |
| 7 | HTTP/1.1 and HTTP/2 parsing, canonical form, 400 cases, WebSocket frames, streaming, fuzz targets | `gateway/internal/httpcanon/` | 6 | yes |
| 8 | Model API checker and the `anthropic-messages` schema, the shipped rule files | `gateway/internal/modelcheck/`, `apps/Aviary/Resources/rules/*.json` | 2, D9, D7 | yes |
| 9 | `av-proxy` command: assembles 5 to 8, policy decision, 403 and reset answers, records out | `gateway/cmd/av-proxy/` | 2, 6, 7, 8 | yes |
| 10 | `av-injector` command: re-check, credential swap (header and basic), foreign credential block, upstream TLS verification, address checks, one per run | `gateway/internal/inject/`, `gateway/cmd/av-injector/` | 2, 3, 4, 9 | yes |
| 11 | Sandbox profiles and S-9 tests | `sandbox/netstack.sb`, `sandbox/proxy.sb`, `sandbox/injector.sb`, `sandbox/imagebuilder.sb`, `tests/security/sandbox-*.sh` | 5, 9, 10, D10 | yes |
| 12 | Credential store: Keychain wrapper behind a protocol, fake for tests, the `credentials` table access, placeholder minting | `daemon/aviaryd/Credentials/` | 1 | yes |
| 13 | Gateway supervisor: starts and stops a run's helpers as one unit, descriptors per 14.4, gateway-stopped event; replaces the netstack-only attacher | `daemon/aviaryd/Gateway/RunGateway.swift`, `daemon/aviaryd/VM/BuildNetwork.swift` (edit) | 5, 9, 10, 12 | yes |
| 14 | Record sink: receive records, write `connections`, `exchanges`, `drop_counters`, bodies to blobs (scope per D8) | `daemon/aviaryd/Gateway/RecordSink.swift` | 4, 13 | yes |
| 15 | Run wiring: frozen configuration to policy, CA and placeholders into `configureRun`, ADR 0007 Stop on helper death, banner case `policy` | `daemon/aviaryd/Runs/RunCoordinator.swift`, `RunBanner.swift`, `LiveRunParts.swift` (edits) | 13 | yes |
| 16 | Allow push: XPC method, file write of a rule, push to the running proxy | `shared/AviaryKit/.../AviaryDaemonProtocol.swift`, `DaemonAPI.swift`, `DaemonConnection.swift`, `ServeTypes.swift`, `LiveServeServices.swift` (edits), `daemon/aviaryd/Gateway/AllowRules.swift` | 13, D1 | yes |
| 17 | Credential XPC and CLI path (per D14) | same XPC files, `cli/aviary/` | 12 | yes |
| 18 | Guest and image: environment variables, git configuration (B3), pre-seeded Claude Code state, placeholder variables | `guest/linux/`, `imagebuilder/templates/` | 15, D13 | no |
| 19 | Build network policy: the build driver reads `image.build.network`, runs builds through the gateway, build CA; Release builds can build | `daemon/aviaryd/Images/BuildDriver.swift` (edit), `daemon/aviaryd/Images/BuildNetworkPolicy.swift` | 13, D11 | yes |
| 20 | Image builder sandbox | `daemon/aviaryd/Images/BaseImages.swift` (edit), `sandbox/imagebuilder.sb` (from 11) | 11 | yes |
| 21 | Packaging: bundle `av-proxy` and `av-injector`, sign, the sandbox profiles in `Contents/Resources`, release guard update (the tag `devrelay` is gone, so the guard changes to check absence of the old package) | `project.yml`, `Makefile`, `tests/security/release-network.sh` | 5, 9, 10, 11 | no |
| 22 | Integration scenarios: fake upstream, both modes, NP and S rows; a scenario with a real VM and the fake model API | `tests/integration/runner/Gateway*Scenario.swift` | 15, 18, 19 | no |
| 23 | Real credential gate: Claude Code answers a prompt in both modes (needs D7 and a credential) | `tests/integration/runner/`, `docs/owner-test-plan.md` | 22, credential | no |
| 24 | M3 gate and review: `make m3-gate` (Go tests with the race detector, fuzz targets, release guard, sandbox tests, integration dry run), independent review of tasks 2 to 17, 19, 20 | `Makefile`, `docs/plans/m3-plan.md` | all | no |

The Go packages in 2, 3, 4 and 6 have no dependency on each other beyond the wire format and can
run in parallel. Tasks 12 and 18 can start once the plan is written. Tasks 5 to 10 touch the
same command directories only through their own `cmd/` folders, so there is no shared file. The
edits to the XPC files in 16 and 17 touch the same five files; they must be one owner in one
task, or run one after the other.

---

## G. What I did not read or could not confirm

- Specification sections not read in full: 3.1 to 3.4 beyond 3.9 (read only 3.7 to 3.9), 5.x
  screens, 8.5 (what invalidates an image) and 8.6, 9, 11.2 onward, 12.1 beyond the Claude Code
  rules, 13 beyond 13.3 and 13.8, 14.1 to 14.3, 15.1 to 15.4, 17.1 to 17.3 and 17.5 to 17.9, 18
  (Known limitations and TODOs beyond the ids quoted). Section 7.10 (monitor) I read because 10
  and NP-13 depend on it. The PDF text was extracted with `pdftotext`; the page numbers are the
  footers it prints.
- I did not read any `docs/briefs/` file beyond the first lines of spike 3, nor
  `spikes/s1-netdoor/` source, nor `spikes/s2-filedoor/`.
- I did not read the unit test bodies; test names and line counts only.
- I did not run any build, test, fuzz, VM or `sandbox-exec`. I did not confirm that
  `sandbox-exec` works on this macOS version (spec 15.5, p.136, says it is deprecated).
- I did not confirm what Claude Code sends, which hosts it contacts, or which placeholder format
  it accepts. The facts in D7 and D9 come from the specification and the brief only.
- I did not check Vault.
- I did not check `docs/plans/m2b-plan.md`, `m2b-review-*.md`, `m6-plan.md` or `m2-plan.md`
  except for rulings R6 and R7 of the M2 plan, so a ruling there that touches the gateway could
  have been missed.
- `docs/adr/0003` is named in the specification (p.136) but is not in the repository. ADR 0004
  is named in `HANDOVER.md` as unwritten.
- The line ranges for `BuildNetwork.swift:1-210+` and for `ForegroundCommands.swift:1001-1032` are
  the parts I read; I did not read the rest of each file.
- Task sizes in F are not estimated.
