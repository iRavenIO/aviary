# M3 wave C: independent security and correctness review

Totals: High 0, Medium 1, Low 5.

Scope: the working tree compared with commit ce86d6b, plus the untracked files. Read only. No build,
test or VM was run.

## C-1 (Medium): Allow can replace a rule the run already has, and reports success

- **Files:** `daemon/aviaryd/Gateway/AllowRules.swift` line 55 (`gatewayRule`),
  `daemon/aviaryd/Daemon/Service/LiveServeServices.swift` lines 349 to 379 (`LiveAllowRules.add`),
  `daemon/aviaryd/Gateway/RunGateway.swift` line 462 (`push(allowRule:)`),
  `gateway/internal/proxy/proxy.go` lines 372 to 394 (`addRule`).
- **What is wrong:**
  - `gatewayRule` and `LiveAllowRules.add` do not compare the new rule's id with the ids of the
    running plan. The plan holds the agent's own rules (`anthropic-messages`,
    `anthropic-count-tokens`) and the rules of every configuration level.
  - `store.validate` checks only the project file.
  - The proxy's `addRule` replaces any rule with the same id. It drops the old credential, schema,
    methods and paths.
  - The injector refuses to replace a rule that names a credential, and records an alert. But
    `push` only knows that the frame was sent, so the daemon tells the person the rule is in force.
- **Failure scenario:**
  1. The person runs `aviary allow` with the id `anthropic-messages`.
  2. The proxy now holds an unguarded rule under that id. The injector keeps the guarded one.
  3. Every model API request now fails with "decision differs" (403). No secret leaks: the
     injector compares decisions, so this fails closed.
  4. The rule is saved to the project file. Every later run of the project then fails at start
     with `configInvalid` (`RunNetworkPlan.make` refuses an agent rule id).
  5. With the id of a schema-only rule from another level, both helpers replace it the same way.
     The schema check for that host is then silently gone for the rest of the run.
  6. To confirm: an id that clashes with a rule of another level also makes later runs fail, since
     the start frame refuses duplicate ids (`GatewayWire.swift` line 581). This depends on how the
     resolver merges the `allow` lists.
- **Suggested fix:**
  - In `LiveAllowRules.add`, refuse an id that any rule of the running plan already uses, with a
    clear message. Keep the current plan's ids in `GatewayPlans`, or ask the gateway.
  - In `proxy.go` `addRule`, refuse to replace a rule that names a credential or a schema, as the
    injector does. Or never replace: refuse any id already in use.
  - Add a negative test for each id of `AgentRules.builtIn`.

## C-2 (Low): a record reader can read a descriptor number that was closed and reused

- **File:** `daemon/aviaryd/Gateway/RunGateway.swift` lines 630 to 637 (`endReaders`), 698 to 703
  (`closeAll`), 766 to 841 (`RecordReader.run`, `readFully`).
- **What is wrong:** `readFully` calls `Darwin.read(fd, ...)` without the `DescriptorSet` lock.
  `endReaders` shuts the socket down and waits at most 5 seconds. Then `closeAll` closes every
  descriptor in the set, including a reader's descriptor whose thread has not returned yet.
- **What limits it:** after the shutdown, `read` returns 0 at once. The pacer sleep is short (one
  frame of at most 1 MiB at 16 MiB/s). `RecordSink.receive` only queues. So the reader thread must
  be stalled for more than 5 seconds for this to happen.
- **Failure scenario:** on a heavily loaded Mac, a reader thread is not scheduled for 5 seconds
  after the shutdown. `closeAll` closes its descriptor. A new gateway's `socketpair` gets the same
  number. The old thread then reads bytes from the new gateway's record channel. The new gateway's
  reader sees a cut frame and ends that run's gateway. This fails closed: no secret travels on a
  record channel, and the control channels' read side is shut down.
- **Suggested fix:** let the reader own its descriptor. `closeAll` skips descriptors held by a live
  reader, and the reader closes its own in its `defer`. Another option: each reader reads from its
  own `dup` of the descriptor and closes it itself.

## C-3 (Low): an alert's event id is MAX(id) + 1

- **File:** `daemon/aviaryd/Gateway/RecordSink.swift` line 492.
- **What is wrong:** the id is read and used inside the same write transaction. This is safe today
  because `RecordSink` is the only writer of `events`. Any later writer that picks ids in memory
  would clash with it.
- **Failure scenario:** a later milestone adds another events writer with its own counter. Both use
  the same id, and one write fails. The write failure is logged and the batch goes on, so the
  event is lost.
- **Suggested fix:** note the single-writer rule next to the query, or use `INTEGER PRIMARY KEY`
  with no explicit id. Verified: wire ids are at most 2^53 - 1, so `storedID` (`id << 2`, line 98)
  cannot overflow.

## C-4 (Low): the image builder may connect to any host on port 443

- **File:** `sandbox/imagebuilder.sb` line 98, `(allow network-outbound (remote tcp "*:443"))`.
- **What is wrong:** the profile allows port 443 on every address, including `localhost` and the
  local network. Wave C now enforces this profile for every image builder start, so this is now the
  real boundary. A sandbox profile cannot filter by host name.
- **Failure scenario:** a flaw in the image builder's download or image parsing code lets a crafted
  answer take it over. It can then reach a service on the Mac or the local network on port 443.
- **Suggested fix:** add `(deny network-outbound (remote tcp "localhost:*"))` after the allow, and
  note the remaining gap. To confirm: whether the download could go through the build gateway
  instead.

## C-5 (Low, to confirm): Keychain accessibility may not apply on macOS

- **File:** `daemon/aviaryd/Credentials/KeychainSecretStore.swift` line 103.
- **What is wrong:** the queries set `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` but not
  `kSecUseDataProtectionKeychain`. On macOS, an item without that key goes to the file-based login
  keychain. To confirm: Apple documents that `kSecAttrAccessible` is honoured only in the data
  protection keychain. This predates wave C; wave C only adds the scope.
- **Failure scenario:** the code and docs say "this device only, when unlocked". The item may in
  fact carry the legacy keychain's rules, for example travelling with a copied keychain file.
- **Suggested fix:** test on a real Mac which keychain holds the item. If it is the file-based one,
  either add `kSecUseDataProtectionKeychain` (this needs a signed app with a keychain access group)
  or correct the comments and amendment B13.

## C-6 (Low): the pre-seeded `~/.claude.json` can push the home files over their limit

- **Files:** `guest/linux/internal/run/claudestate.go` lines 86 to 93 (`homeFilesFor`),
  `guest/linux/internal/run/homefiles.go` lines 29 to 37.
- **What is wrong:** the host may send up to 16 home files and `proto.HomeFilesBytes` bytes
  (`ControlMessage.swift` line 1611). The guest then adds one more file. `WriteHomeFiles` checks the
  count and size after the addition, so the run fails.
- **Failure scenario:** a project with 16 configuration files runs Claude Code with an API key.
  The guest refuses its own home files and the run does not start.
- **Suggested fix:** in the host, keep one place and its bytes free when the agent gets a
  placeholder variable. Or check the limits in the guest before the addition and skip the
  pre-seeded file, with a log line.

## Areas with no finding

- Secrets: no leak found to a log, error, record, the database, the VM, an argument or the
  environment. The secret travels only in the injector's control frame, which is wiped.
- Helper death or a failed gateway start: the run ends as Interrupted, and a run VM with no plan
  gets a closed network.
- `HelperSupervisor` descriptors and sandbox parameters: no problem found.
- `RecordSink` trust of helper records and database write failures: no problem found beyond C-3.
- Keychain scope and orphan cleanup: test roots cannot see, change or delete real-root items.
- XPC credential calls: same peer check as every other call; no secret in a reply.
- CLI secret input: no echo, standard input only, wiped, refused as an argument.
- `BuildNetworkPolicy`: allowlist only, no credential, no schema, duplicate ids refused.
- `Migration0002`: no problem found.
- Guest: CA trust variables, `.claude.json` (symlink-safe write, mode 0600, removed by the clean
  step) and `/etc/gitconfig`: no problem found beyond C-6.
- Go wire changes (removal of `ca-key`, `ca-certificate` record): no problem found.
