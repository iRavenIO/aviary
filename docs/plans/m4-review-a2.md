# M4 review A, second pass: the SafeFS fix for A-1, A-3 and A-10

Findings: 0 High, 3 Medium, 6 Low.

Scope: only the fix. Read in full: `daemon/aviaryd/Changes/SafeFS/AtomicWrite.swift`,
`ProjectRoot.swift`, `SafeFSError.swift` and
`daemon/aviaryd/Changes/Tests/AviaryChangesTests/SafeFSReviewFixTests.swift`. Read in part:
`Journal/RecoveryClassifier.swift`, `Journal/JournalRecord.swift`, `SafeFSWriteTests.swift` and
rulings H17, H19 and H21. Nothing was built or run, so every finding is by reading. The code
before the fix is not in git (the folder is untracked), so "fails without the fix" is judged
against the old behaviour as review A describes it.

Short answers to the questions:

- Bytes of another program destroyed: no path found, except writes through a descriptor that
  was already open (A2-4). Bytes hidden under a temporary name while the call reports that the
  file was left alone: yes (A2-1, A2-2).
- Target missing with only a `.aviary-tmp-` file and no error that names it: yes, after a failed
  move back (A2-1) and after a crash (A2-3).
- Temporary name as a symlink, or swapped: nothing is followed and nothing outside the parent
  folder is reached. A swap can only be done by a program that can already write the folder.
- Wrong final mode: none found.
- `FolderNames`: it can miss a collision in a race (A2-6), but no overwrite follows from it.
- Tests: they fail without the fix, but they do not cover the failure paths (A2-9).

| ID | Severity | Where (path:line) | What goes wrong | Suggested fix |
|---|---|---|---|---|
| A2-1 | Medium | `daemon/aviaryd/Changes/SafeFS/ProjectRoot.swift:428-431` (delete, move back); `AtomicWrite.swift:157-158` (`swapBack`); `SafeFSError.swift:127` | The result of the move back is thrown away (`_ = renameatx_np(...)`), and `swapBack` returns without a word when its rename fails. The caller gets only the first error. Delete: if a new file took the name in the meantime (`EEXIST`), or the rename fails for any other reason (`EIO`, `EACCES`, `ENOSPC`), the person's file stays under `.aviary-tmp-<hex>`. In the second case the name is missing. Replace: if the swap back fails (for example the name was removed, `ENOENT`), the old file stays under the temporary name and the name holds the agent's content or nothing, while the call reports a failure. In every case the error does not name the temporary file, and the text of `changed` says "it was left as it is", which is then false. The doc comment of `unlinkFile` (line 384) admits the `EEXIST` case but nothing reports it. | Check the result of both renames. Add an error case that carries the path and the temporary name, for example `strandedAside(path:aside:)`, with a message that tells the person where the file is. Throw it in place of the first error (keep the first error as its cause). Map it to `conflict`. Add a test for each: a file created under the name before the move back, and the name removed before the swap back. |
| A2-2 | Medium | `AtomicWrite.swift:149-151` and `:157-165` (`finishSwap`, `swapBack`) | The swap back does not check what the name holds. Between the first swap and the swap back another program can save over the name (it replaces the agent's new file). This window is as long as the hash of the old file and the whole `preserve` copy, so seconds for a large file. The swap back then puts the older file under the name and the newest save under `.aviary-tmp-<hex>`. The code sees that the file under the temporary name is not its own and leaves it there, which avoids a deletion, but the person now sees an old version under the name, the newest save is in a hidden file, and the error does not name it. | Before the swap back, compare the name with `ours` (`fstatat`, device and inode). If the name no longer holds our file, do not swap: leave the name alone and report the old file under its temporary name with the error of A2-1. After a swap back, if the temporary name does not hold our file, swap again to undo and report in the same way. Add a test with a save at `.unlink` or inside `preserve`. |
| A2-3 | Medium | `ProjectRoot.swift:410-427` (delete); `AtomicWrite.swift:86-94` and `:140-148` (replace); `Journal/RecoveryClassifier.swift:27-33`; `Journal/JournalRecord.swift:81-85` | The fix changed the order of H19. H19 says a deletion copies Y into `pre/` first and then unlinks. Now the file leaves its name first and `preserve` runs afterwards. A crash or a kill between the rename and the end of `preserve` leaves: for a delete, the name absent, no complete copy in `pre/`, and the person's file only under `.aviary-tmp-<hex>`; for a replace, the agent's content under the name, no complete copy in `pre/`, and the old file under the temporary name. The classifier reads "absent" or "equals after" as done, so recovery sees a finished operation and Undo has nothing to restore. The journal cannot know the name: `atomicWrite` and `unlinkFile` choose it themselves and neither take nor return it, and `tempName` is allowed on `write` only. The journal comment also says recovery may remove a regular file with the recorded temporary name. After a swap that file is the person's old file, so that rule would delete it. | Keep the H19 order: copy to `pre/` by name first, then move aside or swap, then check on the descriptor that the hash equals the hash of the copy in `pre/`, then unlink. Then at every moment either the name holds the file or `pre/` holds a full, checked copy. Let the caller pass the temporary name in (or get it back before the rename) and record it for `delete` as well as `write`. Change the recovery rule: remove a temporary file only when its hash equals the operation's "after"; when it equals "before", move it back with `RENAME_EXCL` or list it. Record the change of order in an amendment if it stays. |
| A2-4 | Low | `ProjectRoot.swift:420-427`; `AtomicWrite.swift:141-148`; `ProjectRoot.swift:383-384` (doc comment) | A program that already holds the file open for writing can write between the hash and the `unlinkat`. Those bytes go to the file that is then unlinked, and `pre/` holds the content from before them. No rename can close this. The doc comment "never touched" is true for a save by name, not for this case. | Record the limit in an amendment and in `docs/owner-test-plan.md`. Narrow the comment to saves by name. Optional: hash again on the descriptor right before the `unlinkat`. |
| A2-5 | Low | `AtomicWrite.swift:86-94`; `ProjectRoot.swift:412-423` | The check now needs the change to be made first. On a mismatch, the agent's content is under the real name until the swap back (replace), or the name is missing until the move back (delete). A file watcher, a build, a sync client or an editor can see that state and react to it. `atomicWrite` itself makes no hash check by name before the swap; only `fstatat` runs. | Hash by name right before the swap or the move aside (H17 asks for this) and stop there on a mismatch, so the swap only runs when a mismatch is already unlikely. Keep the check on the descriptor as the final one. |
| A2-6 | Low | `ProjectRoot.swift:622-636` (`FolderNames.update`), `:587` | After its own change the cache takes the folder's current times as its new stamp. If another program added a name between that change and the `fstat` in `update`, its change is taken into the stamp and the cache stays in use without the new name. A volume with coarse times (one second on HFS+) widens this to any change in the same tick. The cache then misses a name that folds to the same key. No overwrite follows: a new file is placed with `RENAME_EXCL`, and `checkStoredName` (line 257) still catches the case on a volume that folds names. The effect is limited to a case-sensitive volume, where two names that fold alike can both come to exist, against H20. | Record it as a known limit of the cache, or list the folder again when the times seen before the operation differ from the cached stamp and once more at the end of the apply. Do not let any overwrite protection depend on the cache. |
| A2-7 | Low | `AtomicWrite.swift:86`, `:121`, `:126-130`; `ProjectRoot.swift:412-417` | There is no path for a volume that does not support `RENAME_SWAP` or `RENAME_EXCL` (`renameatx_np` then fails with `ENOTSUP`). Every delete and replace on such a volume fails with a `system` error, which maps to `internal`, and the two paths name the call differently ("renameat" and "renameatx_np"). Nothing is lost. Not run: no such volume was at hand. | Check the volume once when the root is opened (`VOL_CAP_INT_RENAME_SWAP`, `VOL_CAP_INT_RENAME_EXCL`) and refuse the apply with a clear message. Add a line to the owner test plan. |
| A2-8 | Low | `AtomicWrite.swift:198-204` | Each cloned write now reads the source and the clone in full to compare SHA-256. `copyOut` hashes its source and its copy as well. For large files this removes most of the time a clone saves. It is the price of opening the clone by name. | Accept and note it in the plan, or skip the clone above a size where a plain copy into a file made with `O_EXCL` costs the same and needs no second read. |
| A2-9 | Low | `daemon/aviaryd/Changes/Tests/AviaryChangesTests/SafeFSReviewFixTests.swift:113-190` | The tests cover a save before the rename and a failing `preserve`. No test covers: a name taken again before the move back (`EEXIST`), a failed or wrong swap back, a save that arrives after the move aside, or what is left after a stop between the rename and the unlink. These are the paths of A2-1, A2-2 and A2-3. | Add one test for each path. The `fault` hook at `.unlink` and the `preserve` closure are the places to make the other program's change. |

## Checked and found sound

- No symlink is followed. Every call takes the parent descriptor: `renameatx_np` moves a link
  itself, `openat` uses `O_NOFOLLOW` and `O_NONBLOCK`, `fstatat` uses `AT_SYMLINK_NOFOLLOW`, and
  `unlinkat` removes the entry, not its target. A link, folder or special file that arrives under
  the temporary name gives `changed` and is moved back unopened or unread.
- The check and the act are on one file: the hash, the type and the link count are read from the
  descriptor of the file that the rename moved, and `preserve` gets the same descriptor.
  `copyOut` on that descriptor checks the hash of the source and of the copy.
- A program that swaps the temporary name must be able to write the folder, so it could change
  the target directly. A swap gains it nothing: on a mismatch the file found is moved back, not
  removed.
- `swapBack` removes the temporary name only when its device and inode are those of the open
  descriptor `ours`. The descriptor stays open, so the inode number cannot be used again in the
  meantime. A file of the person is never unlinked on this path.
- The flag `made` is cleared right after the swap, so the `catch` in `atomicWrite` cannot unlink
  the old file. When the swap fails with `ENOENT`, `made` is still true and the new file is
  removed.
- Modes. The old file is never given a new mode; after a swap back or a move back it keeps its
  own (the test at line 181 checks 0640). The new file gets `mode & 0o777` by `fchmod` before the
  rename on every path. A source with setuid, setgid or sticky bits is never cloned; the copy
  starts at 0600. The 0600 step applies only to the temporary clone, and every error path after
  it unlinks that file. In the clone path the compare comes first and the 0600 step second; that
  order is harmless.
- Clone check: the file opened by name must be a regular file with one link and the same size and
  SHA-256 as the source. The planted file in the test has the same size as the source, so the
  test exercises the hash and not only the size.
- `FolderNames` on the normal path: the stamp is read before the listing, so a change during a
  listing forces a new one; a failed operation does not refresh the stamp, so the next call lists
  again; a removed folder is forgotten by identity.
- Tests fail without the fix. With check and act by name, the delete and replace race tests would
  see no error and would lose "editor"; `cloneSwappedBeforeTheReopenIsRefused` would find the
  planted file under `n`; `sourceWithSetuidIsCopiedNotCloned` would see `cloned` true; the
  read-only source tests would fail at the open with `EACCES`. For the delete tests the hook
  fires at `.rename`, a step the old delete did not have by the description in review A; the
  test still fails there, because no error is thrown.
