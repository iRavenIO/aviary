# M4 review C: the changes API, H35 and the Review clients

Independent review of the uncommitted wave C work, by reading only. Nothing was built, run or
booted. Every finding below was found by reading the code at the line given.

## Findings

| Id | Severity | File:line | What is wrong | Failing case | Suggested fix |
|----|----------|-----------|---------------|--------------|---------------|
| C-1 | Medium | daemon/aviaryd/Workspace/ProjectCreation.swift:100, used by daemon/aviaryd/Changes/Service/ChangeServiceWrites.swift:48 and :82 | By reading: H35 refreshes the project's identity from whatever folder sits at the stored path when any run starts, and apply checks against the project's identity, not the identity the run was made from. Every older run's pending change set then targets the new folder. H17 guards modified and deleted rows, but an added row has base "absent", so it is written into the new folder without a conflict. | Run R1 on repo X at `~/code/app` leaves a pending change set. The person renames the folder to `~/code/app-old`, clones an unrelated repo Y to `~/code/app` and starts any run there. Apply on R1 now creates all of R1's added files inside repo Y, and writes R1's modified files where Y happens to hold the same base content. | Record the folder identity on the run row at run start and make apply, Undo and resume compare against that run's identity, refusing with a clear message when the project folder was replaced since the run. |
| C-2 | Medium | apps/Aviary/Core/Sources/ReviewModel.swift:345-348 | By reading: after Undo the selection is reset to every default-tickable pending row, not only the rows the Undo made pending again. Rows the person had deliberately left unticked before the undone apply come back ticked. The comment at line 346 says the opposite. | 10 pending rows. The person unticks 3 (say a lockfile and two configs) and applies the other 7, then clicks Undo. All 10 rows are now ticked; the next Apply writes the 3 rows the person had chosen to leave out. | Keep the earlier selection and add only the paths whose decision went from `applied` to `pending` in this Undo (compare rows before and after `loadRows`). |
| C-3 | Low | daemon/aviaryd/Changes/Service/ChangeServiceWrites.swift:52 and :235 | By reading: the claim is per project root, but the interrupted check is per run. An interrupted apply of run A does not stop an apply of run B on the same project. | Run A's apply is cut short half way (some files written, `.aviary-tmp-` files left). Run B applies to the same project; its planner reads A's partial state as the person's files. A later Finish of A then classifies B's writes as foreign and leaves A's rows pending. | In `refuseInterrupted`, refuse while any run of the same project (same `projectId`) has an interrupted apply. |
| C-4 | Low | daemon/aviaryd/Changes/Service/ChangeServiceWrites.swift:99 and :244-247 | By reading: when the engine finished and `recordApply` then fails, the client gets an error, the files are written, the journal is complete and no `applies` row exists. Until the daemon restarts, the rows stay pending and `latestApply` names the previous apply. | Apply 2 writes its files, then the database write fails (disk full). The window shows the rows as pending and offers Undo for apply 1, so Undo reverses an apply that is not the latest, against H23. | After a failed record, run the unrecorded-apply rebuild for that run before the next write on it (for example inside `refuseInterrupted`), or retry the record once. |
| C-5 | Low | daemon/aviaryd/Changes/Apply/ApplyEngine.swift:435-439, with ChangeServiceWrites.swift:235 | By reading: after an H35 refresh, Undo and resume of an apply made on the earlier folder fail with "The apply journal is damaged", which is not true. An interrupted apply of the earlier folder can then never be settled, and `refuseInterrupted` blocks every apply, Undo and discard of that run for ever. | A crash interrupts an apply; the person deletes and re-clones the project and starts a new run. The old run's Review offers Finish and Undo; both report a damaged journal, and Discard is refused. | Report "the project folder was replaced since this apply" and let the person set such an interrupted apply aside, so the run's change set is usable again. |
| C-6 | Low | daemon/aviaryd/Changes/Service/ChangeService.swift:81-111; ApplyEngine.swift:211 and :232 | By reading: a journal that reads as damaged is neither logged at daemon start nor shown in the change set. Only `.interrupted` and `.complete` journals are looked at. | A journal gets a bad line after some operations were done (disk fault, partial copy of the data folder). The project is partly changed and nothing tells the person; the apply folder is skipped silently. | Log each damaged apply folder in `start()` and add it to the change set summary so the window can say the project may be partly changed. |
| C-7 | Low | apps/Aviary/Core/Sources/ReviewModel.swift:437, :463, :471, :475; daemon/aviaryd/Changes/Service/ChangeServiceSupport.swift:165 | By reading: the window shows `row.reason`, `result.error.message` and the kept-file reasons without `ReviewText.safe`. These texts embed raw guest file names (the `SafeFSError` descriptions such as `hashMismatch`, `collision`, `changed`, `strandedAside`). A refused row's reason is `String(describing: refusal)`, a Swift debug form. H15 requires hidden characters to show as markers. | A rollback caused by a file named with U+202E shows the reordered name in "Stopped at ..." and in the details line, next to the escaped row path, so the two disagree. A `strandedAside` message tells the person to rename a file whose shown name is not its real name. | Pass every daemon-made text through `ReviewText.safe` in `outcome`, and map `PlanRefusal` to a plain sentence in the daemon instead of `String(describing:)`. |
| C-8 | Low | shared/AviaryKit/Sources/AviaryKit/XPC/ChangeTypes.swift:350-359 | By reading: `ChangePathDisplay.display` turns a hidden character into the text `\u{...}` but leaves a literal backslash as it is, so the display form is ambiguous. | The agent creates `a\u{202E}b` (a real control character) and a second file whose name is the literal text `a\u{202E}b`. Both rows show the same name in the window and in error messages. | Escape a literal backslash as `\\` in `display`. |

## Checked and found sound

- Untrusted ids and paths. Run ids must parse as `run_` plus a ULID and be found in the database
  before any folder is built from them; change set and apply ids are restricted to
  `[a-z0-9-]` and are only compared with database rows and journal contents, never used in a
  path. Every selection, resolution key, `after` and `fileDiff` path is only ever matched against
  a row of the run's own change set, by SQL parameters; another run's change set or apply is
  answered as unknown. Row paths are checked again with `RelativePath` before planning and
  before a diff. Sizes and counts are capped (64 MiB, 200,000 selections, page 1 to 5,000).
- Serialisation. `claim` is synchronous on the actor, every write claims before its first
  `await` that matters and releases in `defer`, so no error path leaks a claim. Apply, Undo,
  resume and discard share the root key; in-flight apply folders are hidden from the
  interrupted listing by `activeFolders`.
- Daemon start. `start()` runs before the listener opens, lists interrupted applies and records
  complete journals with no row; a missing or unreadable `applies` folder, a non-numeric name or
  a bad `rows.json` is skipped or logged, never fatal.
- The progress wrapper of `ApplyFaults.stop` calls the inner hook and returns its value, so it
  cannot drop a stop. In production `DaemonAPI` calls `apply` without a progress, so the
  wrapper is not used yet.
- H35 symlink swap. `ProjectRoot.find` resolves links with `realpath`, so a link at the stored
  path yields a different path and a different project record; the engine still compares the
  root with the forbidden folders and walks with `O_NOFOLLOW`.
- `ReviewURL.parse` refuses any other scheme or host, a user, port, query, fragment, extra
  segment or percent escape, and accepts only `[A-Za-z0-9_-]`, at most 64 bytes. The URL only
  opens a window; it never applies anything. The CLI opens the URL with `/usr/bin/open` and an
  argument array (no shell), percent-encodes the id and prints daemon text through `SafeText`.
- The Review views show guest names with `Text(verbatim:)`, so no markdown or links.
