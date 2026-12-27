"""python -m aviary_bench --gate G2 --ceiling 60 --task <name> ...

A paid gate is run by a person, by hand, in a terminal.
"""

import argparse
import os
import pwd
import sys
from pathlib import Path

from aviary_bench import driver, guard, measures, money, paid, standin
from aviary_bench.ledger import LedgerError

RESULTS = Path(__file__).resolve().parents[2] / "results"


def paid_folder() -> Path:
    """Where the paid gates keep their ledgers and results: one place for each account, outside
    any checkout, so that a second checkout cannot start the sum at zero. Taken from the account
    and not from HOME."""
    return Path(pwd.getpwuid(os.getuid()).pw_dir) / ".local" / "state" / "aviary-bench"


def main(given: list[str], paid_root: Path | None = None) -> int:
    """`paid_root` is for the tests; the command line has no way to set it."""
    parser = argparse.ArgumentParser(prog="aviary_bench", allow_abbrev=False)
    parser.add_argument("--gate", required=True)
    parser.add_argument("--ceiling", help="the most to spend, in dollars")
    parser.add_argument("--task", action="append", help="a task's name; repeat for each")
    parser.add_argument("--results", type=Path, help="the results folder of the stand-in gate")
    parser.add_argument("--prices", type=Path, default=money.PRICES)
    read = parser.parse_args(given)
    terminal = guard.Terminal()
    try:
        gate = driver.load_gate(read.gate, read.task)
        ceiling = money.amount(read.ceiling) if read.ceiling else gate.ceiling
        prices = money.load_prices(read.prices)
        if gate.paid:
            if read.results:
                raise guard.Refused("--results: a paid gate has one folder and takes no other")
            results = (paid_root or paid_folder()) / gate.name
            runner = paid.PaidRunner(paid.PLACES)  # refuses: no place is built
            done = driver.drive(gate, ceiling, results, prices, runner, terminal)
        else:
            results = read.results or RESULTS / gate.name
            with standin.start(results / "standin-requests.jsonl") as (port, check):
                runner = standin.runner(port, check)
                done = driver.drive(gate, ceiling, results, prices, runner, terminal)
        return 0 if done else 1
    except (guard.Refused, LedgerError, money.UnknownPrice, measures.MeasureError) as error:
        print(f"refused: {error}", file=sys.stderr)
        return 2
    except KeyboardInterrupt:
        print("\nstopped; the same command goes on from here", file=sys.stderr)
        return 130


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
