# Prompt for the website session: Aviary page and download

Paste everything below the line into the session that owns the website.

---

Update the website's Aviary page and add the app for download. Write in plain English, short
sentences, no hype. Do not claim anything that is not in this list. Show me the changed pages
before you publish.

## The download

- File: `/Users/kousha/Sites/Gitlab/koushamad/aviary/.build/installer/premium/Aviary-0.0.0-9678af7.dmg`
- Size: 110,592,648 bytes (about 106 MB).
- SHA-256: `968253d86ff1921af9a01576a342e714f28c3277d88ad6302392612526e2b686`
- Build: commit `9678af7` of 6 December 2026, version 0.0.0, labelled "Preview".
- Install: open the disk image and drag Aviary to Applications.
- Needs a Mac with Apple silicon (M1 or later). No Intel Macs.
- The image is signed with a Developer ID but not notarized yet. Say on the page that macOS
  may warn on first open, and how to open it (right-click, Open).
- Show the SHA-256 beside the button.

## What Aviary is (one line for the top of the page)

A native macOS app that runs coding agents such as Claude Code and Codex inside a disposable
Linux virtual machine, while you keep typing `claude` or `codex` in your own Terminal.

## The problem it solves

- A coding agent runs with your rights: it can read every secret, change any file and reach
  any server.
- People approve almost every permission prompt, so prompts do not protect.
- After a run it is hard to know what the agent really did.

## Features available now

### Isolation by default

- Every run gets its own Linux VM (Ubuntu 24.04, arm64), started fresh and deleted after.
- The agent works on a copy of the project, not the project itself.
- The agent runs as an unprivileged user with no sudo.
- Your real credentials never enter the VM. The VM holds placeholders; Aviary adds the real
  secret on the Mac, only for the request that needs it.
- Nothing on the Mac is reachable from the VM except the run's copy of the project. The
  Mac's own addresses and loopback are never reachable.
- Policy comes only from your own settings, never from files inside a repository.

### Network control

- Allowlist mode (default): only the hosts the rules allow answer.
- Open mode: any public host, chosen on purpose per project.
- Every request goes through Aviary's gateway and is recorded. Monitoring cannot be turned off.
- A Network page per run and one for all runs: which hosts were reached, what was blocked,
  and where in the world each host is.

### Review and undo

- After a run you review the changes as a diff and apply them to the project.
- Conflict checks before apply, and undo after.

### Live trace of each run

- A Runs page with a list of runs, the live trace of the chosen run in the middle and a
  session panel on the right.
- The trace shows prompts, the agent's replies, tool calls and their results, network
  requests and blocks, as they happen.
- Each event says who observed it: the Mac, the VM, or the agent itself.

### Session panel

- Model, effort level and the agent's permission mode, live.
- Context window meter with a split by kind (system, tools, messages and more).
- Token use for the whole session and for each turn: input, cache read, cache write and
  output, with the share served from the cache.
- Background tasks the agent started.

### Model Auto

- Choose "Auto" and Aviary picks the model for each run.
- With Auto, the agent's subagents use a smaller model, and the agent is told the habits that
  save tokens.

### Agents

- Claude Code and Codex, each with its own sign-in kept in Aviary's store (the macOS
  Keychain).
- Shims: `claude` and `codex` in your Terminal start the agent inside Aviary.

### Context, MCP and memory

- A Context page: the MCP servers of your Mac can be connected to a run, copied into it, or
  left out, per server.
- A Memory page: link projects so a run gets a read-only copy of shared notes; changes the
  agent proposes come back for your review.

### Images

- A base image per agent and a Golden Image per project, built from packages and steps you
  declare. Status, build logs and versions on the Images page.

### Also included

- Dashboard of recent runs, a Review page, an Activity page and a menu bar item.
- A Setup window for the first start.
- A full command line: `aviary run`, `ps`, `stop`, `attach`, `review`, `image`, `credential`,
  `config` and `shims`.

## Coming soon (label these clearly as not available yet)

- **More agents:** Droid and custom agents you define yourself.
- **Live folder:** let the agent work on the project folder directly, for those who accept no
  review and no undo.
- **Always-on runs:** a run that keeps going in the background and comes back after a
  restart.
- **Containers in the VM:** run Docker-style containers inside the agent's VM.
- **Docker Sandboxes engine:** run agents in Docker Sandboxes as a second engine beside
  Aviary's own VM.
- **macOS guests:** a macOS VM per project, for Xcode work.

## What Aviary does not do

- It is not a terminal or chat window; you keep your own Terminal.
- It does not judge whether the agent's code is correct.
- It does not hide what the agent sends to its model provider: prompts contain code by design.
- No Intel Macs, no team accounts or cloud sync.
