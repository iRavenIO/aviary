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

This is the specification's Direct mount (sections 3.11, 3.13, 9.12, 9.13), which the code
already names (`FilesystemMode.direct`, `--fs direct`) and refuses as "not in this version".
W builds it as the specification says, with two additions from the owner (sections 3 and 4).

- `aviary run --fs direct` (and a choice in the New Run sheet) shares the project folder itself
  with the run's VM, read and write. No first copy, no Review, no Apply, no Undo: every change
  is on the Mac at once, and every change of the person is in the VM at once. A commit in the
  VM is a commit in the same repository.
- The default stays `isolated`. One Direct run per project at a time (3.13).
- The first time per project, the confirmation of 3.11 explains what the person gives up; the
  CLI prints it on one line and goes on (3.11).
- Before the VM starts, the daemon lists secret-looking files and git remotes with credentials
  (9.12 step 3); the run starts anyway and shows the count.

## 2. What the person gives up (spec 3.11 and the end of 9.13)

- No Review, no Apply, no Undo. Version control is the only way back.
- Files the agent writes, such as build scripts, run on the Mac when the person's own tools run
  them. Symbolic links the agent plants are followed by the person's tools on the Mac.
- The agent can read everything in the project, `.env` files and `.git/config` included.

## 3. Protected paths (owner's addition)

Spec 9.12 only flags protected files at the run end. The owner wants a request before some
writes. Decision of the managing session: the files that run by themselves, with no command
from the person, are read-only in the VM; the rest of the 9.7 list keeps the spec's flag "Can
run on your Mac". Making `package.json` or a `Makefile` read-only would stop normal work.

Read-only, bound by root in the guest before the agent starts, for each path that exists:

- Git: `.git/hooks/`, `.git/config`, `.gitmodules`, `.gitattributes`
- Agents and editors: `.claude/`, `.codex/`, `.cursor/`, `.factory/`, `.mcp.json`, `.vscode/`,
  `.idea/`, `.zed/`
- Hook managers and shell: `.husky/`, `.pre-commit-config.yaml`, `lefthook.yml`,
  `.lefthook.yml`, `.envrc`

A path that does not exist at start is not created by Aviary (it never writes into the project).
If the agent creates one, the live watch and the run-end list flag it "Can run on your Mac".
Known limit, written in the confirmation text.

A root grant (stage R) can remove a protection; in a Direct run the root request says so.

## 4. The request panel (owner's addition)

- Today: a dot beside the menu bar icon (C7); the person must click it, and the sheet shows only
  in the main window.
- New: when a request opens, the app shows a panel under the icon without taking the keyboard
  from the terminal (a non-activating panel). It shows the run (name, agent, project path), what
  is asked (kind and target: host, path or command), the agent's reason (cleaned, R-C2), and the
  buttons the kind allows.
- A macOS notification with the same text comes too; a click opens the panel.
- The daemon opens the app in the background (`open -g`) when a request opens and no app has
  asked for requests in the last 5 seconds.
- New access kind `path`, raised by the agent with `aviary-request` when a protected path is
  read-only. Answers: Deny, This session (the guest removes the bind of that path for this run),
  This project (stored; the next Direct runs of the project do not bind it). No "Once": a single
  write cannot be told apart from the next one.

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
6. Two virtiofs shares (`VZMultipleDirectoryShare`): the project as `workspace` beside the VM's
   own `inbox` and `volumes`.

Record the result in `docs/spikes/sw1-shared-folder.md` and adapt sections 3 and 4.

## 6. Tasks (after SW-1)

Code map with lines: `.build/w-map.md` (not committed; made by a read-only agent at b5880dc).

| Id | Task | Package |
|----|------|---------|
| W1 | Kit: access kind `path`, XPC 44; guest proto 11: `ConfigureRun` takes `direct` and the protected list | AviaryKit, guest proto |
| W2 | Daemon: lift the `direct` gates; the share is the project (`VZMultipleDirectoryShare`, `workspace` = project); skip copy, finish, volumes discard, Mac copy, checkpoints, history, apply and inbox for direct; 9.13 root checks; one Direct run per project; the secret list | Runs, VM, Workspace, Config |
| W3 | Guest: accept `direct`; no VM-local folders in the project; read-only binds of the protected list; lift a bind on a `path` grant | guest/linux |
| W4 | Daemon: the `path` request and its answers; the project's allowed paths | Runs, Config |
| W5 | CLI: `--fs direct`, the 3.11 line, the secret count, help text | cli |
| W6 | App: the New Run choice, the 3.11 confirmation once per project, the banner | app |
| W7 | App and daemon: the request panel, the notification, the daemon opens the app | app, Daemon |
| W8 | Guide text for the agent: Direct mount, the protected paths, `aviary-request path` | AgentGuide |
| W9 | The start snapshot (clonefile, at most 5 GB) and the run-end list with "Can run on your Mac" | Changes |
| W10 | Scenario `w-direct`: a commit in the VM seen on the Mac, a Mac edit seen in the VM, a protected write refused, the request answered | integration |
| W11 | Independent review: the share root and its checks, the binds, the `path` request, every delete path | review |

Amendments: C90 (Direct mount built; the protected read-only paths and the `path` kind), C91
(the request panel, the notification, the daemon opening the app).

## 7. Order

W before S and H, because the owner works with it every day. The agent browser (stage G)
waits for the owner's answer on its place.
