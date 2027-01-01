# ADR 0016: one password for a time

Status: accepted.

## Context

Deleting a run and going on from an older log need an administrator's password, and each asked anew. More actions
will need it. A person who types a password all day stops reading what it is for.

## Decision

1. There is one lock, and the daemon keeps it. An action that needs the password goes on while the lock is open.
2. The system's dialog opens it, by a click on the lock or with the first action. Aviary never sees the password; the
   daemon checks the authorisation of macOS, as before.
3. It stays open for `app.unlockMinutes`: 0 to 60, 5 by default. 0 asks for each action. Use does not make the time
   longer.
4. It closes by a click, when the time is over, when the screen locks, the Mac sleeps, another user comes to the
   screen or Aviary quits. It is closed after a start. The daemon notices a sleep by itself, and a change of the
   Mac's date does not move the end.
5. A longer time needs the password in the app, a shorter one does not. A policy may set or limit the time; the
   stricter value is the lower one.
6. The installation log keeps each opening, each closing by a person or a sleep, and each change of the time made in
   the app, as entries of the kind `lock`. An opening that the log does not keep does not happen.
7. The confirmation before a delete stays. The lock takes away the password, not the question.

## Consequences

- No run reaches the lock. Only Aviary's own signed programs reach the daemon's calls.
- As before, this is a deliberate step for the person, not a barrier against software that runs as the same user.
  Such software can also write the settings file, and with it the time. Who must prevent that sets the time by policy.
- The questions of the macOS Keychain are not part of it.
- Touch ID is not part of it.
