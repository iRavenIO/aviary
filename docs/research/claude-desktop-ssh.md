# Claude Desktop in an Aviary run over SSH (research, 15 December 2026)

Question: can the Claude desktop app on the Mac run its Code sessions inside an Aviary run's VM,
through its SSH sessions feature, instead of a macOS VM (group M)?

Answer: it can work technically, but it breaks one of Aviary's rules: the person's Claude
sign-in would be stored inside the VM. It needs an owner decision before any build.

## What Claude Desktop does (official docs)

- On macOS it runs the Mac's own OpenSSH client and reads `~/.ssh/config`, including
  `ProxyCommand` (Desktop 1.37937.0 or later). A host with no network port can be reached with a
  `ProxyCommand` that starts `sshd -i`.
- On first connection it installs Claude Code and a helper under `~/.claude/remote/` on the
  remote machine (about 1 GB, not on a noexec mount). It needs a shell and SFTP.
- It signs Claude Code in on the remote machine as the person. The sign-in lasts up to 30 days
  and stays there until logout. Anyone who controls the remote machine can act as the person
  in Claude while Desktop is connected.
- It turns off agent, port and X11 forwarding on its own connection.

Sources: <https://code.claude.com/docs/en/desktop-ssh>,
<https://code.claude.com/docs/en/desktop-ssh-troubleshooting>,
<https://code.claude.com/docs/en/desktop-ssh-admin>.

## What Aviary has today (read from the repository)

- The VM has exactly one network device, a file handle to the gateway
  (`daemon/aviaryd/VM/LinuxConfig.swift:324`). `ConfigInspection.swift:400` refuses any other
  kind. The Mac has no IP route into the VM, so a normal `ssh host` cannot reach it.
- The base image removes `openssh-server` on purpose (`docs/plans/m1-plan.md`, task B2 and its
  acceptance check).
- The host reaches the guest only over vsock ports (`guest/linux/internal/proto/limits.go`).

## How it could be built

1. `aviary ssh-proxy <run>`: a CLI command that joins stdin and stdout to a new vsock port of
   the run. In the guest, `aviary-guest` starts `sshd -i` as the user `agent` for each
   connection. No TCP port, no network change.
2. Put `openssh-server` (with `sftp-server`) back in the image, with sshd not running as a
   service, key login only, the Mac's public key in `agent`'s `authorized_keys`.
3. `aviary ssh-config <run>` prints a `Host aviary-<run>` entry with that `ProxyCommand`. The
   person adds it to `~/.ssh/config` and types `aviary-<run>` in Desktop.
4. The gateway must allow the hosts that the remote install and Claude Code use (download host,
   `api.anthropic.com`, sign-in hosts).

Size: about 4 to 6 small tasks, plus a VM scenario. Much cheaper than group M (no 15 GB image,
no 40 to 60 GB VM).

## The problem

Aviary keeps the person's credential out of the VM; the gateway adds it on the way out. Desktop
does the opposite: it writes a 30-day Claude sign-in into the VM, where the agent can read it,
and anyone who takes over the VM can act as the person in Claude. Aviary cannot stop that
without changing Desktop.

Options:

- A. Accept it for this mode only, with a clear warning, and delete `~/.claude/remote/` and the
  sign-in when the run ends. Needs an amendment.
- B. Build only if Desktop can use a third-party provider setup (the docs say the remote sign-in
  is skipped then), with Aviary's gateway as the provider. Not checked; needs a spike.
- C. Do not build it; keep group M.

Not verified: none of this was tried. The plan, the remote sign-in and the hosts are from the
docs only.
