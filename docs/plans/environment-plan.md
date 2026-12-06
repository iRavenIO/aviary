# Environment block and Remote Control: plan

Owner's request, 6 December 2026. Status: part A (tasks E1 and E2) is built. The card reads
the run's working folder (`RunSummary.cwd`) and the nearest parent with a `.git`. Part B
(Remote Control) is not built; it waits for RC-0.

## 1. What the owner sees

At the top of the session panel, above the Context window card, one card named **Environment**:

| Row | Shows | Source |
|---|---|---|
| Machine | This Mac's name, then "VM" and the run's VM profile | the Mac's name; `RunSummary.vmProfile` |
| Folder | the project folder's name, the full path under it (cut in the middle) | `projectRoot`, `workingFolder` |
| Branch | the git branch of the project folder, or "Not a git folder" | `.git/HEAD` of the project folder |
| Remote Control | a switch, **only for Claude Code** | the new setting in part B |

- The Branch row shows the branch the project folder is on now, on the Mac. An isolated run
  works on its own copy, so the row says "on this Mac" in its help text.
- Remote Control is off by default. Turning it on takes effect from the next start or Resume,
  like the other settings ("From the next start").
- When it is on and the run is live, the row shows the session's name as it appears in
  claude.ai/code and the Claude app on the phone.

## 2. How it works

### Part A: the Environment card (read only, no risk)

- The app reads the branch from `<projectRoot>/.git/HEAD` as text. No `git` process runs. A
  worktree's `.git` file is followed once. A detached head shows the short commit.
- The card is a new design-system component, drawn like the other cards of the panel.

### Part B: the Remote Control switch

- Claude Code has the flag `--remote-control [name]` (checked on this Mac with
  `claude --help`). Sessions then show in claude.ai/code and the Claude mobile app.
- A new key in the agent definition, `launch.remoteControlArgs`, holds
  `["--remote-control", "{name}"]`. Only the Claude Code definition has it, so the switch shows
  only for Claude Code. No agent id is written in code.
- A new setting, `run.agent.remoteControl` (true or false), at the levels G, A, P and R, with
  an amendment in `docs/v1-amendments.md`. The daemon refuses it for an agent whose
  definition has no `remoteControlArgs`.
- The session name is "Aviary · <project> · <run title>".
- The gateway lets through the hosts Remote Control needs, only for runs with the switch on.

## 3. Checks before part B is built (RC-0)

Each is checked in a local VM before any code for part B is written:

1. **Sign-in.** Aviary signs Claude Code in with an API key or with the token of
   `claude setup-token`, and the secret stays on the Mac (MC-4). Remote Control needs a
   claude.ai account. Check whether the `setup-token` token is enough. If it is not, part B
   would need a full login inside the VM, which puts a refresh token in the VM and breaks MC-4.
   Then stop and ask the owner (question 2).
2. **Hosts.** Record from the gateway log which hosts and ports Remote Control uses.
3. **Placeholder.** Check that the gateway's secret injection works for the Remote Control
   connection, as it does for model calls.
4. **The credential.** The check needs a real subscription token. Look in Vault first. If it is
   not there, leave RC-0, record it in the test plan and build part A only.

## 4. Tasks

| Task | Package | What |
|---|---|---|
| E1 | Core, DesignSystem | Environment card and its texts; branch reader with tests |
| E2 | Features/Runs | card at the top of the session panel; render test, screenshots |
| RC-0 | VM | the four checks of section 3; results written here |
| R1 | daemon | `remoteControlArgs`, the setting key, the amendment, refusal for other agents |
| R2 | daemon, VM | the args at start; gateway hosts for runs with the switch on |
| R3 | app | the switch row, its help text, the live session name |
| R4 | docs | test plan section, handover |

Order: E1, E2, then RC-0, then R1 to R4 only if RC-0 passes. Usage marks of
`.claude/rules/project.md` apply before each task.

## 5. Safety

- With the switch on, anyone signed in to the owner's claude.ai account can drive the agent
  from the phone. The VM, the network rules and the approvals still hold. The switch's help text
  says so.
- Default off at every level. No secret is shown or logged.

## 6. Questions for the owner

1. The switch takes effect from the next start or Resume, not on a live run. Is that right?
2. If the `setup-token` token is not enough for Remote Control: build it with a full login inside
   the VM (a refresh token lives in the VM), or leave Remote Control out?
