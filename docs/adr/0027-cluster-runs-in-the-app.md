# ADR 0027: runs on a cluster in the app

Status: accepted.

## Context

A run on a cluster could be used with the command `aviary-run` only. The app shall show it in the same window as a run on the Mac,
without a second app and without weaker rules.

## Decision

1. **The daemon drives the run, and not the app.** It holds the connection, the questions and the live folder, so they go on when the
   app is closed and are found again after a restart. The app has the same calls for both kinds of run.
2. **A place comes from a place file.** The person chooses the file, and the daemon reads it. The app sees the name and the address of
   the place, and never its key.
3. **This Mac is the default.** A cluster is chosen for each start, and the sheet says that it is a preview. What a cluster does not
   have is not shown, and a value kept from a local run is not sent.
4. **The records lie apart.** Cluster runs have a folder and a database of their own, below `<data>/places`. A fault there does not touch
   the local runs.
5. **What is missing is refused by name.** A second shell, the file browser, the run's browser, its containers and its own settings page are
   not there yet. The app shows no button for them, and the daemon refuses a call for them with a reason.
6. **The level that was given is shown.** When a cluster gives a lower level than the one that was asked, the list and the page say both.
7. **Text of a cluster is hostile.** It is cut, made printable and put inside a sentence of the app. A question names the run and its
   place, so that it cannot pass for one of this Mac.
8. **A policy holds for both.** One that closes the Direct mount closes the live folder too.

## Consequences

- The Mac has to be awake for what lives on it: a sign-in of another program, the SSH key and the live folder. The run waits
  meanwhile, and the page says since when.
- The daemon is tested against a stand-in for the cluster. A test with the app against a real cluster is not done yet.
