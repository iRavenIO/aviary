# benchmarks/bench/sides

The pinned configuration of each side of the benchmark.

| File | Side |
|---|---|
| `side-a.json` | The agent in a container in a plain Linux VM, without Aviary |
| `side-b.json` | The same inside an Aviary run, every optimisation off |
| `side-c.json` | As B, with Sift at its level `smart` (`run.context.sift`), the one that shortens by rules too |

The files hold the same keys and values but for `place`. A test compares them. The model, the effort
and the tasks belong to the gate ([`../gates.json`](../gates.json)). They name Claude Code
2.1.332; the image of this version of Aviary holds a newer one, so side A has to be set to that before a
comparison. Whether it knows the models of the gates was not tried.
The dataset is named by its release, not by a commit.

Side B's gateway is open, because every task of the benchmark has a public network on the agent's
side. Its certificate and the variables that name it are part of the place.

The class that gives side A its place is not built. The class of side B
([`../../harbor/`](../../harbor/README.md)) still refuses a sign-in and the hosts of model services,
and cannot start a run whose agent is not a shell, so a paid trial cannot run in it yet.
