# benchmarks/bench/tests

No model, no network but 127.0.0.1, no VM. From the repository root:

```sh
PYTHONPATH=benchmarks/bench uv run --no-project --offline --python 3.12 \
  python -m unittest discover -s benchmarks/bench/tests
```
