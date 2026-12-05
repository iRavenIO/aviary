# M5 wave 13: port forwarding, a firewall by address, range and country, a bypass list

Third wave of `docs/plans/roadmap-after-wave10.md`. Asked by the owner on 4 December 2026.
Builders follow `docs/plans/builder-rules.md` and use the stronger model at medium effort.
One owner per file. The managing session runs the checks after each task.

## What the owner said

- Ports from the VM to the Mac, in the run's Settings tab and as `-p --port`.
- A firewall in Settings: by domain, address and country. North Korea blocked from the
  start.
- A list of hosts that bypass the proxy.

## What exists (from `.build/w13-find-net.md`, 4 December 2026, not committed)

- The guest only gets synthetic DNS addresses. The real address of a named host is known in
  one place: av-injector, which resolves, checks every answer with `netcheck.Guard` and
  dials the checked literal. In open mode a direct address on port 80 or 443 also ends
  there.
- `netcheck` must stay identical to the image builder's copy (`TestSameAsImageBuilder`).
- The plan reaches the helpers as JSON control frames of at most 1 MiB; `deny` and
  `allowPrivate` are sent at the start only. `MaxRanges` is 256.
- `run.network.deny` holds host patterns only. No rule of the person blocks an address.
- Country data (DB-IP Lite, CC BY 4.0, `geoip.bin`, 4.9 MB) is read by the app only, for
  the map. The helpers' sandboxes allow no file reads of it.
- `run.network.tlsPassthrough` is in the schema and refused by the version gate (ADR 0006
  defers TLS passthrough). Nothing of it is built; av-proxy always ends TLS.
- Every path from the Mac into the VM is a vsock port below 1024 that the guest listens on
  (control 1020, terminal 1021, events 1022, bulk 1023, shell 1019). av-netstack forwards
  no port and its sandbox denies all network use.
- The settings frame of wave 12: `RunSettingKey`, `ProjectSettingInput` (every list key is
  checked with the volume form today), `RunSettingsModel`, `RunCommand`.

## Rulings

- **M1 Port forwarding.** A new key `run.ports`, a list of `guestPort` or
  `macPort:guestPort`, levels P and R, at most 16. CLI `-p --port` (repeatable).
  - The path is a new guest vsock port 1018. The first frame of a connection names the
    guest TCP port; `aviary-guest` dials `127.0.0.1:<port>` inside the VM and relays the
    bytes. The run message carries the list of forwarded guest ports, and the guest
    refuses a port that is not in it. Guest protocol 5.
  - On the Mac the daemon listens on `127.0.0.1` and `::1` only, never on all addresses.
    A Mac port below 1024 is refused when the setting is saved or the run is asked for.
    Two entries with the same Mac port are refused.
  - A Mac port that is in use does not stop the run: the port is not forwarded, the run
    gets an event with the port and the reason, and the Settings tab and the CLI show it.
  - At most 32 open connections per run over all ports; one more is closed at once.
  - Nothing of a forwarded connection is recorded or inspected. The Settings tab says so,
    and that every process on the Mac can reach a forwarded port.
  - The listeners live as long as the run's VM: closed at standby, stop and end, opened
    again at resume.
  - A change holds from the next start (L1). XPC protocol 17. Amendment C41.
- **M2 Firewall, domains.** `run.network.deny` stays the list of blocked domains. It gains
  level R, a row in the Settings tab and CLI `-D --deny` (repeatable).
- **M3 Firewall, addresses and ranges.** A new key `run.network.blockAddresses`: a list of
  IPv4 or IPv6 addresses or CIDR ranges, a union over the levels G, A, P, R, at most 256.
  CLI `-b --block`. A wrong form is refused when it is saved. It can block a public
  address only; it never opens anything, so it cannot widen `allowPrivate`.
- **M4 Firewall, countries.** A new key `run.network.blockCountries`: a list of ISO 3166
  two-letter codes, levels G, A, P, R. The highest level that sets it wins (not a union),
  so the person can lift the default. The built-in default is `["KP"]`. CLI
  `-C --block-country`. A code the table does not know is refused when it is saved.
  - The daemon reads the country table and turns the blocked codes into address ranges
    (IPv4 and IPv6). The reader moves from the app's Core to `AviaryKit` so both use one;
    the package puts `geoip.bin` beside the daemon. When the table is missing the run
    start fails with a plain message if a country is blocked: a block that cannot be
    enforced must not pass silently.
  - The ranges go to av-injector in their own control frames before the start, in chunks
    of at most 4096 ranges, at most 200 000 in all. More than that is refused with the
    name of the limit.
- **M5 Where the firewall decides.** In av-injector, on the real address, after
  `netcheck.Guard` has passed it and before the dial: every resolved answer and every
  direct address. A blocked answer is dropped; when none is left the request is refused
  with reason `firewall-address` or `firewall-country` (with the country code). The check
  is a package of its own, not part of `netcheck`. The record carries the reason, and the
  Network tab shows it as blocked. IPv6 answers are checked too.
- **M6 What the firewall cannot do**, said in the Settings tab and the reference: a domain
  rule does not stop a request to the address itself (an address rule does); the country
  of an address is that of the edge that answered, from a monthly table.
- **M7 Bypass list.** `run.network.tlsPassthrough` becomes usable; it gains level R and
  CLI `-B --bypass`. This reopens a point of ADR 0006, because the owner asked for it.
  - For a host of the list av-proxy does not end TLS. It reads the client hello, requires
    the SNI to equal the hand-off name as today, runs the policy on the name, and then
    relays the bytes to av-injector, which dials through the guard and the firewall of M5.
  - Port 443 only. In allowlist mode the host must also be allowed. `deny` and the
    firewall win over the bypass list.
  - Nothing is injected into a bypassed connection, and a credential rule for a bypassed
    host is refused when the plan is made.
  - The record is metadata only (name, address, bytes, time), counted as "metadata only"
    in the coverage strip, with the reason `bypass`.
  - Amendment C43, with the version-gate row removed.
- **M8 Settings tab.** New groups Ports and Firewall. Ports: rows `macPort → guestPort`
  with their state, add and remove. Firewall: blocked domains, blocked addresses, blocked
  countries (chosen from the table's names), bypass hosts; the attribution of the country
  data stands in the group. Each list key gets its own form check in
  `ProjectSettingInput`.
- **M9 Live changes.** None in this wave: firewall, bypass and ports hold from the next
  start, and the tab says so. Recorded as open.

## Tasks and owners

One after another where files are shared.

| Task | Agent | Owner files | After |
|---|---|---|---|
| W13-CFG-1 (keys of M1 to M4, M7) | builder | `schemas/*`, generated config code, `daemon/aviaryd/Config/*` and its tests (defaults, fold, meaning checks, version gate and its fixture), `ImageKeyTests.swift` | |
| W13-DAEMON-1 (XPC 17, settings frame) | builder-boundary | `SettingsTypes.swift`, `RunTypes.swift`, `ProtocolVersion.swift`, `AviaryDaemonProtocol.swift`, `ProjectSettings.swift`, `DaemonClient.swift`, fakes, the port state event type, their tests | CFG-1 |
| W13-PORT-1 (M1) | builder-boundary | `guest/linux/*`, `GuestPorts.swift`, `ControlMessage.swift`, a new `daemon/aviaryd/Telemetry/PortRelay.swift`, `GuestChannels.swift`, the run's start, standby and stop in `RunCoordinator.swift` and `LiveRunParts.swift`, tests | DAEMON-1 |
| W13-FW-1 (M3 to M5) | builder-boundary | the geo reader in `AviaryKit`, the daemon's use of it, `RunParts.swift` (`RunNetworkPlan`), `GatewayPlans.swift`, `GatewayWire.swift`, `RunGateway.swift`, `gateway/internal/wire/*`, a new `gateway/internal/firewall`, `gateway/internal/inject/*`, record reasons on both sides, packaging of `geoip.bin`, tests | PORT-1 |
| W13-BYPASS-1 (M7) | builder-boundary | `gateway/internal/proxy/*`, `gateway/internal/inject/*`, `gateway/internal/wire/*`, `RunParts.swift`, `GatewayWire.swift`, record types, tests | FW-1 |
| W13-CLI-1 (flags, reference) | builder | `cli/aviary/*`, `docs/cli-reference.md`, tests | DAEMON-1 |
| W13-APP-1 (M8) | builder | `RunSettingsModel.swift`, `RunSettingsTab.swift`, the Network tab's reason words, render tests | BYPASS-1 |

W13-PORT-1, W13-FW-1 and W13-BYPASS-1 each get an independent review before the commit.

## Checks

Per task: the package's own tests and lint. Per group: the full gate. The owner's steps go
into `docs/owner-test-plan.md`, section 23.

## Result (5 December 2026)

Built: every task of the table. XPC protocol 17, guest protocol 5, amendments C41 to C43.

Reviews, each by an agent that had not built the code (reports not committed):

- Ports (W13-PORT-1): no high, 1 medium, 7 low. Fixed in W13-PORT-1b: only a refused
  probe counts as a free port; close races; the accept loop rests when descriptors run
  out; the guest's answer has a time limit. Left: close-on-exec at creation (Darwin has
  no call for it).
- Firewall (W13-FW-1): no high, 2 medium, 6 low. Fixed in W13-FW-1b: an IPv4 address
  inside an IPv6 form is checked as IPv4, with the network's NAT64 prefix found through
  `ipv4only.arpa`; an unknown country code is refused at save and at start; a zone is
  refused; the start frame names the range count.
- Bypass and the second rounds (W13-BYPASS-1, PORT-1b, FW-1b, the standby fix): no high,
  2 medium, 8 low. Fixed in W13-FIX-3: see the rulings below; a port relay closed for good
  cannot be opened again by an open that was under way. The fixes of W13-FIX-3 were
  checked by tests and mutation checks, not by a further review.

Rulings added while building:

- M7a: a rule for a bypassed host that carries a schema or a limit of method, path, body
  or WebSocket is refused like a credential rule, at the plan and when a rule is added
  live. Why: nothing is read inside a bypassed connection, so the limit could not hold,
  and a rule that silently stops holding is worse than a refusal.
- M7b: a bypass pattern whose base is a single label (`*.com`) is refused. Wider shared
  suffixes (`*.amazonaws.com`) are the person's choice and are named in the test plan.
- M7c: one record per bypassed connection, the injector's, because it has the real
  address.
- M7d: the removal of a rule closes an open bypassed connection it no longer allows.
- M5a: without a learned NAT64 prefix, plain IPv6 answers are not checked for a carried
  IPv4 address. Why: checking every IPv6 address at all six prefix lengths would refuse
  real IPv6 hosts at random. Recorded as a limit in the test plan.

Also fixed on the way: a race in standby (a resume right after the clock's pause was
taken for the pause's own echo), and the diff helper's time limit, which did not fire
under load because its timer ran on a shared queue. Test bounds that rested on a short
wall-clock limit were raised or removed (owner, 5 December 2026).

Open, recorded in section 23 of `docs/owner-test-plan.md`: nothing ran in the real app or
a real VM; no live changes (M9); the CLI shows no port state.
