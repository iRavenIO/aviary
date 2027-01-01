# ADR 0018: one SSH key for the runs

Status: accepted.

## Context

A run signs in over SSH with a key of the Mac's SSH agent. After a restart that agent is empty, and a run falls back to
HTTPS. Two ways were open: Aviary reads the chosen key file and signs itself, or it lets an SSH agent of its own do it.

## Decision

1. The person chooses one key file in Settings. Aviary keeps its path and its public half; a passphrase goes to the
   Keychain.
2. Aviary does not read the file. For each signature it starts the `ssh-agent` of macOS with a socket in a folder that
   only the user can open, loads the file with `ssh-add`, asks for the signature and ends the agent. Every key format
   that macOS knows works, and no code of Aviary handles a private key.
3. The passphrase reaches `ssh-add` through its standard input. It is in no file, argument or environment.
4. Only a list and a signature with the chosen key are answered. A file that holds another key than the chosen one
   signs nothing.
5. A chosen key takes the place of the Mac's agent. Without one the Mac's agent is used as before; a key on a hardware
   token needs that way.
6. The rest stays: no private key enters the VM, each use asks, and only for a server the run is connected to.

## Consequences

- The key is in the memory of a process only while it signs. The agent forgets it after 30 seconds, also when Aviary
  ends in between.
- A program of the same user could reach the socket in that moment. It could as well read the key file.
