# M2b review A: git index reader, cast recorder, sleep watch

Independent read-only review, 2 December 2026. Nothing was built or run; every finding comes
from reading the code against rulings T4, T5, T7 and T9 of `docs/plans/m2b-plan.md`.
Paths are relative to the repository root.

Counts:

| Piece | High | Medium | Low |
|---|---|---|---|
| 1. Git index reader | 0 | 1 | 5 |
| 2. Cast recorder | 0 | 0 | 4 |
| 3. Sleep watch and pause reasons | 1 | 2 | 5 |

## 1. Git index reader

### Findings

**1.1 Medium. Tracked secrets inside a submodule or nested repository are never listed.**
`daemon/aviaryd/Workspace/TrackedExcluded.swift:85-108` and `:44-46`.
Only the top-level `.git/index` is read. A submodule appears there as one gitlink entry; its
own files are in `.git/modules/<name>/index` (or in `<path>/.git/index` for an old-style
submodule or a plain nested clone). `Exclusions.apply(to:)` does walk into the submodule's
working tree and removes `sub/.env`, but the content stays readable in the history under
`.git/modules/sub`, and the warning says nothing.
Sequence: project with submodule `vendor/lib` that tracks `vendor/lib/.env`. Index holds
`vendor/lib` (mode 160000). Result: `files` is empty, `warning` is nil, `notListedReason` is nil.
Fix: when the index holds a gitlink entry (or `.git/modules` exists), either read each
submodule index with the same reader, or add a sentence to the warning that submodules were
not checked. Record the choice as a ruling, since T7 is silent on it.

**1.2 Low. Path matching is quadratic in path depth; a 2 MB hostile index costs about a minute of CPU.**
`daemon/aviaryd/Workspace/Exclusions.swift:196-199` (new code), driven by
`TrackedExcluded.swift:44-45`.
`reason(forPath:)` splits the path and rebuilds `prefix` by string concatenation for every
part. A version 4 index can hold 32,768 distinct paths of 4,096 bytes with 2,048 parts each
(about 65 bytes of file per entry, total names exactly at the 128 MiB cap). That is about
4 MB of copying and 4,096 allocations per entry, roughly 130 GB of copying in all. With an
extra pattern that holds a slash, `fnmatch` runs on every prefix as well.
The time is bounded, so this is not a hang, but it runs before the run starts.
Fix: refuse (as "not listed") a path with more parts than `CloneWalk.maxDepth + 2`, since
the workspace cannot hold it; or build `prefix` only when an anchored extra pattern exists.

**1.3 Low. Peak memory is about three times the file limit.**
`TrackedExcluded.swift:36-44`, `GitIndexReader.swift:101-106`.
`list` keeps the file bytes (up to 128 MiB), every parsed path (up to 128 MiB more, plus
String overhead for up to 2,000,000 entries) and a `Set` of all paths. Peak is roughly
350 to 400 MiB in the daemon for one hostile project.
Fix: use `GitIndexReader.scan(_:hashSize:visit:)` and match inside `visit`, keeping only the
paths that match; drop them if `scan` returns a reason.

**1.4 Low. `files[].path` is returned raw; only the warning escapes it.**
`TrackedExcluded.swift:46` and `:155-166`.
`printable` is applied in `warning(for:)` only. Task 8 or the Info tab (M6 part b) may print
`result.files` directly, and then an escape sequence in a tracked path reaches the terminal.
Fix: make `printable` internal API of the result (for example a `displayPath` on the listed
file) and say in the doc comment of `files` that `path` is untrusted text.

**1.5 Low. The warning has no length limit.**
`TrackedExcluded.swift:64`.
Ten names of 4,096 bytes of control characters become about 330 KB in one sentence.
Fix: shorten each printed name to a named constant (for example 200 characters, with "...").

**1.6 Low. Index entries that are not in history are listed, and history that is not in the index is not.**
`TrackedExcluded.swift:44` (design note, not a parser fault).
An intent-to-add entry (`git add -N .env`) is listed although no commit holds it. A secret
committed once and later removed (`git rm`) is still in history and is not listed. The
second case is the limit of using the index as a stand-in for history, which amendment A5
accepts; the warning text could say "files tracked now".

### Checked and found right

- Bounds: every read in `scan` is guarded. The fixed part (`at <= end - fixed`, line 136),
  the extended flags (line 142), the varint (lines 245 and 250), the terminator scan (lines
  231-232), the version 2 and 3 padding (`size <= end - at`, line 169; `nul < at + size`
  always holds), and the extension header and size (lines 197 and 200). I found no index
  that reads outside `12..<end`.
- Integer overflow: `count` is at most 2,000,000 before it is multiplied (line 129). The
  varint stops as soon as the value reaches `previous.count` (at most 4,096), so the shift
  cannot overflow. The extension size is a `UInt32` in an `Int`.
- Unbounded time or memory in the parser itself: version 4 expansion is held by
  `maxNameBytes` per name and `maxTotalNameBytes` in all (lines 160 and 180). The extension
  loop moves at least 8 bytes each round. The entry count is checked against the data
  before the loop (line 129).
- Format: the version 4 varint matches git's `decode_varint`; the strip count may equal the
  previous length (what git writes at an IEOT block start); version 4 entries have no
  padding; version 2 and 3 padding is `(header + name + 8) & ~7` with the extended flags
  counted; the extended flag mask `0x6000` matches git's `CE_EXTENDED_FLAGS`; name length
  `0xFFF` means "at least 4,095" and is checked that way (line 176); stage bits and
  assume-valid are ignored and conflict stages are folded by the `seen` set.
- `link`, `sdir`, a tree-mode entry and any lower-case extension give "not listed".
- Open: `.git` is checked with `fstatat(AT_SYMLINK_NOFOLLOW)` and opened with
  `O_DIRECTORY | O_NOFOLLOW`; `index` is opened with `O_NOFOLLOW | O_NONBLOCK` (so a FIFO
  does not block), then `fstat` requires a regular file; the size is checked before and
  during the read.
- Terminal text: `printable` escapes general categories Cc (C0, DEL, C1), Cf (bidi
  overrides and isolates, zero-width), Zl and Zp. The "not listed" reasons hold no path text.
- `Exclusions.swift`: the diff only adds lines (`authFileByNameReason` and
  `reason(forPath:isFolder:)`); existing behaviour is untouched. The new entry point agrees
  with `apply(to:)` on built-in names, extra patterns on folders and the `.git` rule.

### Would the tests catch a removed guard?

- Yes: bounds guards (truncation at every length plus 2,000 seeded mutations trap on any
  out-of-bounds read), entry count against data, `maxEntries`, `maxNameBytes` (versions 2
  and 4), strip count over the previous name, extended flag mask, version 2 with extended
  flags, checksum, `link`, `sdir`, unknown extension, symbolic link at `index` and at
  `.git`, FIFO (a removed `O_NONBLOCK` would hang the test rather than fail it), escaping.
- No: `maxTotalNameBytes` (line 180), `maxIndexBytes` in `parse` and in `readIndex`
  (including growth after `fstat`), the zero padding check (line 170), the unknown mode
  check (line 190), the empty name check (line 175).

Missing tests: total name bytes over the limit (make the limit a parameter); a file over
the size limit; non-zero padding; unknown mode; a name of exactly 4,094, 4,095 and 4,096
bytes in versions 2 and 4; conflict entries (stages 1 to 3) listed once; an index with a
gitlink whose submodule tracks a secret (finding 1.1); a deep path timing bound (1.2).

## 2. Cast recorder

### Findings

**2.1 Low. C1 control characters are written raw, against the comment "a line holds no raw control byte".**
`daemon/aviaryd/Telemetry/CastRecorder.swift:237`.
Only values below 0x20, 0x7F, U+2028 and U+2029 are escaped. Guest bytes `C2 9B 33 31 6D`
(U+009B, the one-character CSI) go into the file as they are. The line is still valid JSON,
and T4 says nothing renders the file before export, but `cat terminal.cast` in a terminal
that honours C1 would act on it. The test at `CastRecorderTests.swift:137-143` feeds U+009B
and checks only bytes below 0x20.
Fix: escape 0x80 to 0x9F as `\u00XX` too, and check for it in the test.

**2.2 Low. No test makes a write fail.**
`CastRecorder.swift:173-182`.
The path "a write failure ends the recording and never the run" reads right (no throw,
`ftruncate` to the last whole line, descriptor closed, `stopReason` set), but nothing
exercises it. A removed `ftruncate` or a missing `stop` would pass every test.
Fix: inject the write call (a closure that defaults to `Darwin.write`) and test `ENOSPC`
after a partial write: no throw, file ends at a whole line, later calls ignored.

**2.3 Low. `O_NOFOLLOW` on the file is never reached, and the symbolic link message is dead code.**
`CastRecorder.swift:71` and `:293-294`.
With `O_CREAT | O_EXCL`, a symbolic link at the name fails with `EEXIST`, not `ELOOP`. The
outcome is right (refused, target untouched), but the person reads "already exists" for a
link, and the test at `CastRecorderTests.swift:196` would still pass with `O_NOFOLLOW`
removed. Keep the flag (defence in depth); either drop the `ELOOP` case or `lstat` on
`EEXIST` to choose the sentence.

**2.4 Low. A `write` that returns 0 would loop for ever.**
`CastRecorder.swift:169-184`.
`write(2)` does not return 0 for a non-empty buffer on a regular file, so this is hardening
only. Fix: treat `written == 0` as a failure.

### Checked and found right

- JSON for any byte sequence: text always passes through `String(decoding:as: UTF8.self)`,
  so it holds only Unicode scalars; quotes, backslash, all C0 bytes and DEL are escaped;
  the kind is a constant; the time is digits, a point and six digits, never negative.
  A guest cannot end a line or start one.
- UTF-8 across chunks: `incompleteTailLength` (lines 251-282) holds at most 3 bytes, only
  when they are a valid start of a longer sequence (it checks the second byte ranges for
  E0, ED, F0 and F4), and returns 0 for a lone continuation run. Split decoding gives the
  same text as decoding the whole stream. `close()` flushes a held tail as U+FFFD.
- The 64 MiB cap: the limit is checked on the encoded line (after the 6-times growth of
  escaped bytes), with 256 bytes kept for the cut line (about 110 bytes). The file never
  passes `limit`. After the cut, `isRecording` is false and nothing more is written.
- Creation: `openat` on the run folder descriptor with `O_CREAT | O_EXCL | O_NOFOLLOW |
  O_CLOEXEC | O_APPEND`, mode 0600. The path initialiser opens the folder with
  `O_DIRECTORY | O_NOFOLLOW`; on failure the descriptor is -1, which is not `AT_FDCWD`, so
  `openat` fails with `EBADF` and nothing is created in the working folder.
- No call throws. Descriptor is closed once (`stop` sets -1; `deinit` checks).
- Input: there is no call that takes input bytes. Note that a guest that echoes what is
  typed sends it back as output, and that is recorded; this follows from T4 and is not a
  code fault.

### Would the tests catch a removed guard?

- Yes: `O_EXCL` (existing file test), mode, folder `O_NOFOLLOW`, the cap (plain and
  control-byte frames), escaping of C0, quotes and U+2028, the held tail, events after
  `close()`.
- No: `O_NOFOLLOW` on the file (2.3), the write failure path (2.2), C1 escaping (2.1), the
  clamp of the first size in the header, the `EBADF` path of a folder that cannot be opened
  (only the link case is tested).

Missing tests: a write failure; C1 bytes; a first size of 0 and of 70,000; a missing run
folder; a property test that random bytes cut at random points give the same joined text
as one `String(decoding:)` of the whole (the random test at line 258 checks only that
lines parse, and uses an unseeded generator, so a failure cannot be replayed).

## 3. Sleep watch and pause reasons

### Findings

**3.1 High. One pause or resume that hangs holds the pause turn for ever.**
`daemon/aviaryd/VM/VMManager.swift:1198-1227` (`pauseAll`), `:1236-1265` (`resumeAll`),
`:1268-1289` (`each`), `:1291-1305` (the turn).
`each` waits for every driver in a task group, and a task group cannot leave a child
behind. `pauseAll` keeps the turn until all of them return, and it writes the pause reasons
only after that (line 1221). The sleep itself is still allowed at 20 seconds, so the Mac
does not stall. But this is the builder's doubt, and it is real:

Sequence: two VMs; the driver pause of VM 1 never returns; VM 2 pauses. Sleep is allowed at
the limit. On wake, `resumeAll(.sleep)` waits for the turn and never gets it.
- VM 2 stays frozen for good. Its `pauseReasons` is empty, so `pausedVMs` and the run state
  say it runs, `stop` asks a frozen guest and waits out the grace, and its heartbeat is not
  reset.
- `SleepWatch.run` is stuck in `didWake`, so no later sleep is handled: every later
  `willSleep` sits in the stream unacknowledged and the Mac waits out its own 30 seconds
  each time.
- `DiskWatch.check` waits for the turn too, so the disk watch is dead: no pause below 2 GB.
- Only a daemon restart clears it. A hung `resume` does the same.

Fix: give each driver call its own time limit (a named constant under the 20 seconds),
raced with unstructured tasks the way `SleepWatch.willSleep` does, and count a call that
passed it as failed. Record the reason per VM as its own pause returns, not after the
whole group. A pause that lands late then needs a matching resume.

**3.2 Medium. A resume that fails after a wake is not tried again.**
`VMManager.swift:1247-1252`, `daemon/aviaryd/VM/SleepWatch.swift:153-157`.
The VM keeps the reason `sleep` and stays paused. `didWake` reports the failure and ends.
Nothing calls `resumeAll(.sleep)` again until the next wake after the next sleep, so the
run stays Paused for hours on an awake Mac. The disk side has the same gap (it was there
before this change): `DiskWatch.check` clears `pausedForDisk` before the resume
(`DiskWatch.swift:66`), so a failed disk resume is not tried again either.
Sequence: wake; `driver.resume()` throws once (for example the framework is still busy).
Fix: when `change.failed` is not empty, `SleepWatch` tries `resumeAll(.sleep)` again a few
times with a pause between (named constants), then reports. `DiskWatch` keeps
`pausedForDisk` true while any resume failed.

**3.3 Medium. A sleep notice that arrives around shutdown of the watch is never acknowledged.**
`SleepWatch.swift:97-104`, `:244-247`, `:249-260`, `:262-270`.
Three paths lose the `IOAllowPowerChange`:
- `run` is cancelled while a `willSleep` waits in the stream: the loop ends and the token
  is dropped.
- A `systemWillSleep` callback runs after `stop()` reset the state: `handler` is nil (line
  269) and nothing answers.
- `willSleep` finishes after `stop()`: `acknowledgeSleep` sees `rootPort == 0` (line 246).
Each costs the Mac its own 30 second wait, unless the process exits first. It needs a
shutdown at the moment of sleep, so it is rare.
Fix: the source keeps the set of tokens not yet answered and answers them all in `stop()`
before it closes the port; `deliver` answers at once when there is no handler.

**3.4 Low. `stop()` tears IOKit objects down from another thread while the run loop thread may be in the callback.**
`SleepWatch.swift:249-260`.
`CFRunLoopStop` returns at once; `IODeregisterForSystemPower`, `IOServiceClose` and
`IONotificationPortDestroy` then run on the caller's thread, possibly while `deliver` is
between its state read and `IOAllowPowerChange(root, ...)` on a port that is now closed.
The object lifetime itself is safe (the thread holds `self` until the run loop returns, and
the callback takes it unretained).
Fix: do the teardown on the watch thread after `CFRunLoopRun()` returns, and have `stop()`
only stop the run loop and wait for the thread.

**3.5 Low. The 20 second limit has no backstop outside Swift concurrency.**
`SleepWatch.swift:132-146`.
The limit is a task on the shared pool. If the pool is starved (blocking calls elsewhere in
the daemon), the answer comes late and the Mac waits up to its own 30 seconds.
Fix: optional hard backstop in `SystemPowerSource`: a run loop timer on the watch thread
that answers a token still open after about 25 seconds.

**3.6 Low. A VM that is starting or stopping at the moment of sleep is not paused.**
`VMManager.swift:1203`.
`pauseAll` takes only entries with `started` and no `finishTask`. A VM in boot when the
notice arrives runs into the sleep unpaused; T5 says "every VM". The heartbeat clock is a
suspending clock, so the sleep is not read as silence.
Fix: accept and record it in the ruling, or have `start` apply the standing reasons when
the VM reaches `started`.

**3.7 Low. The `paused` message names only the first reason.**
`VMManager.swift:1204-1206`, `:1224`.
Sequence: sleep pauses a VM (message "going to sleep"), the disk falls below 2 GB, the Mac
wakes. The VM stays paused for disk, but the only event said sleep and no new event is
sent. The person sees the wrong cause on an awake Mac.
Fix: send an event (or expose `pauseReasons`) when the set changes while it stays non-empty.

**3.8 Low. `start` called twice leaks the first thread and registration.**
`SleepWatch.swift:210-242`. The second call overwrites the state. Fix: refuse a second
`start` while `rootPort != 0`.

### Checked and found right

- Acknowledge within the limit on the normal paths: `willSleep` answers exactly once, when
  the pauses end or when the timer ends, whichever is first (`ResumeOnce`). A clock that
  throws answers at once. `canSystemSleep` is allowed immediately (line 267). The message
  numbers match `IOMessage.h` (0xE0000270, 0xE0000280, 0xE0000300). The token is the
  callback argument as an integer.
- A wake does not resume a VM paused for disk: `resumeAll(.sleep)` resumes only entries
  left with an empty set. The reverse holds for a disk recovery during a pause for sleep.
- Disk pause against sleep pause: `pauseAll` and `resumeAll` take turns first come first
  served, so a wake cannot run between a pause and the recording of its reason, and a VM is
  not paused twice at the driver.
- A pause that fails: reported as `cleanupFailed`, the VM gains no reason and is not
  resumed on wake.
- The heartbeat is reset only for VMs that really resume; `pausedSince` and `pausedTotal`
  span the whole pause across reasons.
- Events are handled in order through one stream; `run` stops the source on cancel.

### Would the tests catch a removed guard?

- Yes: the answer at the limit (hang test), the answer after normal pauses, the reason
  sets in both orders, the wake that leaves a disk pause alone, a failed pause, two sleeps,
  a wake without a sleep, the heartbeat reset. Removing the turn would most likely fail the
  hang test (the wake would find no reasons), but that depends on timing.
- No: a failed resume (no fake fails `resume`), a wake while a pause is still hung (the
  test opens the gate before the wake, `SleepWatchTests.swift:229`), a disk check during a
  hung pause, a pending `willSleep` at cancel, a `stop` of a VM during `pauseAll`.
- The live source has no test, as the task allows; findings 3.3, 3.4 and 3.8 are all in it.

Missing tests: resume fails once then works (3.2); wake and disk check while a pause never
returns (3.1); cancel `run` with a `willSleep` queued and expect the token answered (3.3);
`stop(id)` while `pauseAll` waits on that VM; a VM started while the reason `sleep` stands.
