#!/usr/bin/env python3
"""Checks that every directory a person would open has a README.md and that its links resolve.

Reads the tracked files only and changes nothing. Usage, from the repository root:

    scripts/check-readmes.py              checks the repository
    scripts/check-readmes.py --self-test  checks this script on small made-up trees
"""
import os
import re
import subprocess
import sys
import tempfile

# Directories that hold generated files, test data or bundled assets. A directory below one of
# them needs no README either.
SKIP_NAMES = {"testdata", "Generated", "__pycache__", "__Snapshots__"}
SKIP_SUFFIXES = (".xcassets", ".xcodeproj", ".iconset")
# The README of these names what every folder below it is.
SKIP_BELOW = ("tests/fixtures",)
# A folder of a test target below its `Tests` directory; the README is in `Tests`.
TEST_TARGET = re.compile(r"(^|/)Tests/")

LINK = re.compile(r"\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")
FENCE = re.compile(r"^(```|~~~).*?^\1", re.S | re.M)


def broken_fence(text):
    """The number of the first line that closes a block of code and goes on, or None."""
    opened = None
    for number, line in enumerate(text.splitlines(), 1):
        mark = re.match(r" {0,3}(`{3,}|~{3,})(.*)", line)
        if not mark:
            continue
        if opened is None:
            opened = mark[1]
        elif mark[1][0] == opened[0] and len(mark[1]) >= len(opened):
            if mark[2].strip():
                return number
            opened = None
    return None


def needs_readme(directory):
    # GitHub shows .github/README.md as the front page instead of the one at the root.
    if directory == ".github" or directory.startswith(".github/"):
        return False
    if any(p in SKIP_NAMES or p.endswith(SKIP_SUFFIXES) for p in directory.split("/")):
        return False
    if any(directory.startswith(top + "/") for top in SKIP_BELOW):
        return False
    return not TEST_TARGET.search(directory)


def directories(files):
    found = {""}
    for name in files:
        parent = os.path.dirname(name)
        while parent:
            found.add(parent)
            parent = os.path.dirname(parent)
    return sorted(d for d in found if needs_readme(d))


def problems(root, files):
    out = []
    for directory in directories(files):
        name = os.path.join(directory, "README.md")
        if name not in files:
            out.append(f"{directory or '.'}: no README.md")
    for name in sorted(files):
        if os.path.basename(name) != "README.md":
            continue
        with open(os.path.join(root, name), encoding="utf-8") as handle:
            text = handle.read()
        line = broken_fence(text)
        if line:
            out.append(f"{name}:{line}: text after a closing fence")
        text = FENCE.sub("", text)
        for target in LINK.findall(text):
            path = target.split("#", 1)[0]
            if not path or re.match(r"[a-z][a-z0-9+.-]*:", path):
                continue
            if not os.path.exists(os.path.join(root, os.path.dirname(name), path)):
                out.append(f"{name}: the link {target} leads nowhere")
    return out


def tracked():
    listed = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
        check=True, capture_output=True, text=True).stdout.split("\0")
    return {name for name in listed if name and os.path.exists(name)}


def self_test():
    def run(tree):
        with tempfile.TemporaryDirectory() as root:
            for name, text in tree.items():
                path = os.path.join(root, name)
                os.makedirs(os.path.dirname(path), exist_ok=True)
                with open(path, "w", encoding="utf-8") as handle:
                    handle.write(text)
            return problems(root, set(tree))

    good = {"README.md": "[a](a/README.md) [web](https://example.com) [here](#x)", "a/README.md": "x",
            "a/b.go": "", "a/testdata/case/in": "", "a/Tests/README.md": "", "a/Tests/T/x.swift": ""}
    assert run(good) == [], run(good)
    assert run({"README.md": "", "a/b/c.go": "", "a/README.md": ""}) == ["a/b: no README.md"]
    assert run({"README.md": "[x](gone.md)"}) == ["README.md: the link gone.md leads nowhere"]
    assert run({"README.md": "```\n[x](gone.md)\n```\n"}) == []
    assert run({"README.md": "```\nx\n``` and more\n"}) == ["README.md:3: text after a closing fence"]
    assert run({"README.md": "````\n```sh\n````\n```yaml\na\n```\n"}) == []
    print("check-readmes: self-test passed")


def main():
    if sys.argv[1:] == ["--self-test"]:
        self_test()
        return 0
    found = problems(".", tracked())
    for line in found:
        print(line, file=sys.stderr)
    if found:
        print(f"check-readmes: {len(found)} problems", file=sys.stderr)
        return 1
    print("check-readmes: every directory has a README and every link resolves")
    return 0


if __name__ == "__main__":
    sys.exit(main())
