# ADR 0026: a live copy of the project folder

Status: accepted.

## Context

On a Mac `--fs direct` lets the agent work on the project folder itself. A run on a cluster has its own volume, and the changes
come back at the end for a review. Some people want the folder on the Mac to be the real one while the run goes on, for example
to have it open in an editor.

## Decision

1. **A copy on each side, and no mount.** The run works on its fast volume. Each change goes to the other side within seconds.
   At 20 ms to the cluster a look at 10,000 files through a mount takes more than three minutes, and a pod would need rights that a
   run does not get.
2. **The Mac decides.** The program in the box lists its files, gives one, takes one and deletes one, each time only when the
   file there is still the one that the Mac expects. It never says what the Mac has to do. What it sends is hostile input.
3. **Three lists.** The Mac compares its folder, the folder in the box and the list of what both had in common last. A file that
   changed on one side goes to the other. One that changed on both is a conflict.
4. **Looks, and no watchers.** Both sides read the names, sizes and times of all files every one to four seconds, and read a file only
   when one of these changed. Events of the system get lost under load, and then a look is needed anyway.
5. **`.git` is one thing.** It goes over as a whole, when it did not change between two looks and no lock of Git lies in it. The new folder is
   made beside the old one and takes its place in one step.
6. **It goes over the channel `files` of [the Mac line](0025-the-mac-line.md).** The program of the run starts when the first copy is there, and the run
   ends when the last changes are on the Mac.
7. **The person keeps what was there.** Before the run changes a file, its version goes into a state folder outside of the project, and
   one command brings it back. A conflict waits for the person, and the version of the run is kept there too. What one side wrote
   wins over a deletion on the other.
8. **It is `run.filesystem.mode: direct`.** A policy that forbids `direct` forbids this too. It is off by default.

## What the person loses by a copy

- For some seconds the two sides differ. A file that both change in this time is a conflict, which a mount would not have.
- What the run wrote while the line was broken is lost when the run itself is lost.
- Each change sends the whole file.

## What a run cannot do

| It tries | What happens |
|---|---|
| A name or a link that leads out of the folder | Each folder on the way is opened from the one before it and follows no link. A link with a target outside is not taken |
| A race while a file is written | The new file takes the place of the old one in one step. Then the old one is compared; when it was another, the step is taken back |
| A file that has a secret, or that the project leaves out | The Mac does not send it, and does not take one with such a name |
| Settings of Git that run a program on the Mac | `config`, `hooks`, the links to other repositories and a `.git` that is a file are never taken from the run |
| Files that start a program on the Mac, such as `.vscode`, `.envrc`, `.husky` and the settings of an agent | Each waits for the person, as a file that both sides changed. They are those that the Direct mount protects |
| Many deletions | More than 100 in a minute, or more than half of the files, wait for the person |
| Two names that are one name on the Mac | The second one is not taken, and the person is told |
| To fill the disk of the Mac | It takes 20 GiB from one run, 4 GiB in one file and 500,000 files at most |

It can change each other file of the project, a `Makefile` too. So it is for an agent that the person trusts, as `--fs direct` is, and the
person gets the same warning.

## What was not chosen

- **A mount** (NFS, SMB, FUSE). See above. A trial at the level `vm` may come later.
- **A finished program for this.** Each that we looked at trusts both ends, or has a server of its own.
- **The box decides.** Then a run could say what the Mac deletes.
