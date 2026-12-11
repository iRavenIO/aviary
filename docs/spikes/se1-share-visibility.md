# SE-1: does the VM see a file changed on the Mac at once

Date: 11 December 2026. Plan: `docs/plans/next-version-plan.md`, stage E. Scenario:
`se1-share-visibility` (`tests/integration/runner/RunShareVisibilityScenario.swift`).

## Result

The guest sees every change in the share within a few milliseconds, with no stale content.

| Case | Seen | Time |
| --- | --- | --- |
| A file changed in place, read by path | yes | 25 ms |
| A file open in the guest, changed in place | yes | at once |
| A new file | yes | 24 ms |
| A file replaced by rename, read by path | yes | 52 ms |

After a rename, a descriptor that was opened before reads nothing; a new open reads the new file.
This is normal for a rename.

Decision: the writer of task E3 replaces a file by rename (atomic), as planned.
