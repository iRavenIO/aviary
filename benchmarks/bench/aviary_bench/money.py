"""Prices and the cost of calls. Money is in `Decimal` dollars. A model without a price has no
cost: the driver stops on it, it never counts it as free."""

import json
import re
from decimal import Decimal
from pathlib import Path

from aviary_bench.measures import Measure

PRICES = Path(__file__).resolve().parent.parent / "prices.json"
KINDS = ("input", "output", "cacheRead", "cacheWrite5m", "cacheWrite1h")


class UnknownPrice(ValueError):
    pass


def amount(text: object) -> Decimal:
    """A sum of money that is given as a finite number above zero."""
    try:
        value = Decimal(str(text))
    except ArithmeticError:
        raise ValueError(f"not an amount: {text!r}") from None
    if not value.is_finite() or value <= 0:
        raise ValueError(f"not an amount above zero: {text!r}")
    return value


def load_prices(path: Path = PRICES) -> dict:
    """Dollars for a million tokens, for each model and kind of token."""
    models = json.loads(path.read_text())["models"]
    return {
        name: {kind: amount(row[kind]) for kind in KINDS}
        for name, row in models.items()
        if all(row[kind] != "" for kind in KINDS)  # a row still to be filled in is no price
    }


def price(prices: dict, model: str) -> dict:
    plain = re.sub(r"-\d{8}$", "", model.split("[")[0])
    if plain not in prices:
        raise UnknownPrice(f"no price is known for the model {model!r}")
    return prices[plain]


def cost(measure: Measure, prices: dict) -> Decimal:
    total = Decimal(0)
    for model, use in measure.models.items():
        row = price(prices, model)
        tokens = (use.input, use.output, use.cache_read, use.cache_write_5m, use.cache_write_1h)
        total += sum(count * row[kind] for kind, count in zip(KINDS, tokens)) / 1_000_000
    return total
