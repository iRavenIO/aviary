# Plan: the shared project folder (group W)

Owner's request (15 December 2026): when a run is started from the terminal, the VM must work
in the project folder itself, not in a copy. The person and the agent change the same files at
the same time; a commit made in the VM is a commit in the same repository on the Mac. Writes
that need permission raise a request that opens by itself from the Aviary icon in the menu bar,
with the details, the buttons, the run (session) and the path.

Status: approved by the owner on 15 December 2026 ("hamaro plan kon va anjam bede ssh ro ham
anjam bede bades"): build all of it, then group S. The managing session decides open points
from this plan and records them here.

## 1. What changes for the person

- A new workspace mode, `shared`, next to today's `copy`. In `shared` the run's VM mounts the
  project folder read and write (virtiofs). No first copy, no Review list, no Apply: every
  change is on the Mac at once, and every change of the person is in the VM at once.
- Chosen per run (`aviary run --workspace shared`, and a choice in the New Run sheet) and per
  project (a project setting "Always shared"). The default stays `copy`.
- A small set of protected paths stays read-only in the VM (section 3). A write to one of them
  fails; the agent asks for it in words, and the person answers in the request panel.
- When any access request opens, a panel opens by itself under the Aviary icon (section 4),
  also when the run was started in a terminal and the app is in the background.

## 2. What the person gives up (stated in the app and in the guide)

`copy` keeps every change behind Review and Undo. `shared` does not:

- No Review, no Apply, no Undo. Version control is the only way back.
- The agent can change any file that is not protected, at once. Code that the person later runs
  on the Mac (tests, scripts, `package.json` scripts, a `Makefile`) can contain what the agent
  wrote. The protected list closes only the files that run by themselves.
- A symbolic link written by the agent is a real link on the Mac. Mac tools that follow it read
  the link's target on the Mac. Aviary's own code never follows links in the shared folder.

The New Run sheet and `aviary run --workspace shared` show this once per project, and the
person confirms it (the confirmation is kept in the project's settings).

## 3. Protected paths

Mounted read-only over the share by root in the VM, before the agent starts. The agent's user
cannot remove a mount. Default list (relative to the project folder; a path that does not
exist is protected when it is created, by protecting its parent folder entry):

- `.git/hooks/`, `.git/config`, `.git/info/`, `.gitmodules`
- `.envrc` (direnv runs it)
- `.vscode/`, `.idea/`, `.zed/`, `.fleet/`
- `.claude/` (it holds hooks that run on the Mac)
- `.husky/`, `.pre-commit-config.yaml`, `.lefthook.yml`, `lefthook.yml`
- `.devcontainer/`, `.tool-versions`, `.mise.toml`, `mise.toml`

Not protected, because they are data or text that nothing runs by itself: `.env*` files,
`CLAUDE.md`, `.nvmrc`.

The project setting can add paths; it cannot remove `.git/hooks/`, `.git/config` or `.claude/`.

A root grant (stage R) can remove a protection. The root request dialog says so in shared runs.

## 4. The request panel

- Today: a dot beside the menu bar icon (C7); the person must click it.
- New: when a request opens, the app shows a panel under the icon without taking the keyboard
  from the terminal (a non-activating panel). It shows:
  - the run: its name, the agent, and the project folder path;
  - what is asked: the kind and the target (the host, the path, the command);
  - the agent's reason, cleaned (R-C2);
  - the buttons Deny, Once, This session, and This project where the kind allows it.
- A macOS notification with the same buttons comes too, for when the panel is missed. A click
  on the notification opens the panel.
- If the app is not running when a request opens, the daemon opens it in the background
  (`open -g`), so a run started in a terminal is never left waiting without a dialog.
- New access kind `path`: a write to a protected path. Answer `once` allows the write of the
  agent's staged file; `session` lifts the protection of that path for the run; `project`
  stores the path as allowed for the project.

## 5. Spike before building (SW-1)

Finding of 15 December 2026: a `copy` run already reaches the VM through a virtiofs share
(`LinuxConfig.directorySharingDevices`, tag `share`), of the copy in
`DataFolder.shareFolder(vm)/workspace`, mounted at the project's own path. Spike 2
(`docs/spikes/s2-file-door.md`) measured that share: ownership (every file is the Mac user's
on the Mac), symbolic and hard links, `git` and `npm ci` speed. So `shared` shares the project
folder in place of the copy, and SW-1 is cut to what spike 2 did not cover:

1. `git commit` in the VM and `git status` on the Mac on the same `.git`, at the same time.
2. A change made on the Mac is seen in the VM, and how fast (virtiofs caching).
3. (Covered by spike 2: ownership, links, the cost of `node_modules` on the share.)
4. A root read-only bind mount over a path in the share holds against the agent's user
   (unmount, rename of the parent, a hard link, a symlink swap).
5. APFS is case-insensitive: two names that differ in case only.

Record the result in `docs/spikes/sw1-shared-folder.md` and adapt sections 3 and 4.

## 6. Tasks (after SW-1)

| Id | Task | Package |
|----|------|---------|
| W1 | Kit: `WorkspaceMode` (`copy`, `shared`), access kind `path`, XPC protocol 44 | AviaryKit |
| W2 | VM: the virtiofs share for a shared run; no workspace copy | aviaryd VM, Runs |
| W3 | Guest: mount the share, root read-only binds of the protected list, guest protocol 11 | guest/linux |
| W4 | Guest and daemon: the `path` request (staged file, once, session, project) | guest, Runs |
| W5 | CLI: `--workspace shared`, the one-time confirmation, help text | cli |
| W6 | App: New Run choice, project setting, the warning text | app |
| W7 | App: the request panel and the notification; the daemon opens the app | app, Daemon |
| W8 | Guide text for the agent: the share, the protected paths, how to ask | AgentGuide |
| W9 | Scenario `w-shared-folder`: a commit in the VM seen on the Mac, a protected write refused, the request answered | integration |
| W10 | Independent review: the bind mounts, the `path` request, symlink handling in the daemon | review |

Amendments: C90 (the shared mode; it reopens the copy-only workspace of the specification, with
the owner's reason), C91 (the request panel, the notification and the `path` kind).

## 7. Order

W before S and H, because the owner works with it every day. The agent browser (stage G)
waits for the owner's answer on its place.
