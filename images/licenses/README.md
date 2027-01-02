# licenses

The licences of the agents that an image for everybody may hold. `images/prepare.py --public` takes an agent only when its folder here has
a `LICENSE`.

## What is here

| Folder | Agent |
|---|---|
| [`codex/`](codex/README.md) | Codex, under Apache 2.0 |

The name of a folder is the id of the agent's definition in `apps/Aviary/Resources/agents`. Claude Code has no folder: its licence does not
let others give it on.

## How to add one

1. Read the licence of the release that is pinned. It must allow everybody to give the program on.
2. Copy its `LICENSE`, and its `NOTICE` when there is one, into a folder with the agent's id.
3. Run the tests: `python3 -I images/test_build.py AgentsTests`

## Depends on / used by

Used by [`images/prepare.py`](../README.md), which puts both files into the image under `/usr/share/licenses/<id>/`.
