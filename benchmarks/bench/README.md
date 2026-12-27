# benchmarks/bench

The sides, the measures and the driver that compare an agent with and without Aviary.
Plain Python 3.12 with the standard library; Harbor is not needed here.

| Path | Content |
|---|---|
| [`aviary_bench/`](aviary_bench/README.md) | The package |
| [`sides/`](sides/README.md) | One pinned configuration for each side |
| [`standin-server/`](standin-server/README.md) | A model server that answers with fixed replies |
| `gates.json` | Each gate: model, effort, sides, tasks, trials, expected cost, cap and ceiling |
| `prices.json` | Dollars for a million tokens of each model |
| [`tests/`](tests/README.md) | The tests |

## The driver

Try it with the stand-in model server, which calls no model. It needs Go: the driver builds the
server from [`standin-server/`](standin-server/README.md), starts it on a free port and checks by a random word that the
program on the port is that one. From the repository root:

```sh
PYTHONPATH=benchmarks/bench uv run --no-project --offline --python 3.12 \
  python -m aviary_bench --gate standin --results /tmp/aviary-bench-standin
```

| Rule | How |
|---|---|
| A paid gate starts by hand | A terminal, the ceiling typed as shown, `yes` to a key with a spending limit, the key typed without echo |
| Without that | The one address is the stand-in's, `http://127.0.0.1:<port>` |
| The key | In memory only. `results/trials` is searched before the first trial, after each and at the end, a hang-up, a termination and Ctrl-C included; one that comes during a search takes effect after it. A terminal that cannot be written to stops the gate. A find, or a file that cannot be searched, stops the gate. No result is marked as safe to publish |
| Money | An attempt is written before it starts with its cap plus a tenth (the reserve), and again with what counts against the ceiling |
| What counts on B and C | For a `done` trial the largest of three figures: the program's own, the session files (the largest usage of each answer) and Aviary's record, side calls included |
| What counts on A | The reserve, since the agent can change both of its sources. What it reported is shown beside it |
| What is not `done` | The reserve. `place-failed` counts nothing only when the runner says that the agent never started and `result.json` names no cost |
| The ceiling | No attempt starts that could pass it |
| A cost that is not known | A figure or a source of a `done` trial is missing: counted at the reserve, and the gate stops |
| Repeats | `place-failed`, `service-busy` and `lost` are repeated, at most twice; all their money counts |
| One folder for a paid gate | `~/.local/state/aviary-bench/<gate>`, outside any checkout; `--results` is refused |
| Resume | The same command. What was spent and what is left are shown first. Finished trials are not made again |

## Not finished

The runner of a paid trial has its interface ([`aviary_bench/paid.py`](aviary_bench/paid.py)) and
no place, and the prices of the gates' models are empty. So every paid gate refuses before it asks
for anything.
