"""Writes THIRD-PARTY-LICENSES.txt: the licence of every library that is built into Aviary.

Run `python3 scripts/third-party-licences.py <folder>` after `make app`. <folder> holds the sources
of the Swift packages, such as `.build/xcode/SourcePackages/checkouts`. The Go modules come from
the module cache.
"""

import glob
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GO = os.environ.get("GO", "go")
# What is built into the app: the module, and the system it runs on.
GO_MODULES = {
    "gateway": "darwin",
    "imagebuilder": "darwin",
    "helpers/av-diff": "darwin",
    "go/client": "darwin",
    "guest/linux": "linux",
}


def texts(folder):
    names = sorted(
        n for n in os.listdir(folder) if re.match(r"(?i)^(licen[cs]e|copying|notice)(\.(txt|md))?$", n)
    )
    if not any(not n.lower().startswith("notice") for n in names):
        sys.exit(f"no licence in {folder}")
    parts = []
    for name in names:
        with open(os.path.join(folder, name), encoding="utf-8") as file:
            parts.append(file.read().strip("\n"))
    return "\n\n".join(parts)


def swift(checkouts):
    found = {}
    for path in ("Package.resolved", "shared/AviaryAccount/Package.resolved"):
        with open(os.path.join(ROOT, path), encoding="utf-8") as file:
            for pin in json.load(file)["pins"]:
                address = pin["location"].removesuffix(".git")
                state = pin["state"]
                version = state.get("version") or state["revision"][:12]
                found[f"{address.removeprefix('https://')} {version}"] = texts(
                    os.path.join(checkouts, address.rsplit("/", 1)[1])
                )
    # A package that only the app uses stands in project.yml, not in a Package.resolved.
    with open(os.path.join(ROOT, "project.yml"), encoding="utf-8") as file:
        lines = [line.strip() for line in file]
    for at, line in enumerate(lines):
        if line.startswith("url: "):
            address = line.removeprefix("url: ").removesuffix(".git")
            if not lines[at + 1].startswith("exactVersion: "):
                sys.exit(f"no exact version of {address} in project.yml")
            version = lines[at + 1].removeprefix("exactVersion: ")
            found[f"{address.removeprefix('https://')} {version}"] = texts(
                os.path.join(checkouts, address.rsplit("/", 1)[1])
            )
    return found


def go():
    found = {}
    form = "{{with .Module}}{{if not .Main}}{{.Path}} {{.Version}}\t{{.Dir}}{{end}}{{end}}"
    for module, system in GO_MODULES.items():
        out = subprocess.run(
            [GO, "list", "-deps", "-f", form, "./cmd/..."] if os.path.isdir(os.path.join(ROOT, module, "cmd"))
            else [GO, "list", "-deps", "-f", form, "./..."],
            cwd=os.path.join(ROOT, module),
            env={**os.environ, "GOWORK": "off", "GOOS": system, "GOARCH": "arm64", "CGO_ENABLED": "0"},
            capture_output=True, text=True, check=True,
        ).stdout
        for line in out.splitlines():
            if line and "github.com/iRavenIO/aviary" not in line:
                name, folder = line.split("\t")
                found[name] = texts(folder)
    root = subprocess.run([GO, "env", "GOROOT"], capture_output=True, text=True, check=True).stdout.strip()
    places = [root] + glob.glob(os.path.join(root, ".."))
    licence = next(p for p in places if os.path.exists(os.path.join(p, "LICENSE")))
    found["The Go standard library"] = texts(licence)
    return found


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    found = {**swift(sys.argv[1]), **go()}
    line = "=" * 80
    with open(os.path.join(ROOT, "THIRD-PARTY-LICENSES.txt"), "w", encoding="utf-8") as file:
        file.write("The libraries that are built into Aviary, each with its licence.\n")
        for name in sorted(found, key=str.lower):
            file.write(f"\n{line}\n{name}\n{line}\n\n{found[name]}\n")
    print(f"{len(found)} libraries")


if __name__ == "__main__":
    main()
