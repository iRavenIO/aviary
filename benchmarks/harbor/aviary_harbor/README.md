# benchmarks/harbor/aviary_harbor

The Python package of the Harbor place. [`../README.md`](../README.md) says what it is for, how to
use it and what it refuses.

| File | Content |
|---|---|
| `environment.py` | `AviaryEnvironment`, the class Harbor loads, and its options |
| `link.py` | One Aviary, one run of it, scripts over SSH. Knows nothing of Harbor |
| `archive.py` | Tar archives to and from a container, safe against what an agent may leave |
| `guard.py` | Telemetry off, no sign-in, the refused hosts of model services |
| `__main__.py` | One job with an agent that calls no model |

## Rules here

- Every command in the container goes through `AviaryEnvironment._in_container`. It adds the limit
  and the variable by which a command is found again. The probe of a new container is the only
  exception.
- A clean-up runs inside `link.uninterrupted`, so a second cancel does not cut it short.
- `Run.stop` returns only when `aviary ps` no longer lists the run. Otherwise it raises.
- `guard.py` has no switch. A paid gate is not built.

## Tests

[`../tests/`](../tests/README.md)
