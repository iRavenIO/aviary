"""One command for each gate.

The driver plans the trials in a mixed order, asks a person for the ceiling and the key, runs one
trial at a time, adds up the money after each and stops before a trial that could pass the
ceiling. How a trial runs is the runner's part: a function (slot, gate, folder, key,
authorisation) that returns one of `OUTCOMES` and leaves Harbor's files in the folder.
"""

import json
import random
import signal
from contextlib import contextmanager
from dataclasses import dataclass
from decimal import Decimal
from pathlib import Path

from aviary_bench import guard, leaks, measures, money, sides
from aviary_bench.ledger import Ledger

GATES = Path(__file__).resolve().parent.parent / "gates.json"

# The rule for repeats, written before the first trial (rule 6). `done` counts,
# a time limit and a failed agent included. The others are repeated, the same for every side.
OUTCOMES = ("done", "place-failed", "service-busy", "lost")
REPEATS = 2
# What an agent may pass its own cap by: the program compares after a call, not during it.
OVER_CAP = Decimal("1.1")


@dataclass(frozen=True)
class Ran:
    """What a runner says about one attempt. `done`: the agent's part ended and its command in
    the container has ended too. A runner reports `done` in no other case."""

    outcome: str
    agent_never_started: bool = False


@dataclass(frozen=True)
class Slot:
    task: str
    trial: int
    side: str

    @property
    def name(self) -> str:
        return f"{self.task}.{self.trial}.{self.side}"


@dataclass
class Gate:
    name: str
    paid: bool
    model: str
    effort: str
    sides: list[str]
    tasks: list[str]
    task_count: list[int]  # the least and the most
    trials: int
    expected: Decimal  # for one trial
    cap: Decimal  # for one trial; the agent gets it as its own limit
    ceiling: Decimal  # suggested
    seed: int


def load_gate(name: str, tasks: list[str] | None = None, path: Path = GATES) -> Gate:
    all_gates = json.loads(path.read_text())
    if name not in all_gates:
        raise guard.Refused(f"no gate {name!r}; there are {', '.join(all_gates)}")
    g = all_gates[name]
    return Gate(
        name, g["paid"], g["model"], g["effort"], g["sides"], list(tasks or g["tasks"]),
        g["taskCount"], g["trials"], money.amount(g["expectedPerTrialUsd"]),
        money.amount(g["trialCapUsd"]), money.amount(g["ceilingUsd"]), g["seed"],
    )  # fmt: skip


def order(gate: Gate) -> list[Slot]:
    """Mixed: the blocks of one task and trial in a random order, and in each block the sides in
    a random order. The seed keeps the order over a stop."""
    shuffle = random.Random(gate.seed).shuffle
    blocks = [(task, n) for n in range(1, gate.trials + 1) for task in gate.tasks]
    shuffle(blocks)
    slots = []
    for task, n in blocks:
        names = list(gate.sides)
        shuffle(names)
        slots += [Slot(task, n, side) for side in names]
    return slots


def shown(gate: Gate, ceiling: Decimal) -> str:
    count = len(gate.tasks) * gate.trials * len(gate.sides)
    return (
        f"Gate {gate.name}: {gate.model}, effort {gate.effort}, sides {', '.join(gate.sides)}\n"
        f"Tasks: {', '.join(gate.tasks) or '(none chosen)'}; {gate.trials} trial(s) each\n"
        f"Trials: {count}. Expected cost: ${count * gate.expected:.2f}. "
        f"One trial may cost ${gate.cap:.2f}.\n"
        f"Ceiling: ${ceiling}"
    )


def check(gate: Gate, prices: dict) -> None:
    least, most = gate.task_count
    if not least <= len(set(gate.tasks)) == len(gate.tasks) <= most:
        raise guard.Refused(f"gate {gate.name} needs {least} to {most} different tasks (--task)")
    for task in gate.tasks:
        if not task or not all(c.isalnum() or c in "-_" for c in task):
            raise guard.Refused(f"not a task's name: {task!r}")
    if not gate.sides:
        raise guard.Refused(f"the sides of gate {gate.name} are not chosen")
    money.price(prices, gate.model)


def names_no_cost(folder: Path) -> bool:
    """Whether Harbor's result, if there is one, gives no cost. One that cannot be read may."""
    if not (folder / "result.json").exists():
        return True
    try:
        return measures.from_result(folder).cost_usd is None
    except (OSError, ValueError):
        return False


def trial_cost(folder: Path, prices: dict, side: str) -> Decimal | None:
    """What one trial cost, as the largest figure of its sources: the program's own, the count
    from its session files, and on sides B and C Aviary's record, side calls included. None when
    one of them is missing or not complete."""
    try:
        reported = measures.from_result(folder).cost_usd
        if type(reported) not in (int, float):
            return None
        counts = [measures.from_sessions(folder)]
        if side != "A":
            main, other = measures.from_record(folder / "record.jsonl")
            for model, use in other.models.items():
                main.add(model, use)
            counts.append(main)
        if not all(count.total().calls for count in counts):
            return None
        figures = [Decimal(str(reported))] + [money.cost(count, prices) for count in counts]
    except money.UnknownPrice:
        raise
    except (OSError, ValueError, ArithmeticError):
        return None
    if not all(f.is_finite() and f >= 0 for f in figures):
        return None
    return max(figures)


STOPS = (signal.SIGHUP, signal.SIGTERM)


def _stop(number, frame):
    raise KeyboardInterrupt


@contextmanager
def signals(handler, numbers):
    old = {number: signal.signal(number, handler) for number in numbers}
    try:
        yield
    finally:
        for number, before in old.items():
            signal.signal(number, before)


@contextmanager
def uninterrupted():
    """For the search of the files and the write of the money. A stop that comes during them is
    kept and takes effect when they are done."""
    noted = []
    with signals(lambda number, frame: noted.append(number), (signal.SIGINT, *STOPS)):
        yield
    if noted:
        raise KeyboardInterrupt


def told(found: list[str]) -> str:
    return f"the key was in {', '.join(found)}, or they could not be searched. Revoke the key"


def drive(
    gate: Gate,
    ceiling: Decimal,
    results: Path,
    prices: dict,
    runner,
    terminal: guard.Terminal,
) -> bool:
    """True when every trial was made. `runner` is None when there is none for this gate.
    A hang-up and a termination stop it as Ctrl-C does."""
    with signals(_stop, STOPS):
        return _drive(gate, ceiling, results, prices, runner, terminal)


def _drive(gate, ceiling, results, prices, runner, terminal) -> bool:
    terminal.say(shown(gate, ceiling))
    check(gate, prices)
    header = {
        "gate": gate.name,
        "model": gate.model,
        "effort": gate.effort,
        "tasks": gate.tasks,
        "seed": gate.seed,
        "sides": {name: sides.digest(sides.load(name)) for name in gate.sides},
    }
    if (results / "ledger.jsonl").exists():
        before = Ledger(results / "ledger.jsonl", header)
        spent, made = before.spent(), len(before.attempts)
        before.close()
        terminal.say(
            f"Resume: {made} attempt(s) made, ${spent:.4f} spent, ${ceiling - spent:.4f} left "
            f"of the ceiling."
        )
    authorised, key = None, "spike-not-a-key"
    if gate.paid:
        if not terminal.is_real():
            raise guard.Refused("a paid gate is started by hand in a terminal; there is none here")
        why = runner.missing(gate.sides) if runner else ["there is no runner"]
        if why:
            raise guard.Refused(f"a paid trial cannot run yet: {'; '.join(why)}")
        authorised = guard.ask_ceiling(terminal, ceiling)
        guard.confirm_limit(terminal)
        key = terminal.secret("API key (not shown, not stored): ").strip()
        if len(key) < 8:
            raise guard.Refused("no key was given")
    searched = results / "trials"
    if gate.paid:
        with uninterrupted():
            found = leaks.scan(searched, key)
        if found:
            raise guard.Refused(f"before the first trial: {told(found)}. Nothing was started")
    ledger = Ledger(results / "ledger.jsonl", header)
    late: list[str] = []
    try:
        complete = _trials(gate, ceiling, results, prices, runner, terminal, ledger, key, authorised)
    finally:
        with uninterrupted():
            if gate.paid:
                late = leaks.scan(searched, key)
            ledger.close()
            if late:
                terminal.say(f"At the end: {told(late)}.")
    if late:
        raise guard.Refused(told(late))
    return complete


def _trials(gate, ceiling, results, prices, runner, terminal, ledger, key, authorised) -> bool:
    reserve = gate.cap * OVER_CAP
    ledger.close_lost()
    complete = True
    for slot in order(gate):
        while True:
            made = ledger.outcomes(slot.name)
            if "done" in made:
                break
            if len(made) > REPEATS:
                terminal.say(f"{slot.name}: given up after {len(made)} attempts")
                complete = False
                break
            if ledger.spent() + reserve > ceiling:
                terminal.say(
                    f"Stopped: ${ledger.spent():.4f} spent, and one more trial could pass "
                    f"the ceiling of ${ceiling}."
                )
                return False
            attempt = f"{slot.name}.{len(made) + 1}"
            folder = results / "trials" / attempt
            ledger.start(attempt, slot.name, reserve)
            folder.mkdir(parents=True)
            outcome, booked, reported, unknown = "lost", reserve, None, False
            try:
                ran = runner(slot, gate, folder, key, authorised)
                if ran.outcome not in OUTCOMES:
                    raise ValueError(f"not an outcome: {ran.outcome!r}")
                outcome = ran.outcome
                never = outcome == "place-failed" and ran.agent_never_started
                if never and not (folder / "agent").exists() and names_no_cost(folder):
                    booked = reported = Decimal(0)
                else:
                    reported = trial_cost(folder, prices, slot.side)
                    unknown = outcome == "done" and reported is None
                    # Side A has no source that the agent cannot change.
                    if outcome == "done" and reported is not None and slot.side != "A":
                        booked = reported
                    else:
                        booked = max(reserve, reported or Decimal(0))
            finally:
                # Whatever happened, the key leaves the files and the money is written down.
                with uninterrupted():
                    leaked = leaks.scan(folder, key) if gate.paid else []
                    ledger.end(attempt, outcome, booked, reported)
                    if leaked:
                        terminal.say(f"{attempt}: {told(leaked)}.")
            figure = "not known" if reported is None else f"${reported:.4f}"
            terminal.say(
                f"{attempt}: {outcome}, booked ${booked:.4f}, reported {figure}; "
                f"${ledger.spent():.4f} of ${ceiling}"
            )
            if leaked:
                raise guard.Refused(told(leaked))
            if unknown:
                raise guard.Refused("the cost of the trial is not known; counted at its cap")
            if reported is not None and reported > reserve:
                raise guard.Refused("the trial cost more than its cap allows. Stopped")
    terminal.say(f"Finished: ${ledger.spent():.4f} of ${ceiling}. Results: {results}")
    return complete
