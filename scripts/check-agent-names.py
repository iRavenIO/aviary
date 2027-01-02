#!/usr/bin/env python3
"""Finds the names of coding agents and model providers in code that should not know them.

An agent is a definition. Code outside the places in ALLOWED names no agent and no provider. What still
does is written in scripts/agent-names.allow, one line per file: the count, the task that removes it
(`none` when none is planned), the path. That file only shrinks.

Reads tracked files only. Usage, from the repository root:

    scripts/check-agent-names.py              checks the repository against the allow file
    scripts/check-agent-names.py --list       prints every name found: path, line, kind, text
    scripts/check-agent-names.py --shrink     lowers the allow file to what is there; never raises it
    scripts/check-agent-names.py --self-test  checks this script on small made-up trees

`--rev <commit>` after the first, or with `--list`, reads that commit and not the working tree.

What counts:
- a name in code, in a string, in a text for people, and in the path of the file (once);
- not a name in a comment: it explains, it decides nothing. `--list` shows it as `comment`;
- not a name inside another word: a name starts and ends where a word of an identifier does;
- not the product Claude Desktop, which is a feature of its own and no agent of a run.
"""
import json
import os
import re
import subprocess
import sys
import tempfile

ALLOW_FILE = "scripts/agent-names.allow"
AGENTS = "apps/Aviary/Resources/agents/"
RULES = "apps/Aviary/Resources/built-in-rules/rules.json"

# Names that no definition holds: the next agent, and the one that was planned and left out.
SPELLINGS = ("opencode", "droid")

# Where a name may stand. Each line says why.
ALLOWED = [re.compile(p) for p in (
    r"^apps/Aviary/Resources/agents/",          # the definitions
    r"^apps/Aviary/Resources/built-in-rules/",  # the rules table
    r"^shared/defaults/",                       # the default tree, which lists the agents
    r"^apps/Aviary/Resources/rules/",           # the request schemas that the decoders check with
    r"^gateway/internal/(anthropic|openai|modelcheck)/",  # the decoders of the gateway
    r"^gateway/internal/proxy/decoders\.go$",   # the list of the decoders
    r"(^|/)Tests/|^tests/|_test\.go$|(^|/)testdata/",  # tests and fixtures
    r"^gateway/internal/standin/",              # the stand-in model server, only built for tests
    r"^api/run/v[0-9]+/examples/",               # requests that somebody could send, with real ids
    r"^benchmarks/",                            # compares named agents, and refuses the paid providers
    r"^docs/|\.md$|^spikes/",                   # documents, and trials that are no part of the product
    r"(^|/)Generated/",                         # written from the schemas, which are read
    r"^go/files/live/starters\.txt$",            # names that programs of a Mac obey in a project, as data
    r"^images/licenses/",                       # the licence of each agent that an image for everybody holds
    r"^images/pins-amd64\.json$",               # where each program is downloaded, with its checksum
    r"^scripts/update-pins\.py$",               # asks each publisher for its newest version; not in the product
    r"^scripts/(check-agent-names\.py|agent-names\.allow)$",
)]
# The files of the Claude Desktop feature (not in scope, stays as it is).
DESKTOP_FILE = re.compile(r"(^|/)[^/]*desktop[^/]*$", re.I)
DESKTOP_NEXT = re.compile(r"[ _-]?desktop", re.I)

# The tasks that remove a file's names; `none` where the plan has no task for some.
TASK = re.compile(r"^(none|A\.\d+)(,(none|A\.\d+))*$")
HASH_COMMENT = re.compile(r"^[ \t]*#.*$", re.M)
HASH_FILES = (".sh", ".py", ".yml", ".yaml", ".toml", ".tmpl", "Makefile")
C_TOKEN = {
    ".swift": re.compile(r'//[^\n]*|/\*|#*"""|#*"|[()]'),
    ".go": re.compile(r"//[^\n]*|/\*|\"(?:\\.|[^\"\\\n])*\"|`[^`]*`|'(?:\\.|[^'\\\n])+'"),
}


def names_of(definitions, rules):
    """The names, from the definitions and the hosts of the rules that carry a sign-in."""
    found = set(SPELLINGS)
    for definition in definitions:
        found |= {definition["id"], definition["name"], definition["command"]}
    for group in rules.values():
        for rule in group:
            if rule.get("credential"):
                found.add(rule["host"].split(".")[-2])
    words = {tuple(re.findall(r"[a-z0-9]+", name.lower())) for name in found}
    # A name that starts with a shorter one is found through it.
    return sorted(w for w in words if not any(w[:n] in words for n in range(1, len(w))))


def pattern_of(names):
    return re.compile("|".join("[-_ ]?".join(map(re.escape, n)) for n in names), re.I)


def is_word(text, start, end):
    """Whether text[start:end] starts and ends where a word of an identifier does."""
    before, after = text[start - 1:start], text[end:end + 1]
    if before.isalpha() and not (text[start].isupper()
                                 and (before.islower() or text[start + 1:start + 2].islower())):
        return False
    if not after.isalpha():
        return True
    if after.isupper():
        return text[end - 1].islower() or text[end + 1:end + 2].islower()
    return after == "s" and not text[end + 1:end + 2].isalpha()


def block_comment_end(text, at, nested):
    depth, at = 1, at + 2
    while depth:
        mark = re.compile(r"/\*|\*/").search(text, at)
        if not mark:
            return len(text)
        at = mark.end()
        if mark.group() == "*/":
            depth -= 1
        elif nested:
            depth += 1
    return at


def swift_string_end(text, start, opener, spans):
    """The end of a Swift string. The code inside `\\( )` is read as code."""
    hashes = "#" * opener.count("#")
    quote = opener.lstrip("#")
    line_end = "" if len(quote) > 1 else r"|\n"
    mark = re.compile(re.escape(quote + hashes) + r"|\\" + hashes + r"(\(|.)" + line_end, re.S)
    at = start + len(opener)
    while True:
        found = mark.search(text, at)
        if not found:
            return len(text)
        at = found.end()
        if found.group(1) == "(":
            at = c_spans(text, ".swift", spans, at)
        elif found.group(1) is None:
            return at


def c_spans(text, kind, spans, at=0):
    """Adds (start, end, what) of each comment and string. Inside `\\( )` it stops at the `)`."""
    inner, depth = at > 0, 0
    while True:
        found = C_TOKEN[kind].search(text, at)
        if not found:
            return len(text)
        token, start, at = found.group(), found.start(), found.end()
        if token.startswith("//"):
            spans.append((start, at, "comment"))
        elif token == "/*":
            at = block_comment_end(text, start, kind == ".swift")
            spans.append((start, at, "comment"))
        elif token == "(":
            depth += 1
        elif token == ")":
            if inner and depth == 0:
                return at
            depth -= 1
        else:
            if kind == ".swift":
                at = swift_string_end(text, start, token, spans)
            spans.append((start, at, "text" if re.search(r"\w,? \w", text[start:at]) else "code"))


def hits(path, text, pattern):
    """(line, kind, line's text) of each name; the kinds: path, code, text, comment."""
    out = []
    whole = "/" + path
    # A file or a folder is often one lower-case word, so in a path only the start is asked for.
    if any(is_word(whole, m.start(), m.end()) or whole[m.start() - 1] in "/-_." for m in pattern.finditer(whole)):
        out.append((0, "path", path))
    found = [m for m in pattern.finditer(text) if is_word(text, m.start(), m.end())
             and not DESKTOP_NEXT.match(text, m.end())]
    if not found:
        return out
    spans, kind = [], os.path.splitext(path)[1]
    if kind in C_TOKEN:
        c_spans(text, kind, spans)
    elif path.endswith(HASH_FILES):
        spans = [(m.start(), m.end(), "comment") for m in HASH_COMMENT.finditer(text)]
    for match in found:
        around = [s for s in spans if s[0] <= match.start() < s[1]]
        # The innermost: a comment or a string inside an interpolation wins over the string.
        what = min(around, key=lambda s: s[1] - s[0])[2] if around else "code"
        line = text.count("\n", 0, match.start()) + 1
        out.append((line, what, text.splitlines()[line - 1].strip()))
    return out


def git(root, *args, data=None):
    return subprocess.run(["git", "-C", root, *args], input=data, check=True, capture_output=True).stdout


def read_tree(root, rev):
    """path -> bytes of the tracked files that may hold no name, and of the definitions."""
    listing = ["ls-tree", "-rz", "--name-only", rev] if rev else ["ls-files", "-z"]
    paths = [p for p in git(root, *listing).decode().split("\0") if p]
    paths = [p for p in paths if p == RULES or p.startswith(AGENTS) or not is_allowed(p)]
    tree = {}
    if rev:
        out = git(root, "cat-file", "--batch", data="".join(f"{rev}:{p}\n" for p in paths).encode())
        at = 0
        for path in paths:
            end = out.index(b"\n", at)
            header = out[at:end].split()
            size = int(header[2])
            if header[1] == b"blob":
                tree[path] = out[end + 1:end + 1 + size]
            at = end + size + 2
        return tree
    for path in paths:
        full = os.path.join(root, path)
        if os.path.isfile(full) and not os.path.islink(full):
            with open(full, "rb") as handle:
                tree[path] = handle.read()
    return tree


def is_allowed(path):
    return bool(DESKTOP_FILE.search(path)) or any(p.search(path) for p in ALLOWED)


def find(root, rev=None):
    """path -> its hits, for every file outside the allowed places that has one."""
    tree = read_tree(root, rev)
    definitions = [json.loads(b) for p, b in tree.items() if p.startswith(AGENTS) and p.endswith(".json")]
    if not definitions or RULES not in tree:
        raise SystemExit(f"check-agent-names: no definition in {AGENTS} or no {RULES}")
    pattern = pattern_of(names_of(definitions, json.loads(tree[RULES])))
    out = {}
    for path in sorted(tree):
        if is_allowed(path) or b"\0" in tree[path]:
            continue
        found = hits(path, tree[path].decode("utf-8", "replace"), pattern)
        if found:
            out[path] = found
    return out


def counts(found):
    sums = {p: sum(1 for h in hs if h[1] != "comment") for p, hs in found.items()}
    return {p: n for p, n in sums.items() if n}


def read_allow(text):
    """path -> (count, task), the head of the file, and what is wrong in it."""
    entries, head, wrong = {}, [], []
    for line in text.splitlines():
        if not line.strip() or line.startswith("#"):
            head.append(line)
            continue
        parts = line.split(None, 2)
        if len(parts) != 3 or not parts[0].isdigit() or parts[0] == "0" or not TASK.match(parts[1]):
            wrong.append(f"{ALLOW_FILE}: cannot read the line: {line}")
        elif parts[2] in entries:
            wrong.append(f"{ALLOW_FILE}: {parts[2]} is there twice")
        else:
            entries[parts[2]] = (int(parts[0]), parts[1])
    return entries, head, wrong


def write_allow(entries, head):
    lines = [f"{n:>4}  {task:<14} {path}" for path, (n, task) in sorted(entries.items())]
    return "\n".join(head + lines) + "\n"


def problems(now, entries):
    out = []
    for path in sorted(set(now) | set(entries)):
        have, may = now.get(path, 0), entries.get(path, (0, ""))[0]
        if have > may and not may:
            out.append(f"{path}: {have} names of an agent or a provider in a file that had none")
        elif have > may:
            out.append(f"{path}: {have} names of an agent or a provider, {may} allowed")
        elif have < may:
            out.append(f"{path}: {have} names left, {may} written; run {sys.argv[0]} --shrink")
    return out


def grown(entries, earlier):
    """What the allow file gained since an earlier version of it. A renamed file may move its line."""
    out = [f"{ALLOW_FILE}: {path} went up from {earlier[path][0]} to {n}"
           for path, (n, _) in sorted(entries.items()) if path in earlier and n > earlier[path][0]]
    total, before = sum(n for n, _ in entries.values()), sum(n for n, _ in earlier.values())
    if total > before:
        out.append(f"{ALLOW_FILE}: the sum went up from {before} to {total}")
    return out


def shrink(now, entries):
    """The allow file lowered to what is there. A line moves with a file that was renamed."""
    kept = {p: (min(n, now[p]), task) for p, (n, task) in entries.items() if p in now}
    gone = {p: e for p, e in entries.items() if p not in now}
    for path in sorted(set(now) - set(entries)):
        same = [p for p in gone if os.path.basename(p) == os.path.basename(path) and gone[p][0] >= now[path]]
        same = same or [p for p in gone if gone[p][0] == now[path]]
        if len(same) == 1:
            kept[path] = (now[path], gone.pop(same[0])[1])
    return kept


def earlier_allow(root):
    """The allow file of the last commit and of the one before it, where they have one."""
    for rev in ("HEAD", "HEAD^"):
        shown = subprocess.run(["git", "-C", root, "show", f"{rev}:{ALLOW_FILE}"], capture_output=True)
        if shown.returncode == 0:
            yield read_allow(shown.stdout.decode())[0]


def check(root, rev=None):
    with open(os.path.join(root, ALLOW_FILE), encoding="utf-8") as handle:
        entries, _, out = read_allow(handle.read())
    now = counts(find(root, rev))
    out += problems(now, entries)
    for earlier in earlier_allow(root):
        out += [line for line in grown(entries, earlier) if line not in out]
    return out, now


def self_test():
    agent = json.dumps({"id": "robin-code", "name": "Robin Code", "command": "robin"})
    rules = json.dumps({"a": [{"host": "api.nestai.com", "credential": "k"}, {"host": "models.dev"}]})
    base = {AGENTS + "robin.json": agent, RULES: rules}

    with tempfile.TemporaryDirectory() as root:
        def put(path, text):
            full = os.path.join(root, path)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", encoding="utf-8") as handle:
                handle.write(text)
            git(root, "add", "-A")

        def commit():
            git(root, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false",
                "-c", "core.hooksPath=/dev/null", "commit", "-qm", "x")

        def says(*parts):
            out = check(root)[0]
            assert len(out) == len(parts), out
            assert all(part in line for part, line in zip(parts, out)), out

        def run_shrink():
            with open(os.path.join(root, ALLOW_FILE), encoding="utf-8") as handle:
                entries, head, _ = read_allow(handle.read())
            put(ALLOW_FILE, write_allow(shrink(counts(find(root)), entries), head))

        git(root, "init", "-q")
        for path, text in base.items():
            put(path, text)
        two = 'let a = "robin"\nlet nestAIKey = 1\n'
        put("a/x.swift", two)
        put(ALLOW_FILE, "# head\n2 A.4 a/x.swift\n")
        commit()
        says()
        # One more, one fewer, and back.
        put("a/x.swift", two + "let robinHome = 2\n")
        says("a/x.swift: 3 names of an agent or a provider, 2 allowed")
        run_shrink()
        says("3 names of an agent or a provider, 2 allowed")
        put("a/x.swift", 'let a = "robin"\n')
        says("a/x.swift: 1 names left, 2 written")
        run_shrink()
        says()
        # The allow file cannot be raised again, by one line or by a new one.
        commit()
        put("a/x.swift", two)
        put(ALLOW_FILE, "# head\n2 A.4 a/x.swift\n")
        says("a/x.swift went up from 1 to 2", "the sum went up from 1 to 2")
        put("a/x.swift", 'let a = "robin"\n')
        put(ALLOW_FILE, "# head\n1 A.4 a/x.swift\n")
        # A new file, and a new name in a file that had none.
        put("a/new.go", "package a\n")
        says()
        put("a/new.go", 'package a\n\nconst k = "ROBIN_HOME"\n')
        says("a/new.go: 1 names of an agent or a provider in a file that had none")
        run_shrink()
        says("a/new.go: 1 names")
        # A comment, a word inside a word, and the allowed places do not count.
        put("a/new.go", "package a\n\n// robin\n/* Robin */\nvar robinson, probin, nestair, models int\n")
        put("a/run.sh", "# robin\necho hello\n")
        put("a/b_test.go", 'const k = "robin"\n')
        put("a/Tests/b.swift", 'let k = "robin"\n')
        put("a/README.md", "Robin\n")
        says()
        # What looks like a comment inside a string is none, also after an interpolation.
        put("a/new.go", 'package a\n\nconst u = "https://robin.example"\n')
        says("a/new.go: 1 names")
        put("a/new.go", "package a\n")
        put("a/y.swift", 'let u = "\\(b ? "https://x" : f("robin")) // robin" // robin\n')
        says("a/y.swift: 2 names")
        # A name in the path of a file is one name.
        put("a/y.swift", "")
        put("a/robinstate.go", "")
        says("a/robinstate.go: 1 names")
        git(root, "rm", "-qf", "a/robinstate.go")
        put("a/RobinState.swift", "")
        says("a/RobinState.swift: 1 names")
        git(root, "rm", "-qf", "a/RobinState.swift")
        # A renamed file: both paths are named, and the line moves with it.
        git(root, "mv", "a/x.swift", "a/z.swift")
        says("a/x.swift: 0 names left, 1 written", "a/z.swift: 1 names")
        run_shrink()
        says()
        with open(os.path.join(root, ALLOW_FILE), encoding="utf-8") as handle:
            assert handle.read() == "# head\n   1  A.4            a/z.swift\n"
        commit()
        assert counts(find(root, "HEAD")) == counts(find(root)) == {"a/z.swift": 1}
        put(ALLOW_FILE, "1 soon a/z.swift\n")
        says("cannot read the line", "a/z.swift: 1 names")
    words = pattern_of([("robin",), ("nestai",), ("chat", "x")])
    for text, count in {"MatchesNestAIKey nestaiKey NESTAI_KEY NestAIs": 4, "ROBINS RobinS robins": 2,
                        "HTTPRobin": 1, "robin2 _robin .robin/x": 3, "Robin Desktop RobinDesktopRow": 0,
                        "chat-x ChatX chat_x chatxy": 3}.items():
        found = len(hits("p", text, words))
        assert found == count, (text, found)
    print("check-agent-names: self-test passed")


def main():
    args = sys.argv[1:]
    rev = None
    if len(args) >= 2 and args[-2] == "--rev":
        rev, args = args[-1], args[:-2]
    if args == ["--self-test"] and not rev:
        self_test()
        return 0
    if args == ["--list"]:
        for path, found in find(".", rev).items():
            for line, kind, text in found:
                print(f"{path}:{line}:{kind}: {text[:160]}")
        return 0
    if args == ["--shrink"] and not rev:
        with open(ALLOW_FILE, encoding="utf-8") as handle:
            entries, head, wrong = read_allow(handle.read())
        if wrong:
            print("\n".join(wrong), file=sys.stderr)
            return 1
        with open(ALLOW_FILE, "w", encoding="utf-8") as handle:
            handle.write(write_allow(shrink(counts(find(".")), entries), head))
    elif args:
        print(__doc__, file=sys.stderr)
        return 2
    found, now = check(".", rev)
    for line in found:
        print(line, file=sys.stderr)
    if found:
        print(f"check-agent-names: {len(found)} problems. An agent is a definition; see the head of this script.", file=sys.stderr)
        return 1
    print(f"check-agent-names: {sum(now.values())} names left in {len(now)} files, all in {ALLOW_FILE}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
