# benchmarks/bench/aviary_bench

| File | Content |
|---|---|
| `sides.py` | Loads a side, compares two, gives one digest for one configuration |
| `measures.py` | Calls and tokens of a trial from the session files, from `result.json` and from an exported Aviary record, and where they differ; the turns without an action and the repeated failing commands |
| `__main__.py` | The command: `--gate`, `--ceiling`, `--task`, `--results`, `--prices`, `--standin-port` |
| `driver.py` | The order of the trials, the start by hand, the money, the repeats, the resume |
| `guard.py` | The terminal, the typed ceiling, and the one address allowed without it |
| `leaks.py` | The search for the key in names, links, files and gzip, zip and tar contents |
| `ledger.py` | The file of attempts and money |
| `paid.py` | What a paid trial's place must do; no place is built, so every paid gate refuses |
| `money.py` | Prices and cost; a model without a price stops the driver |
| `standin.py` | The runner of the stand-in gate |

[`../README.md`](../README.md) says what the folder is for.

The session files are written in the container, where the agent can reach them. The record of sides B
and C is outside its reach. How the three sources look was taken from documents and code; no real
trial was read.
