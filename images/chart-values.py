#!/usr/bin/env python3
"""Writes the published images into the values of a chart folder, each by its digest. Usage:

    python3 -I images/chart-values.py --chart <folder> --registry <host/path> --agents <names>
        system=sha256:... keeper=sha256:... base=sha256:... agents=sha256:...

The folder is one that scripts/chart-release.sh wrote. A value that is already set is refused.
"""
import argparse
import os
import re
import sys

IMAGES = ("system", "keeper", "base", "agents")


def fill(text, registry, digests, agents):
    if not re.fullmatch(r"[a-z0-9][a-z0-9.-]*(/[a-z0-9][a-z0-9._-]*)+", registry):
        raise ValueError(f"{registry!r} is not a registry with a path")
    if not re.fullmatch(r"[a-z0-9-]+(,[a-z0-9-]+)*", agents):
        raise ValueError(f"{agents!r} is not a list of agents")
    if sorted(digests) != sorted(IMAGES):
        raise ValueError(f"the images are {', '.join(IMAGES)}")
    for name, digest in digests.items():
        if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
            raise ValueError(f"{name}: {digest!r} is not a digest")
    at = {name: f"{registry}/aviary-{name}@{digest}" for name, digest in digests.items()}
    lines = (('image: ""', f'image: "{at["system"]}"'),
             ('keeperImage: ""', f'keeperImage: "{at["keeper"]}"'),
             ("  images: []", "  images:\n"
              f'    - {{name: base, reference: "{at["base"]}", for: [command]}}\n'
              f'    - {{name: agents, reference: "{at["agents"]}", for: [{", ".join(agents.split(","))}]}}'))
    for old, new in lines:
        text, count = re.subn(rf"^{re.escape(old)}$", lambda _, new=new: new, text, flags=re.M)
        if count != 1:
            raise ValueError(f"values.yaml has the line {old!r} {count} times, expected one")
    return text


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    for name in ("chart", "registry", "agents"):
        parser.add_argument("--" + name, required=True)
    parser.add_argument("digests", nargs="+")
    args = parser.parse_args()
    path = os.path.join(args.chart, "values.yaml")
    try:
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
        text = fill(text, args.registry, dict(d.split("=", 1) for d in args.digests), args.agents)
    except (OSError, ValueError) as error:
        print(f"chart-values: {error}", file=sys.stderr)
        return 1
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
