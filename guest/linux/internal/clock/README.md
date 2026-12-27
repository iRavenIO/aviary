# clock

Keeps the VM's time equal to the Mac's. The system clock of a paused VM stands still, so after
Resume it is late and a browser refuses every certificate as not yet valid.

## What is here

| Path | Content |
|---|---|
| `clock.go` | `Keep` looks every 2 seconds; `Correct` sets the system clock when it is off by more than 3 seconds |
| `clock_linux.go` | Reads `/dev/rtc0` and sets the system clock |
| `clock_other.go` | Lets the module build and test on a Mac; it changes nothing |
| `clock_test.go` | Tests with made-up clocks |

## How to use it

```sh
cd guest/linux && go doc ./internal/clock
```

## Depends on / used by

- Uses `golang.org/x/sys/unix`.
- Used by `cmd/aviary-guest`, in a VM only. A pod of a cluster shares the clock of its node.

## Rules here

- The time comes from the hardware clock, which the Mac provides. No network is needed.
- Without a hardware clock the system clock is left alone and the error is logged once.

## Tests

```sh
cd guest/linux && go test ./internal/clock
```
