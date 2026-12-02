# M3 review A: policy, netcheck, wire, ca, tlsmint, sniff, credentials

Summary: 0 High, 4 Medium, 6 Low.

Scope: the uncommitted code in `gateway/internal/{policy,netcheck,wire,ca,tlsmint,sniff}`,
`imagebuilder/internal/netcheck` and `daemon/aviaryd/Credentials`, read against rulings G1 to G18
and survey rows A.1, A.2 and the trust table. Findings A-1, A-2 and A-3 were confirmed with Go
tests run in a temporary copy of the `gateway` module (outside the repository). The existing
package tests pass there with `-race`; `TestSameAsImageBuilder` was not run in the copy, because
it needs the image builder folder next to it.

## A-1 Open mode drops the rule's schema when only the method, path or port differs

- Severity: Medium
- Where: `gateway/internal/policy/policy.go:250-278`
- What is wrong: in open mode a request that a rule matches on host but not on method, path or
  port falls through to "open mode" with no `Schema` and no `RuleID`. The code already blocks the
  body-size near miss for exactly this reason (comment at lines 270-272: open mode "would
  otherwise pass without the rule's schema check"), but the other near misses take the same path.
  Survey row A.2 G24 says that endpoints other than the conversation endpoints are denied on the
  model API host in both modes. The model API checker gets only the schema id from the decision,
  so it has nothing to act on.
- Failing case (test run): open mode, rule `{host: api.anthropic.com, methods: [POST],
  paths: [/v1/messages], credential: anthropic, schema: messages}`.
  `POST /v1/files`, `PUT /v1/messages` and `POST api.anthropic.com:8443/v1/messages` all return
  `Allowed=true, Reason="open mode", Schema=""`.
- Smallest fix: in open mode, when a rule with a `Schema` (or a `Credential`) matches the host,
  treat any miss on that rule as a near miss and block, as is done for `matchTooLarge`.

## A-2 A rule with no port matches plain HTTP on port 80 and returns its credential

- Severity: Medium
- Where: `gateway/internal/policy/policy.go:302-308` with `256-259`
- What is wrong: a rule with no port takes the default port of the request's scheme, so the same
  rule matches `http` on 80 and `https` on 443. When the rule names a credential, the decision
  hands the credential slot to a cleartext request. If the injector follows the request scheme,
  the real secret goes out unencrypted; if it does not, the scheme and the decision disagree.
  "Spec is silent" here was a builder choice, not a ruling.
- Failing case (test run): allowlist, rule `{host: api.anthropic.com, methods: [POST],
  paths: [/v1/messages], credential: anthropic}`; request `Scheme: http, Port: 80,
  POST /v1/messages` returns `Allowed=true, Credential="anthropic"`.
- Smallest fix: when a rule names a credential, match only `https` (block an `http` request with
  a reason), or make an absent port mean 443 for such a rule.

## A-3 Record host fields accept control characters through an IPv6 zone

- Severity: Medium
- Where: `gateway/internal/wire/limits.go:157-158` (`checkHost`)
- What is wrong: `checkHost` accepts any string that `netip.ParseAddr` accepts. `ParseAddr`
  accepts an IPv6 zone of any bytes after `%`, including newline, carriage return and escape.
  The check is used for `Exchange.Host`, `Alert.Host`, `Connection.Name` and `Connection.SNI`,
  all sent by a helper that the trust table says may be compromised. A record can then carry
  forged log lines or terminal escapes into the database, logs and the CLI.
- Failing case (test run): `DecodeRecord` accepts an exchange with
  `"host":"fe80::1%\n2026-12-02 FAKE LOG LINE \u001b[31m"` and an alert with
  `"host":"::1%\r\nX"`.
- Smallest fix: in `checkHost`, refuse an address with a zone and require `a.String() == s`, as
  `checkAddress` already does.

## A-4 The Keychain undo runs outside the transaction and can overwrite a newer secret

- Severity: Medium
- Where: `daemon/aviaryd/Credentials/CredentialStore.swift:66-68`, `88-90`, `203-226`
- What is wrong: the Keychain is changed inside `database.write`, but `Undo.restore` runs in the
  `catch`, after the write transaction has ended. Another change to the same slot can run in
  between. The type's own claim ("The two stay consistent") then breaks.
- Failing sequence: slot `s` holds S0. `set(s, S1)` writes S1 to the Keychain, then its SQL or
  commit fails and the transaction ends. Before its catch runs, `set(s, S2)` takes the writer,
  reads previous = S1, writes S2, upserts the row and commits. The first call's restore now
  writes S0 back. The table holds the label and kind of S2; the Keychain holds S0. With no S0,
  restore deletes the item, and the table has a row with no secret.
- Smallest fix: run the restore inside the same `database.write` closure (catch the database
  error inside it, restore, then rethrow), or hold a per-slot lock across the whole change.

## A-5 A crash between the Keychain write and the commit leaves a hidden secret

- Severity: Low
- Where: `daemon/aviaryd/Credentials/CredentialStore.swift:49-64`
- What is wrong: `set` writes the Keychain item before the row commits. If `aviaryd` stops in that
  window (killed, power loss), a new slot has a Keychain item and no row. `list` reads only the
  table, so the person never sees that a secret is stored. For a replace, the new secret sits
  under the old row's header and format.
- Failing case: kill `aviaryd` after `secrets.write` and before the commit of a new slot;
  `aviary credential list` shows nothing, the Keychain holds the secret.
- Smallest fix: at daemon start, or in `list`, report Keychain items under the service prefix
  that have no row, or delete them.

## A-6 Policy and netcheck disagree on allowPrivate

- Severity: Low
- Where: `gateway/internal/policy/addr.go:28-36`, `addr.go:84-104`;
  `gateway/internal/netcheck/netcheck.go:67`, `163-173`, `188-193`
- What is wrong: three differences, checked with a test.
  1. Policy treats `100.64.0.0/10` as openable; netcheck always blocks it.
  2. Policy opens the embedded IPv4 of a mapped, compatible, NAT64 or 6to4 address
     (`[::ffff:10.1.2.3]` with allowPrivate `10.0.0.0/8` is allowed); netcheck opens only the
     plain form.
  3. Policy accepts any allowPrivate range (`0.0.0.0/0` opens every private range); netcheck
     refuses every address when one entry lies outside the openable ranges. `policy.Validate`
     does not flag such an entry.
  Netcheck runs last, so nothing leaks, but the proxy records "allowed" for a request the
  injector will refuse, and a bad entry silently stops the whole run's network.
- Smallest fix: have the policy call the same openable list and the same "plain form only" rule,
  and make `Validate` (and the wire `checkRanges`) refuse entries outside the openable ranges.

## A-7 The strict decoder allocates about 100 times the frame size

- Severity: Low
- Where: `gateway/internal/wire/strict.go:51-73`, `119-133`
- What is wrong: `readValue` builds a full tree of every value before the schema check, and the
  body is parsed twice (once inside the envelope, once by the body decoder). A 1 MiB record frame
  holding `{"body":{"x":[0,0,...]}}` allocated 104 MiB and took 88 ms before it was refused as
  an unknown field (measured in a test). A compromised helper can repeat this at frame rate
  until the per-run rate limit of G15 exists.
- Smallest fix: check unknown keys while reading (pass the expected type into `readValue`), or
  skip the body subtree in the envelope pass, so an unknown field stops the read at once.

## A-8 Host rules differ between policy, tlsmint, sniff and the credential store

- Severity: Low
- Where: `gateway/internal/policy/host.go:66-73`, `125-127`;
  `gateway/internal/tlsmint/hostname.go:34-81` (also used by `sniff/sniff.go:326`);
  `gateway/internal/wire/limits.go:76`; `daemon/aviaryd/Credentials/CredentialStore.swift:158-179`
- What is wrong: the later join compares names from these packages, and they do not accept the
  same set.
  - tlsmint (and so sniff) accepts `localhost`, `x.localhost` and a last label such as `0x1f`;
    policy refuses all three. The proxy may mint a leaf for a name the policy then refuses, which
    matters for the G4 rule "403 after the handshake when the name is one the proxy may mint for".
  - Policy accepts and strips one trailing dot; tlsmint and sniff refuse it.
  - The wire `hostPatternRE` accepts upper case and an all-digit last label; policy lowercases and
    refuses a numeric last label.
  - Credential slot hosts accept `.`, `-`, `a..b`, `-a` and a trailing dot.
- Smallest fix: one host check (the policy's `CanonicalHost` rules) used by tlsmint, sniff and the
  wire, and the same rules in the Swift slot host check.

## A-9 The Swift credential kind and the wire credential cannot express the same values

- Severity: Low
- Where: `daemon/aviaryd/Credentials/Slot.swift:79-93`, `Secret.swift:33`;
  `gateway/internal/wire/control.go:323-327`, `349`; `wire/limits.go:80`, `94-101`
- What is wrong:
  - Swift accepts a header name in any case; the wire accepts only lower case.
  - Swift stores a format with text on both sides of `{secret}` (up to 256 bytes); the wire has
    only a `Prefix` of up to 32 bytes, so a suffix is lost or the config is refused.
  - Swift allows only bytes 0x20 to 0x7E in a secret; the wire's `printable` also allows non-ASCII
    such as U+00A0 and U+FEFF, which then go into a header.
- Failing case: a slot `{header: "X-Api-Key", format: "token={secret};"}` is valid in Swift and
  has no faithful wire form.
- Smallest fix: restrict the Swift format to `<prefix>{secret}`, lower-case the header on send,
  and make the wire secret check ASCII 0x20 to 0x7E.

## A-10 A leaf is minted again on every handshake in the CA's last hour

- Severity: Low
- Where: `gateway/internal/tlsmint/tlsmint.go:108`, `156-159`
- What is wrong: a leaf's `NotAfter` is capped at the CA's `NotAfter`. In the CA's last
  `RenewBefore` (1 hour), the cache test `now + 1h < NotAfter` is always false, so every
  handshake generates a new key and signs a new leaf.
- Failing case: a run older than 6 days 23 hours; each guest TLS connection costs a P-256 key
  generation and a signature.
- Smallest fix: when the cached leaf already ends at the CA's `NotAfter`, keep it until it expires.

## Not checked

- The netcheck guard (both copies) was read in full and no fault was found: mapped, compatible,
  NAT64, local-use NAT64, 6to4, zones, mixed answers, rebind between check and dial, and the
  Mac's own addresses are handled. Teredo (`2001::/32`) and SIIT (`::ffff:0:0:0/96`) forms are not
  decoded; macOS routes neither, so they were not counted.
- `TestSameAsImageBuilder` and the image builder tests were not run.
- The Swift code was read only. No Swift build or test was run, and the Keychain calls were not
  exercised.
- Memory residue of secrets (Go strings in `credentialWire` and the decode tree, Swift `Data`
  copies from the Keychain) was not counted: nothing there reaches a log, an error, a string form
  or disk.
- The sniff fuzz targets were not run beyond their seed corpus in the normal test run.
- Code outside the listed packages (proxy, injector, netstack, supervisor, model API checker)
  was not read, so how they will use these decisions is inferred from the plan and survey only.

## Second pass (fixes for A-1 to A-4)

Read only; no test was run in this pass. Scope: the four Medium findings and row G19 of the plan.

**A-1: closed.** `gateway/internal/policy/policy.go:281-318` with `349` and `359-364`. A rule
that names a schema or a credential now returns `matchOutsideRule` on a miss of port, method,
path or an invalid size limit, and open mode passes a request only when the strongest near miss
ranks below that (`policy.go:313`). The three failing requests of the finding are blocked, and
`policy_test.go:567-621` checks them for a schema-only, a credential-only and a combined rule.
Several rules on one host: a request passes only when one rule matches it fully, and then it
carries that rule's schema; a request that misses every rule is blocked if any of them is
guarded, whatever the order (tested at `policy_test.go:606-620`). First full match still wins,
so a policy author who adds an unguarded rule that also covers the model API paths opens them
without a schema; that is the rule meaning of the specification, not a gap in the fix. A guarded
wildcard rule `*.example.com` blocks misses on every subdomain and, as the specification says,
does not cover `example.com` itself. A deny-list entry is checked before any rule
(`policy.go:235-241`) and is unchanged. No new bypass found.

**A-2: closed.** `gateway/internal/policy/policy.go:365-368`. A rule that names a credential
returns `matchCleartext` for any scheme other than `https`, before the port check, so `http` on
port 80, on 443 or on a rule's explicit port 80 is blocked in both modes with the reason
`cleartext` (rank 4, so open mode blocks it too). Only `matchYes` returns a `Credential`, and it
can no longer be reached over `http`. A rule without a credential still matches `http`, which
G19 allows. Tested at `policy_test.go:624-650`.

**A-3: closed.** `gateway/internal/wire/limits.go:215-218`. An address with a zone, or one not in
canonical form, is refused, so no byte after `%` reaches a record. A string that is not an
address must match the anchored `hostPatternRE` (`limits.go:78`); Go's `$` matches only at the
end of the text, so a trailing newline does not pass. No new bypass. One note for the A-8 fix,
not counted here: `checkHost` now also refuses `localhost` and names under it, while
`Decide` returns `Host: "localhost"` for the always-blocked name (`policy.go:230-233`). If the
proxy copies the decision's host into the exchange record, the record of that blocked request
will fail validation and be lost.

**A-4: closed.** `daemon/aviaryd/Credentials/CredentialStore.swift:84-106`, `230-276`,
`281-313`. A failure inside `body` is undone inside the `database.write` closure, while GRDB
holds the writer, so no other change can run between the failure and the undo. A commit failure
(including a cancellation that interrupts the commit) is undone outside the writer, but still
inside `ChangeGate`, which serialises every `set` and `remove` of the process. GRDB checks
cancellation only before the block, so `write` does not throw after a commit that succeeded,
and the outer undo cannot revert a committed change. `Undo` disarms on its first call, so the
outer catch does not undo twice. Lock order is always `ChangeGate`, then the database writer;
nothing holding the writer awaits `ChangeGate`, the closure passed to `write` is synchronous and
cannot call `set` or `remove`, and `Undo.lock` is never held across another lock, so there is no
deadlock and no reentry. The waiting in `ChangeGate.acquire` ignores cancellation, which only
delays a cancelled caller. Left as is: `readForRun` does not take `ChangeGate`, so in the short
window between a failed commit and its undo a run can read the new secret with the old row's
header and format. That secret is the one the owner was setting for the same slot, so nothing
leaks to another slot or host.
