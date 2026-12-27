# benchmarks/harbor/tests

The tests of the [Harbor place](../README.md). Harbor has no ready checks for a place of our own, so
`checks.py` is written from its interface.

| File | Content |
|---|---|
| `checks.py` | The checks of a place: each method, limits, cancel, files, odd names. No test by itself |
| `fake.py` | Stand-ins for `aviary`, `ssh` and the VM's `podman`; commands run on the Mac |
| `test_checks.py` | `checks.py` with the stand-ins |
| `test_place.py` | What is refused, failed and interrupted starts, stops, archives, whole jobs |
| `vm_checks.py` | `checks.py` in a VM, then users, certificate, refused hosts, a killed Harbor and two whole jobs |
| `seeded.py` | The place with one package put in, so the reference solution needs no package index |

## How to run them

From the repository root, after `uv sync` as in [`../README.md`](../README.md). No VM, no network:

```sh
export PYTHONPATH=$PWD/benchmarks/harbor:$PWD/benchmarks/harbor/tests
.build/b1/venv/bin/python -W ignore -m unittest test_checks test_place
```

In a VM, about 190 MB of images, with `tasks/fin-saccr-rwa` of terminal-bench at commit
`4070d6cef56a7d20cb5dc98d5e10ada88a6b9440` in a folder outside the repository's tracked files:

```sh
AVIARY_ALLOW_VM=1 AVIARY_B1_PYTHON=$PWD/.build/b1/venv/bin/python AVIARY_B1_TASK=<task folder> \
  make test-integration SCENARIO=harbor-place
```

`AVIARY_B1_ONLY=A_InVM.test_users` runs one check.

## Rules here

- No test calls a model or needs a key.
- A check that can run with the stand-ins goes into `checks.py`, so that it runs in both.
- Keep no file of a benchmark task here. The task of the whole-job tests is made up.
