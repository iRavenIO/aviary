# sandbox

The macOS sandbox profiles of the helper programs. The daemon starts each helper under `sandbox-exec`
with its profile. Every profile denies by default.

## What is here

| Profile | Helper | May | Applied by |
|---|---|---|---|
| `netstack.sb` | `av-netstack` | No file of its choice, no write, no network, no child | the run gateway |
| `proxy.sb` | `av-proxy` | Read the rules folder; no write, no network | the run gateway |
| `injector.sb` | `av-injector` | Dial out over TCP, read system certificates | the run gateway |
| `registry.sb` | `av-registry` | Its cache folder, loopback listen, port 443 out | `RegistryHelper` |
| `imagebuilder.sb` | `avx-imagebuilder` | Its build folders, port 443 out | `BaseImages` |
| `remote.sb` | `av-remote` | Its own folder, dial out over TCP but not to this Mac, except one named port of a relay, read system certificates | `RemoteHelper` |
| `diff.sb` | `av-diff` | Read the baseline and one checkpoint only | `DiffHelper` |

The code is in [`daemon/aviaryd`](../daemon/aviaryd). The header of each profile gives the full
`sandbox-exec` command and its parameters.

## How to use it

`tests/security/` has one script per profile, `sandbox-<helper>.sh`, for example:

```sh
bash tests/security/sandbox-diff.sh
```

Each script works in scratch folders and needs no `sudo`.

## Depends on / used by

- `project.yml` copies `sandbox/*.sb` into the app bundle.
- The gateway and diff helpers live in [`gateway`](../gateway/README.md) and `helpers/av-diff`.

## Rules here

- A helper gets only what its job needs, and no child process: every profile denies `process-fork`.
- Paths in parameters must be real paths, because the profile compares them after symlinks are resolved.
- A sandbox network rule can name only `*` or `localhost` as a host. Which hosts `av-injector` reaches is
  decided by its policy and address guard, not by the profile.
- The registry and image builder profiles refuse connections to the Mac's own loopback.
- `netstack.sb`, `proxy.sb`, `injector.sb`, `remote.sb` and `imagebuilder.sb` share one base block, what a Go binary
  needs to start. Keep it the same in all.

## Tests

```sh
for s in tests/security/sandbox-*.sh; do bash "$s" || break; done
```

`tests/security/release-network.sh` checks that a release holds no development relay and that the
`netstack`, `proxy`, `injector` and `imagebuilder` profiles are present.
