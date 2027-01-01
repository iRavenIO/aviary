# ADR 0015: a policy from the server

Status: accepted. ADR 0011 left the policy server for later; this adds one. Groups stay out.

## Context

A company wants one place for its rules. ADR 0011 made one document for it, and said that a server delivers the same
document later. A person may sign in to a server of Aviary; without an account nothing changes.

## Decision

1. The server holds one document of the kind `Policy` for the installation, in the format of ADR 0011. Its source is
   `server`.
2. The app fetches it at sign-in, at each start, every 15 minutes, after a wake, and again soon after a failure. It hands the exact bytes,
   or the failure, to the daemon. Only the daemon
   judges, keeps and applies it.
3. The way is TLS to the server that is set. There is no signature of its own in this version.
4. The daemon keeps, for each server address, the highest version it took and the SHA-384 of its bytes, in the Keychain.
   A lower version is refused. The same version with other bytes is refused. Another `id` does not start the count anew.
   This mark stays after a sign-out.
5. A document that is not valid is refused as a whole. The last good one stays in force, and the refusal is told.
6. A server may answer that it holds no policy. With none taken from it before, the person is signed in and the server
   adds no rule. One taken before stays in force: rules are withdrawn by a higher version with fewer rules.
   After such a "none", a fetch that is refused or too large shows that there is a policy, and a server without
   documents cannot say whether there is one: new runs stop until a document or a new "none" comes. No network and a
   fault of the server change nothing.
   While somebody is signed in, the last good document holds, also when the server cannot be reached. The run records when
   it was fetched. Kept bytes that are missing or do not fit the mark stop new runs. There is never a fall back to no policy.
7. A run merges the server's document with the one of the Mac (the system file, else the person's own) by ADR 0014. The
   server comes first. A run keeps the policy it began with.
   Image and base builds and the daemon's limits at start meet the same policy. A program that cannot read the mark
   refuses runs and builds.
   The person's own file counts as a document that the client sent (ADR 0014, rule 3): only the system file, which root
   owns, can put the server's document away with a higher version of its id.
8. The record of a run names each document that took part: source, id, version, SHA-384.
9. After a sign-out the document does not hold for new runs. A company closes this way with the managed setting that asks
   for a sign-in: without one, no new run starts. This setting is on the Mac, because it must hold for somebody who is
   signed out.
10. A control for something that the policy closes is not shown. One line says where the settings come from.

## What was looked at and not taken

- **A signature by the server's key.** It protects against a false server only when the key comes another way. TLS and the
  mark cover what this version promises.
- **The version for each `id`.** A server could then give an older policy under a new name.

## Consequences

- Who controls the server, or the person's own Keychain and files, can still change what holds. The policy of a
  managed Mac belongs in the system file.
- Going back to an older policy means saving it with a higher version.
