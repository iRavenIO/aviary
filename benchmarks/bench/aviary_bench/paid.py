"""The runner of a paid trial: what it must do, and the places it needs. None of them is built,
so as it is every paid gate refuses before it asks for anything.

A place runs one whole trial of its side with Harbor: `run(slot, gate, folder, key, authorised)`
returns a `driver.Ran`. A place that is built must meet all of this:

- It starts nothing without the `guard.Authorisation` it is given.
- It returns `done` only when the agent's command in the container has ended, and says that the
  agent never started only when no agent process was ever started.
- The agent gets `gate.cap` as its own limit (Harbor's `max_budget_usd`), the model and the effort.
- It leaves Harbor's `result.json` and `agent/sessions` in `folder`, and on sides B and C the
  export of the run's record (`aviary run export`) as `record.jsonl`.
- The key is in no argument of a process and no file.
- Side A: the key goes into the environment of the agent's container, the only way there is.
- Sides B and C: the key goes to Aviary's gateway, which adds it to the agent's calls. It never
  enters the VM: not the environment of the run or of the container, and no file in them.
"""

from dataclasses import dataclass

from aviary_bench import guard

KEY_GOES_TO = {"A": "container", "B": "gateway", "C": "gateway"}


@dataclass(frozen=True)
class NotBuilt:
    side: str
    reason: str

    @property
    def key_goes_to(self) -> str:
        return KEY_GOES_TO[self.side]

    def missing(self) -> str | None:
        return self.reason

    def run(self, slot, gate, folder, key, authorised):
        raise guard.Refused(self.reason)


_B = (
    "is not built: the key must go to Aviary's gateway and never into the VM, the run must reach "
    "the model's host and start without a shell for an agent"
)
PLACES = {
    "A": NotBuilt("A", "the place of side A (a plain Linux VM with Podman) is not built"),
    "B": NotBuilt("B", f"the model access of side B {_B}"),
    "C": NotBuilt("C", f"the model access of side C {_B}"),
}


class PaidRunner:
    def __init__(self, places: dict):
        self.places = places

    def missing(self, sides: list[str]) -> list[str]:
        """Why a paid gate with these sides cannot run. Empty: it can."""
        why = []
        for side in sides:
            place = self.places.get(side)
            if place is None:
                why.append(f"there is no place for side {side}")
            elif place.key_goes_to != KEY_GOES_TO[side]:
                why.append(f"the place of side {side} must give the key to the {KEY_GOES_TO[side]}")
            elif reason := place.missing():
                why.append(reason)
        return why

    def __call__(self, slot, gate, folder, key, authorised):
        if not isinstance(authorised, guard.Authorisation):
            raise guard.Refused("no ceiling was typed; no paid trial starts")
        if why := self.missing([slot.side]):
            raise guard.Refused("; ".join(why))
        return self.places[slot.side].run(slot, gate, folder, key, authorised)
