# A live copy of a project folder

A run on a cluster normally works on a copy, and you review its changes at the end. With a live copy the folder on your Mac is the
real one: the changes of the run come to it while the run works, and yours go to the run. It is for an agent that you trust, as
`--fs direct` is for a run on the Mac.

It is a preview. Use it with the command [`aviary-run`](../go/client/cmd/aviary-run/README.md), or in the app: in New Run choose a
cluster under "Runs on", then "The folder itself, live" under "Files". The page of the run says when files wait for your choice.

## Use it

Make the run with the folder, and hold the line:

```sh
aviary-run create --place place.json --agent claude-code --terminal --live ~/project --line run.line
aviary-run line --place place.json run.line
```

The agent starts when the first copy is there. Keep the second command running: when this Mac is away for 30 seconds the run stands
still, and it goes on when the line is back.

| You want to | Command |
|---|---|
| See how far it is, and what stays on its side | `aviary-run files run.line` |
| Take the version of the run where both sides changed a file | `aviary-run files --choose run run.line path/to/file` |
| Keep your own version | `aviary-run files --choose mac run.line path/to/file` |
| Allow the many deletions that wait, or bring the files back | the same, without a path |
| Have the folder again as it was before the run changed it | stop the line, then `aviary-run files --undo run.line` |

`--undo` leaves each file that you changed after the run did, and names it.

## What goes over

- Files with their rights, folders and links, within five seconds. A file that is still being written goes when it is done, and after
  four seconds at the latest.
- `.git` as one thing, when no command of Git works in it. Your `config` and `hooks` stay as they are. The run gets the addresses of your
  remotes without a name or a password in them.

## What stays on its side

- Files that often hold a secret, such as `.env`, `*.pem` and `id_ed25519`, and an `.npmrc`, `.pypirc` or `.yarnrc.yml` with a token.
- What a build makes: `node_modules`, `.venv`, `venv`, `target`, `.gradle`, `DerivedData`, `__pycache__` and `.pytest_cache`.
- What you name with `--leave`, once for each name.
- Links out of the folder, and a file over 4 GiB.

## When both sides change something

- **One side changed a file:** the other one gets it.
- **Both changed the same file:** each side keeps its own version, and the file waits for you. The version of the run is also in the folder
  `run.line.files/from-the-run`.
- **One side deleted a file that the other one changed:** the changed file stays.
- **The run changed a file that starts a program on your Mac,** such as `.vscode`, `.envrc`, `.husky`, `.gitattributes` or the settings of an
  agent: it waits for you. Look at it before you take it.
- **More than 100 deletions in a minute, or more than half of all files:** they wait for you. So does each deletion of `.git`.

## When something breaks

A line that breaks loses nothing: both sides are compared again when it is back. When the run ends while this Mac is away, it waits five
minutes. After that the last changes are in its result: `aviary-run result <run>`.

Two runs cannot have one folder at a time.

## How fast it is

Measured on a Mac with an M chip, with both folders on its disk: 50,000 files of 2 kB go over in 21 seconds, and a look at all of them
takes 0.3 seconds. Your line to the cluster adds to the first number. Every changed file goes as a whole.

## Forbid it

`run.filesystem.mode` is `direct` for such a run. A [policy](policy.md) that allows only `isolated` forbids it. Why it is a copy and not a
mount is in [ADR 0026](adr/0026-a-live-copy-of-the-project-folder.md).
