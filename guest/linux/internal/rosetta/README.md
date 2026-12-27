# rosetta

Mounts the Rosetta share and registers its runtime, so x86-64 Linux binaries run in the Arm64 VM.

## What is here

| Path | Content |
|---|---|
| `rosetta.go` | `Setup.Presence`, `Setup.Run` and `RegisterString` |
| `rosetta_test.go` | Tests with a fake runner |

## How to use it

```sh
cd guest/linux && go doc ./internal/rosetta
```

`cmd/aviary-guest` calls `Run` at start-up.

## Depends on / used by

- Uses the standard library only.
- Used by `cmd/aviary-guest`.

## Rules here

- It does nothing when the VM has no Rosetta share.
- A failure is logged and the guest goes on, but it answers `configureRun` with the status
  `rosettaFailed`, so the run that asked for Rosetta does not start.
- The share is mounted read only. Only root can write the kernel's registration, so the agent's
  user cannot change it. An agent that got root in its VM can; that changes its own VM only.
- The registration has flag `F`: the kernel opens the translator once, at registration, so x86-64
  programs also run in a container, where `/media/rosetta` is not mounted.

## Tests

```sh
cd guest/linux && go test ./internal/rosetta
```
