"""The pinned configuration of each side.

A side is one JSON file. All sides hold the same keys and values but for `place`, so a
difference between two sides can only be a difference of the place (rule 1).
The model and the effort are not here: they belong to the gate, and are the same for all sides.
"""

import hashlib
import json
from pathlib import Path

SIDES_DIR = Path(__file__).resolve().parent.parent / "sides"
NAMES = ("A", "B", "C")
KEYS = frozenset(
    {"agent", "benchmark", "harbor", "network", "place", "repeats", "telemetry", "timeouts", "vm"}
)


class SideError(ValueError):
    pass


def _no_duplicates(pairs):
    out = dict(pairs)
    if len(out) != len(pairs):
        raise SideError("a key is written twice")
    return out


def load(name: str, folder: Path = SIDES_DIR) -> dict:
    if name not in NAMES:
        raise SideError(f"no side {name!r}")
    data = json.loads(
        (folder / f"side-{name.lower()}.json").read_text(), object_pairs_hook=_no_duplicates
    )
    if set(data) != KEYS:
        raise SideError(f"side {name} has other keys than {sorted(KEYS)}")
    return data


def differences(one: object, other: object, path: str = "") -> list[str]:
    """The dotted paths at which two configurations differ."""
    if isinstance(one, dict) and isinstance(other, dict):
        found = []
        for key in sorted(set(one) | set(other)):
            where = f"{path}.{key}" if path else key
            if key not in one or key not in other:
                found.append(where)
            else:
                found += differences(one[key], other[key], where)
        return found
    return [] if type(one) is type(other) and one == other else [path]


def digest(config: object) -> str:
    """One value for one configuration, whatever the order in the file."""
    text = json.dumps(config, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(text.encode()).hexdigest()
