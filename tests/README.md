# tests

Tests that do not belong to one package: the integration runner, the security scripts, shared test
code and the fixtures. Unit tests live beside their code.

## What is here

| Path | Content |
|---|---|
| [`fixtures/`](fixtures/README.md) | Test data |
| [`integration/`](integration/README.md) | The runner of the VM scenarios |
| [`security/`](security/README.md) | Sandbox profile tests and the release network guard |
| [`support/`](support/README.md) | `AviaryTestSupport`, shared by the CLI and daemon tests |
| [`e2e/`](e2e/README.md) | Empty |

## Kinds of tests

| Kind | Where | Command | Boots a VM |
|---|---|---|---|
| Swift unit tests | `Tests/` folders in `shared/`, `daemon/`, `cli/`, `apps/` | `swift test` | No |
| Go unit and fuzz tests | Beside the code in `gateway/`, `guest/linux/`, `imagebuilder/`, `helpers/av-diff/` | `make test-go` | No |
| App tests | Xcode, including the render tests | `make test-xcode` | No |
| Security scripts | `tests/security/` | `bash tests/security/sandbox-diff.sh` | No |
| Integration scenarios | `tests/integration/runner/` | `AVIARY_ALLOW_VM=1 make test-integration SCENARIO=smoke` | Yes, except `config-validate` |

## How to use it

```sh
swift test --filter '^AviaryRunsTests\.'    # one Swift suite
cd gateway && go test ./internal/fold       # one Go package
make test                                   # Go, Swift and Xcode tests; no VM
```

"Everything" without a VM is `make m4-gate` (lint, build, all tests, race tests, fuzzing, four
sandbox scripts and the diff one). The VM scenarios run with `make m1-integration`,
`m2-integration`, `m2b-integration`, `m3-integration` and `m4-integration`, each with
`AVIARY_ALLOW_VM=1`. Later scenarios are run one by one.

## Time

A required test gives the same answer on a slow machine and on a fast one. A test that asks "does it
stop at all" has a limit of 60 seconds or more, and the wrong behaviour takes much longer than that.
A test that asks "is it fast enough" checks the time only with `AVIARY_TIMING=1`, which the workflow
[`timing`](../.github/workflows/timing.yml) sets every Monday; it blocks nothing.

## Booting a VM

- Without `AVIARY_ALLOW_VM=1` a booting scenario refuses to start.
- Free disk: at least 13 GB before an image build and 5 GB before a boot.
- The load average must be at most the number of CPUs.
- Memory: the runner uses the `small` VM profile for builds (2 CPUs, 4 GB).
- Caches: `~/Library/Caches/aviary-m1/` (data, configuration, results) and
  `aviary-m1-projects/`. The `run-*` scenarios make `aviary-m2-<scenario>-<token>/` folders and
  remove them at the end.
- Some scenarios download images or packages. `--dry-run` says what, without booting.

## Rules here

- No test reads or changes the real `~/.aviary` or `~/Library/Application Support/Aviary`.
- Run long commands under [`scripts/timed.sh`](../scripts/README.md).
