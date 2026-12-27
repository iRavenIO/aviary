#!/usr/bin/env python3
"""Finds raw design values in the app's views, and values and names of the looks before this one.

Three lists, all checked against scripts/design-values.allow, which only shrinks:

- `raw`: a colour, gradient, material, shadow, font size or corner radius that is written in a
  view under apps/Aviary/App, Features or DesignSystem. Every such value stands in
  apps/Aviary/DesignSystem/Tokens.swift and a view names the token.
- `old`: a colour value of the look before the iRaven design,
  or of its first tokens, in any file outside docs/.
- `name`: a name of a colour or a part that the supplement of the design took away (the tints and
  their tiles, the colours of agents, lanes, badges and effort), in a Swift file of apps/Aviary.

Usage, from the repository root:

    scripts/check-design-values.py              checks the repository against the allow file
    scripts/check-design-values.py --list       prints every value found: path, line, list, kind, text
    scripts/check-design-values.py --shrink     lowers the allow file to what is there; never raises it
    scripts/check-design-values.py --self-test  checks this script on a small made-up tree

It reads the working tree: tracked files, and new ones that Git does not ignore. A comment does not
count in the lists `raw` and `name`. An opacity, a line width and a space are not looked for.
"""
import os
import re
import subprocess
import sys
import tempfile

ALLOW_FILE = "scripts/design-values.allow"
VIEWS = re.compile(r"^apps/Aviary/(App|Features|DesignSystem)/(?!Tokens\.swift$)(?!.*Tests/).*\.swift$")
# docs/ holds history and the design itself; the two files of this check name the values.
OUTSIDE_OLD = re.compile(r"^docs/|^scripts/(check-design-values\.py|design-values\.allow)$")

NAMED = (r"(red|green|blue|orange|yellow|pink|purple|gray|grey|white|black|brown|cyan|mint|teal|indigo"
         r"|primary|secondary|tertiary|accentColor|tint|selection)")
TEXT_STYLES = r"(largeTitle|title[23]?|headline|subheadline|body|callout|caption2?|footnote)"
RAW = {
    "colour": [
        r'"#[0-9A-Fa-f]{6}([0-9A-Fa-f]{2})?"', r"\b0x[0-9A-Fa-f]{6}\b",
        r"\b(NS|CG)?Color\(\s*(\.\w+\s*,\s*)?\w*([rR]ed|[wW]hite|[hH]ue|[gG]ray)\s*:\s*[\d.]",
        r"\b(SwiftUI\.)?(NS)?Color\." + NAMED + r"\b", r"\bNSColor\.system\w+",
        r"(?<!av)\.(foregroundStyle|foregroundColor|fill|stroke|strokeBorder|tint|background|border|listRowBackground)"
        r"\(\s*\." + NAMED + r"\b",
        r"[?:=]\s*\.(white|black)\b", r"\breturn \.(white|black)\b",
    ],
    "gradient": [r"\bNSGradient\b|\b(Linear|Radial|Angular|Elliptical|Mesh)?Gradient\s*\(",
                 r"\.(linear|radial|conic|angular|elliptical)?[gG]radient\b(?!\.)"],
    "material": [r"\.(ultraThin|thin|regular|thick|ultraThick|bar)Material\b", r"\bMaterial\.", r"\.glassEffect\(",
                 r"\bNSVisualEffectView\b"],
    "shadow": [r"\.shadow\(", r"\bNSShadow\b", r"\.shadow(Radius|Opacity|Color|Offset)\b"],
    "font": [r"\.system\(\s*(size:\s*[\d.]+|\." + TEXT_STYLES + r")\b", r"\.custom\(\s*\"", r"\bofSize:\s*[\d.]",
             r"\.font\(\s*\." + TEXT_STYLES + r"\b", r"\b\w*([sS]ymbolSize|[fF]ontSize)\s*(:\s*\w+\s*)?=\s*[\d.]"],
    "radius": [r"\b(\w*[cC]ornerRadius|(top|bottom)(Leading|Trailing)Radius)\s*(:\s*\w+\s*)?[:=]\s*[\d.]",
               r"\.cornerRadius\(\s*[\d.]", r"\blet radius\s*(:\s*\w+\s*)?=\s*[\d.]", r"\bcornerSize:"],
}
RAW = {kind: re.compile("|".join(parts)) for kind, parts in RAW.items()}

# Every colour value of Tokens.swift before the iRaven design, without white and black.
OLD = """
    06B6D4 0E7C86 0EA5E9 14151F 14B8A6 151720 152C24 161D30 178273 1B1C24 1C2633 1D202E 1D3424 1E2A33
    212430 253963 261F19 262837 2A2A1C 2C5FC4 2E2A1A 2E8B4E 2F6FD0 2FB5A4 322940 32343A 3A1E1E 3A1F31
    3A4058 3B82F6 3E2E74 3FC1C9 4A24A8 4FD1C5 5198FB 5294F4 58E4EF 5A41AD 5B2FC2 5BB85F 5E6270 5EC15C
    6335C4 6366F1 64748B 686A73 6A7394 6AA5FF 6B3FD4 7048DC 72E09E 7CC4FF 7DED93 7FD3E8 80B3FF 866500
    86839A 8A8E99 8AB4FF 8B5CF6 8E5BEB 8F62C4 8FB8E8 9296A1 9A6A00 9AA0FF 9EC7FF A27BF0 A855F7 A8AEB4
    ABB0B9 B64F42 B7793F B85C00 C2352A C3E88D C9B5F2 C9C7D6 CF4344 D86FA8 E06C9F E2E1EA E4DBFB E5B03A
    E5C04A E5D07A E7862F E7E1FA E8E9EE EC4899 ECEBF3 F0F2F3 F14E4F F4675A F4F3F8 F59AC9 F5A524 F5F4FA
    F96C5A F97316 FF7A6B FF8A1F FFB13F FFC75C
""".split()
# The first tokens of the iRaven design, without the colours of the brand and those still in use.
OLD += """
    0A2830 0B1E27 123039 1A414E 1C3B43 1C8468 235060 24505F 2F7DB5 3F5862 4594BC 4F6771 4FC4A8 649650
    6F858E 6F97A5 6FB4E8 765700 7FDDA8 8085D6 8652BC 8FD6C0 93AFBA 93DDDD 9CC7EA A9C2CB A9DDF0 B2487A
    B38526 B4B8F2 B85F10 B8C7CD B99AE8 C4D4DA CC4A17 CDB4F0 D0688C DDBB94 DDEBE4 E0AEE8 E58FB0 F1F7F9
    F2A65A F2F7F9 F6B3C6 F7D060 F7D584 FF8FA3 FFA17B FFC08A
""".split()
OLD_VALUE = re.compile(r"(?:#|\b0x)(" + "|".join(OLD) + r")(?![0-9A-Fa-f])", re.I)

SWIFT = re.compile(r"^apps/Aviary/.*\.swift$")
TYPES = "(System|User|Context|Assistant|Tool|ToolFailed|Process|File|Files|Net|Blocked|Apply|Gap|Alert|Advisor|Browser)"
OLD_NAME = re.compile(
    r"\b(accentSelected(Text)?|accentMuted|accentChart|quietChosen|sidebarTint|map(Dot|Land|Border)|browserVM"
    r"|runningPill(Text|Background)|CategoryTint|IconTile|SidebarRailTile|tintInk"
    r"|tint(Pink|Orange|Brown|Blue|Sky|Cyan|Teal|Indigo|Violet|Purple|Slate|Amber)"
    r"|agent(ClaudeCode|Codex|Droid|Custom\d|Color)|effortLevel\d|effortColors"
    r"|lane" + TYPES + r"|badge" + TYPES + r"(Background|Text))\b"
    r"|\bav\.(selection|tint|effortLevel|lane|badgeText|badgeBackground)\b")

TOKEN = re.compile(r'"""|"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*.*?\*/', re.S)


def without_comments(text):
    """The text with its comments blanked, line by line as long as before."""
    def blank(match):
        found = match.group()
        return re.sub(r"[^\n]", " ", found) if found.startswith("/") else found
    return TOKEN.sub(blank, text)


def git(root, *args):
    return subprocess.run(["git", "-C", root, *args], check=True, capture_output=True).stdout


def find(root):
    """(list, path) -> its hits: line, kind, text."""
    found = {}
    names = git(root, "ls-files", "-z", "--cached", "--others", "--exclude-standard").decode()
    for path in sorted(set(filter(None, names.split("\0")))):
        full = os.path.join(root, path)
        view, old = VIEWS.match(path), not OUTSIDE_OLD.match(path)
        if not (view or old) or os.path.islink(full) or not os.path.isfile(full):
            continue
        with open(full, "rb") as handle:
            data = handle.read()
        if b"\0" in data[:8192]:
            continue
        text = data.decode("utf-8", "replace")
        if view:
            code = without_comments(text)
            for kind, pattern in RAW.items():
                for match in pattern.finditer(code):
                    add(found, "raw", path, code, match, kind)
        if SWIFT.match(path):
            code = without_comments(text)
            for match in OLD_NAME.finditer(code):
                add(found, "name", path, code, match, "name")
        if old:
            for match in OLD_VALUE.finditer(text):
                add(found, "old", path, text, match, "colour")
    return found


def add(found, which, path, text, match, kind):
    line = text.count("\n", 0, match.start()) + 1
    found.setdefault((which, path), []).append((line, kind, text.splitlines()[line - 1].strip()))


def counts(found):
    return {key: len(hits) for key, hits in found.items()}


WHAT = {"raw": "raw design values", "old": "values of the old look", "name": "names of the old look"}


def read_allow(text):
    """(list, path) -> count; the head of comments; what cannot be read."""
    entries, head, wrong = {}, [], []
    for line in text.splitlines():
        if line.startswith("#"):
            head.append(line)
            continue
        if not line.strip():
            continue
        parts = line.split(None, 2)
        if len(parts) == 3 and parts[0].isdigit() and int(parts[0]) > 0 and parts[1] in WHAT \
                and (parts[1], parts[2]) not in entries:
            entries[(parts[1], parts[2])] = int(parts[0])
        else:
            wrong.append(f"{ALLOW_FILE}: cannot read the line: {line}")
    return entries, head, wrong


def write_allow(entries, head):
    return "\n".join(head + [f"{n:4}  {which}  {path}" for (which, path), n in sorted(entries.items())]) + "\n"


def problems(now, entries):
    out = []
    for key in sorted(set(now) | set(entries)):
        (which, path), have, may = key, now.get(key, 0), entries.get(key, 0)
        what = WHAT[which]
        if have > may:
            out.append(f"{path}: {have} {what}, {may} allowed")
        elif have < may:
            out.append(f"{path}: {have} {what} left, {may} written; run scripts/check-design-values.py --shrink")
    return out


def earlier_allow(root):
    shown = subprocess.run(["git", "-C", root, "show", f"HEAD:{ALLOW_FILE}"], capture_output=True)
    return read_allow(shown.stdout.decode())[0] if shown.returncode == 0 else None


def check(root):
    with open(os.path.join(root, ALLOW_FILE), encoding="utf-8") as handle:
        entries, _, out = read_allow(handle.read())
    now = counts(find(root))
    out += problems(now, entries)
    earlier = earlier_allow(root)
    if earlier is not None:
        for key, n in sorted(entries.items()):
            if n > earlier.get(key, 0):
                out.append(f"{ALLOW_FILE}: {key[1]} went up from {earlier.get(key, 0)} to {n}")
    return out, now


def shrink(root):
    path = os.path.join(root, ALLOW_FILE)
    with open(path, encoding="utf-8") as handle:
        entries, head, wrong = read_allow(handle.read())
    if wrong:
        return wrong
    now = counts(find(root))
    kept = {key: min(n, now[key]) for key, n in entries.items() if key in now}
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(write_allow(kept, head))
    return []


def self_test():
    raw = {
        "colour": ['Color(red: 0.1, green: 0, blue: 0)', 'Color(.sRGB, red: 1, green: 0, blue: 0)', 'HexColor("#0B1E27")',
                   'x.foregroundStyle(.white)', 'Color.black', 'NSColor(srgbRed: 0.5, green: 0, blue: 0, alpha: 1)',
                   'NSColor.systemOrange', 'let c: Color = dark ? .white : other', 'x.fill(.secondary)', 'y.tint(.orange)'],
        "gradient": ['LinearGradient(colors: a, startPoint: .top, endPoint: .bottom)', 'Color.av.accent.gradient',
                     'with: .radialGradient(g, center: c)'],
        "material": ['x.background(.ultraThinMaterial)', 'x.glassEffect()'],
        "shadow": ['x.shadow(radius: r)', 'layer.shadowOpacity = a'],
        "font": ['.font(.system(size: 11, weight: .bold))', '.font(.caption)', '.font(.system(.body, design: .monospaced))',
                 'NSFont.systemFont(ofSize: 12)', 'static let closeSymbolSize: CGFloat = 9', 'Font.custom("X", size: s)'],
        "radius": ['RoundedRectangle(cornerRadius: 6)', 'layer.cornerRadius = 12', 'x.cornerRadius(8)',
                   'UnevenRoundedRectangle(topLeadingRadius: 9)', 'static let radius = 6.0'],
    }
    clean = [
        'Color.av.accent', 'Color.av.kindWord(.sea)', 'Color.av.data(.first)', 'Color.clear', 'case .orange: 1',
        '.font(.system(size: ComponentMetrics.tabSymbolSize))', '.font(Font.av(style))', 'cornerRadius: Tokens.Radius.row',
        '// Color.black, #0B1E27 and .shadow(radius: 3)', '/* LinearGradient( */', 'layer.cornerRadius = Tokens.Radius.card',
        'let a = "http://x" // .white', 'panel.hasShadow = true', 'Color(name, bundle: .module)',
        'NSColor(srgbRed: CGFloat(hex.red) / 255, green: g, blue: b, alpha: 1)', '.foregroundStyle(foreground)',
    ]
    for kind, lines in raw.items():
        for line in lines:
            kinds = [k for k, p in RAW.items() if p.search(without_comments(line))]
            assert kinds == [kind], (line, kinds)
    for line in clean:
        kinds = [k for k, p in RAW.items() if p.search(without_comments(line))]
        assert not kinds, (line, kinds)
    for line in ['Color.av.tint(.blue)', 'IconTile(symbol: s)', 'Color.av.accentSelected', 'Color.av.accentSelectedText',
                 'named("quietChosen")', 'Color.av.selection', 'Color.av.mapDot', 'let t: CategoryTint = .sky',
                 '"tintAmber"', 'Color.av.agentCodex', 'row.agentColor', 'Color.av.laneAdvisor', '"badgeToolText"',
                 'Color.av.effortLevel(2)', '"effortLevel3"', 'Color.av.browserVM', 'Color.av.sidebarTint']:
        assert OLD_NAME.search(without_comments(line)), line
    for line in ['Color.av.chosen', 'run.effortLevels', 'x.tint(tone)', '$selection', 'item.lane', 'badgeText(header)',
                 '// quietChosen', 'laneBrowserTab', 'agentName', 'Color.av.data(.second)']:
        assert not OLD_NAME.search(without_comments(line)), line
    assert len(set(OLD)) == len(OLD)

    view, value = "apps/Aviary/Features/A/x.swift", "#" + OLD[0].lower()
    with tempfile.TemporaryDirectory() as root:
        def put(path, text):
            full = os.path.join(root, path)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", encoding="utf-8") as handle:
                handle.write(text)

        def says(*parts):
            out = check(root)[0]
            assert len(out) == len(parts), out
            assert all(part in line for part, line in zip(parts, out)), out

        git(root, "init", "-q")
        put(view, "a.shadow(radius: 1)\nb.font(.body)\n")
        put(ALLOW_FILE, f"# head\n2 raw {view}\n")
        git(root, "add", "-A")
        git(root, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false",
            "-c", "core.hooksPath=/dev/null", "commit", "-qm", "x")
        says()
        # The table itself, a test and a place outside the views may hold raw values.
        for path in ("apps/Aviary/DesignSystem/Tokens.swift", "apps/Aviary/DesignSystem/Tests/a.swift",
                     "apps/Aviary/Core/a.swift", "cli/a.swift"):
            put(path, 'let radius = 3.0; let c = "#0C2029"\n')
        says()
        # An old name: any Swift file of the app, the table and the tests too, and no other file.
        put("apps/Aviary/Core/b.swift", "let ink = Color.av.tintInk // tintPink\n")
        put("cli/b.swift", "let tintInk = 1\n")
        says("apps/Aviary/Core/b.swift: 1 names of the old look, 0 allowed")
        os.remove(os.path.join(root, "apps/Aviary/Core/b.swift"))
        os.remove(os.path.join(root, "cli/b.swift"))
        says()
        # A value more, in a file Git does not know yet too; and one fewer.
        put("apps/Aviary/App/new.swift", "c.shadow(radius: 1)\n")
        says("new.swift: 1 raw design values, 0 allowed")
        os.remove(os.path.join(root, "apps/Aviary/App/new.swift"))
        put(view, "a.shadow(radius: 1)\n")
        says("1 raw design values left, 2 written")
        assert not shrink(root)
        says()
        with open(os.path.join(root, ALLOW_FILE), encoding="utf-8") as handle:
            assert handle.read() == f"# head\n   1  raw  {view}\n"
        # The allow file cannot gain a line or a count, and shrinking never raises it.
        put("cli/b.css", f"a {{ color: {value} }}\n")
        says("cli/b.css: 1 values of the old look, 0 allowed")
        assert not shrink(root)
        says("cli/b.css: 1 values of the old look, 0 allowed")
        put(ALLOW_FILE, f"1 raw {view}\n1 old cli/b.css\n")
        says("cli/b.css went up from 0 to 1")
        os.remove(os.path.join(root, "cli/b.css"))
        put(ALLOW_FILE, f"1 raw {view}\nx raw y\n")
        says("cannot read the line")
        put(ALLOW_FILE, f"1 raw {view}\n")
        # An old value: any file but the documents, any case, not a part of a longer number.
        put("docs/a.md", value)
        put("cli/c.txt", value + "ff 0x" + OLD[1] + "00")
        says()
        put("cli/c.txt", "0x" + OLD[1])
        says("cli/c.txt: 1 values of the old look")
    print("check-design-values: self-test passed")


def main():
    args = sys.argv[1:]
    if args == ["--self-test"]:
        self_test()
        return 0
    if args == ["--list"]:
        for (which, path), hits in find(".").items():
            for line, kind, text in hits:
                print(f"{path}:{line}:{which}:{kind}: {text[:140]}")
        return 0
    if args == ["--shrink"]:
        wrong = shrink(".")
        if wrong:
            print("\n".join(wrong), file=sys.stderr)
            return 1
    elif args:
        print(__doc__, file=sys.stderr)
        return 2
    found, now = check(".")
    for line in found:
        print(line, file=sys.stderr)
    if found:
        print(f"check-design-values: {len(found)} problems. A value stands in "
              "apps/Aviary/DesignSystem/Tokens.swift and a view names the token", file=sys.stderr)
        return 1
    for which, what in WHAT.items():
        some = [n for (w, _), n in now.items() if w == which]
        print(f"check-design-values: {sum(some)} {what} left in {len(some)} files, all in {ALLOW_FILE}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
