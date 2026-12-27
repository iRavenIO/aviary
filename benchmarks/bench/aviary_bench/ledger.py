"""The money and the attempts of one gate, in a file that only grows.

An attempt is written before it starts, with the most it may cost, and again when it ends. An
attempt without an end counts with that most. So a stop at any moment loses no money from the
sum, and a second read counts nothing twice.
"""

import fcntl
import json
import os
from decimal import Decimal
from pathlib import Path


class LedgerError(RuntimeError):
    pass


class Ledger:
    def __init__(self, path: Path, header: dict):
        path.parent.mkdir(parents=True, exist_ok=True)
        self._file = open(path, "a+b")
        try:
            fcntl.flock(self._file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            self._file.close()
            raise LedgerError("another driver is using these results") from None
        self.attempts: dict[str, dict] = {}
        try:
            self._read(header)
        except BaseException:
            self._file.close()
            raise

    def _read(self, header: dict) -> None:
        self._file.seek(0)
        data = self._file.read()
        whole = data[: data.rfind(b"\n") + 1]
        if len(whole) != len(data):  # cut off while it was written
            self._file.truncate(len(whole))
        lines = [json.loads(line) for line in whole.splitlines()]
        if not lines:
            self._write({"type": "header", **header})
            return
        if lines[0] != {"type": "header", **header}:
            raise LedgerError(
                "these results belong to another gate, task list, seed or configuration"
            )
        for line in lines[1:]:
            entry = self.attempts.setdefault(line["attempt"], {})
            if line["type"] == "start":
                entry.setdefault("slot", line["slot"])
                entry.setdefault("reserve", Decimal(line["reserve"]))
            elif "cost" not in entry:
                entry.update(cost=Decimal(line["cost"]), outcome=line["outcome"])
                if line.get("reported") is not None:
                    entry["reported"] = Decimal(line["reported"])

    def _write(self, line: dict) -> None:
        self._file.write((json.dumps(line, sort_keys=True) + "\n").encode())
        self._file.flush()
        os.fsync(self._file.fileno())

    def start(self, attempt: str, slot: str, reserve: Decimal) -> None:
        if attempt in self.attempts:
            raise LedgerError(f"the attempt {attempt} was already made")
        self.attempts[attempt] = {"slot": slot, "reserve": reserve}
        self._write({"type": "start", "attempt": attempt, "slot": slot, "reserve": str(reserve)})

    def end(self, attempt: str, outcome: str, cost: Decimal, reported: Decimal | None = None) -> None:
        """`cost` is what counts against the ceiling, `reported` what the sources said."""
        line = {"type": "end", "attempt": attempt, "outcome": outcome, "cost": str(cost)}
        self.attempts[attempt].update(cost=cost, outcome=outcome)
        if reported is not None:
            self.attempts[attempt]["reported"] = reported
            line["reported"] = str(reported)
        self._write(line)

    def close_lost(self) -> None:
        """Ends what a stop left open, at the most it may have cost."""
        for attempt, entry in self.attempts.items():
            if "cost" not in entry:
                self.end(attempt, "lost", entry["reserve"])

    def spent(self) -> Decimal:
        return sum((e.get("cost", e["reserve"]) for e in self.attempts.values()), Decimal(0))

    def outcomes(self, slot: str) -> list[str]:
        return [e.get("outcome", "lost") for e in self.attempts.values() if e["slot"] == slot]

    def close(self) -> None:
        self._file.close()
