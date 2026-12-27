# security

Shell tests of the security boundaries: each sandbox profile of a helper is tried for real, and a
build of the daemon is checked for network attachments it must not have.

## What is here

| Path | Checks |
|---|---|
| `release-network.sh` | No NAT or bridged network attachment in `aviaryd`; no development relay in a helper |
| `sandbox-diff.sh` | `sandbox/diff.sb`: reads two folders, writes nothing, no network |
| `sandbox-imagebuilder.sh` | `sandbox/imagebuilder.sb`: work and output folders, port 443 only |
| `sandbox-remote.sh` | `sandbox/remote.sb`: outbound TCP, on this Mac only to the named port of a relay, its own folder and no other file, no listening |
| `sandbox-injector.sh` | `sandbox/injector.sb`: outbound TCP, no file writes, no listening |
| `sandbox-netstack.sh` | `sandbox/netstack.sb`: no files, no network, no exec |
| `sandbox-proxy.sh` | `sandbox/proxy.sb`: reads the rules folder only |
| `sandbox-registry.sh` | `sandbox/registry.sb`: loopback and its cache folder |
| [`sandbox-probe/`](sandbox-probe/README.md) | The program and shell functions the tests share |

## How to use it

Run from the repository root. Each `sandbox-*.sh` builds what it needs under `.build/` and removes
it at the end. `release-network.sh` leaves its build in `.build/release-check`.

```sh
bash tests/security/sandbox-diff.sh
tests/security/release-network.sh --self-test     # proves the scan can fail; builds nothing
```

No `sudo`. They use the real `sandbox-exec` of the Mac and temporary folders only.

## Depends on / used by

- `make m3-gate` runs the netstack, proxy, injector and imagebuilder tests; `make m4-gate` adds the
  diff test; `make check-release-network` runs the guard.
- `sandbox-registry.sh` is in no Makefile target; run it by hand.

## Rules here

- A change to a profile in [`sandbox/`](../../sandbox/README.md) needs its test.
- `SANDBOX_PROFILE` replaces the profile under test, to show that a weaker profile fails.
