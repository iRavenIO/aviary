# ADR 0023: checkpoints of a run on a cluster

Status: accepted.

## Context

The files of a run on a cluster are in the memory or on the disk of one node. Until now they came out at the end only. When
the node of the machine died, all work of the run was gone. On a Mac this cannot happen: the VM keeps its disk.

## Decision

1. **While the program runs, its changes go to the core every five minutes.** The keeper asks the guest for the changes
   against the base, as at the end of the run. Only the part `changes` is made, not the patch: it says the same and would cost
   the same again. A run that did not ask for its changes has no checkpoint.
2. **The program is never stopped for it.** The guest reads the files with the rights of the program, beside it. So the files of
   a checkpoint are not all from one moment. Each file is as it was when it was read.
   - A file that grows, such as a log, is sent as long as it was when the list was made.
   - A file that shrinks or goes away while it is read spoils the try. There are three tries, ten seconds apart.
3. **Reading takes at most a twentieth of the time.** When a checkpoint took a minute, the next begins after 19 minutes.
4. **The core keeps the last one only,** as a file of the kind `result` with the name `checkpoint/` and the time. The next takes its
   place in one step, so there is always a whole one. The changes of the end take its place too.
5. **A checkpoint never ends or cuts a run.** The most is 256 MiB, and the files and records of the run must leave half of its
   quota free. Otherwise the core refuses it and keeps the one before. A checkpoint that was not kept is a line in the
   record with the reason.
6. **When the changes did not come at the end, the last checkpoint is the part `changes` of the result.** The result is then not
   `complete`, and the part has the member `checkpoint` with its time. `aviary-run result` says it in words. Before the end of
   the run nobody gets it.
7. **A keeper that comes after a lost one writes a `loss`** before the end: what the lost one had written and not sent is gone.
   Nobody can say whether there was any, so it is one `batch`, from the newest record on.

## What it costs

Measured with `go test -bench Checkpoint` in `guest/linux/internal/podfiles` on a Mac with an Apple chip, for a folder of 20,000
files with 512 MiB, of which 10 had changed: 3.4 seconds for each checkpoint. The whole folder is read each time, since
neither the size nor the time of a file proves that it did not change. On a slow volume it is more; rule 3 then makes them rarer.

When nothing changed since the last checkpoint, nothing is sent.

## What it does not do

- It is no snapshot. A database that a program writes can be in the middle of a change. Only the program could prevent that.
- The outputs that a run names are not in it, and nothing outside the workspace.
- It was not tried on a cluster with a lost node. The test with containers kills the machine.
- The end `paused`, for a program that waits for a person, is a task of its own.

## Alternatives

- **Stop the program for the time of the copy.** Then a big folder would stop it for seconds every few minutes, and a
  program with a clock or a connection notices.
- **A snapshot of the volume.** It needs a storage driver that can do it, and the machine has an `emptyDir`.
- **Count a checkpoint beside the quota.** Then the administrator's promise about the disk of the core would not hold.
