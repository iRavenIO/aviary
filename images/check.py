#!/usr/bin/env python3
"""Reads an image in an OCI layout folder and says what breaks the contract (CONTRACT.md).

Nothing is unpacked: the layers are read as streams and applied to a tree held in memory, so a
hostile image cannot write on this computer. Usage:

    python3 -I images/check.py [--without-guest] <layout folder>
    python3 -I images/check.py --dockerfile images/services.Dockerfile
    python3 -I images/check.py --modules images/base.Dockerfile

The second form builds nothing: it holds the Dockerfile of the services to its rules.

Exit 0: the image meets the contract. Exit 1: it does not. Exit 2: the folder cannot be read.
"""
import argparse
import gzip
import hashlib
import io
import json
import os
import posixpath
import re
import sys
import tarfile

CONTRACT = "1"
LABEL = "com.iraven.aviary.image."
GUEST = "usr/local/libexec/aviary-guest"
MAX_TOTAL = 4 << 30
MAX_FILE = 1 << 30
MAX_ENTRIES = 500_000
MAX_JSON = 4 << 20
KEPT = 1 << 16
KEPT_BELOW = ("etc/", "root/", "home/", "usr/local/")
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
SECRET_ENV = re.compile(r"TOKEN|SECRET|PASSWORD|PASSWD|CREDENTIAL|_KEY$|APIKEY", re.I)
SECRET_PATH = re.compile(
    r"^etc/ssh/ssh_host_"
    r"|^(root|home/[^/]+)/(\.ssh/id_[^/]*(?<!\.pub)|\.netrc|\.git-credentials|\.docker/config\.json"
    r"|\.[^/]+/(\.credentials\.json|auth\.json)|\.aws/credentials|\.kube/config)$")
PRIVATE_KEY = re.compile(rb"-----BEGIN [A-Z ]*PRIVATE KEY-----")


class Unreadable(Exception):
    pass


class Node:
    def __init__(self, kind, mode=0o755, uid=0, gid=0, size=0, link="", data=None, caps=False):
        self.kind, self.mode, self.uid, self.gid, self.size = kind, mode, uid, gid, size
        self.link, self.data, self.caps = link, data, caps


class Limited(io.RawIOBase):
    """Stops a stream that unpacks to more than the image may hold."""

    def __init__(self, inner, budget):
        self.inner, self.budget = inner, budget

    def readable(self):
        return True

    def read(self, size=-1):
        data = self.inner.read(size if 0 <= size < 1 << 20 else 1 << 20)
        self.budget[0] -= len(data)
        if self.budget[0] < 0:
            raise Unreadable("the layers unpack to more than the size limit")
        return data


def blob(layout, descriptor):
    digest = str(descriptor.get("digest", ""))
    if not DIGEST.fullmatch(digest):
        raise Unreadable(f"a digest is not a sha256 digest: {digest[:80]!r}")
    path = os.path.join(layout, "blobs", "sha256", digest[7:])
    if os.path.islink(path) or not os.path.isfile(path):
        raise Unreadable(f"the blob {digest} is not a file of the layout")
    seen, size = hashlib.sha256(), 0
    with open(path, "rb") as handle:
        while chunk := handle.read(1 << 20):
            seen.update(chunk)
            size += len(chunk)
    if seen.hexdigest() != digest[7:] or size != descriptor.get("size"):
        raise Unreadable(f"the blob {digest} does not have the stated digest and size")
    return path


def load(path):
    with open(path, "rb") as handle:
        data = handle.read(MAX_JSON + 1)
    if len(data) > MAX_JSON:
        raise Unreadable("a JSON document is too large")
    value = json.loads(data)
    if not isinstance(value, dict):
        raise Unreadable("a JSON document is not an object")
    return value


def manifests(layout, index, depth=0):
    if depth > 3:
        raise Unreadable("indexes are nested too deep")
    for entry in index.get("manifests", []):
        notes = entry.get("annotations", {})
        if "vnd.docker.reference.type" in notes and entry.get("platform", {}).get("os") == "unknown":
            continue  # a build attestation, which nothing runs
        document = load(blob(layout, entry))
        if "manifests" in document:
            yield from manifests(layout, document, depth + 1)
        else:
            yield document


def clean(name):
    """The path of a tar entry below the root, or None for an absolute path or one with `..`."""
    if name.startswith("/"):
        return None
    parts = [p for p in name.split("/") if p not in ("", ".")]
    return None if ".." in parts else "/".join(parts)


def climbs_out(path, target):
    depth = path.count("/")
    for part in target.split("/"):
        if part == "..":
            depth -= 1
        elif part not in ("", "."):
            depth += 1
        if depth < 0:
            return True
    return False


class Tree:
    def __init__(self, faults):
        self.nodes, self.faults, self.entries = {}, faults, 0

    def remove(self, path, keep=frozenset(), itself=True):
        below = path + "/" if path else ""
        for name in [n for n in self.nodes if n.startswith(below) or (itself and n == path)]:
            if name not in keep:
                del self.nodes[name]

    def layer(self, stream):
        added = set()
        with tarfile.open(fileobj=stream, mode="r|") as archive:
            for member in archive:
                self.entries += 1
                if self.entries > MAX_ENTRIES:
                    raise Unreadable("the image holds too many entries")
                self.add(archive, member, added)

    def add(self, archive, member, added):
        path = clean(member.name)
        if path is None:
            self.faults.append(f"path: the entry {member.name!r} is absolute or has `..`")
            return
        if not path:
            return
        parts = path.split("/")
        for end in range(1, len(parts)):
            above = self.nodes.get("/".join(parts[:end]))
            if above is not None and above.kind != "dir":
                self.faults.append(f"path: {path} is written through a link or a file")
                return
        parent, name = "/".join(parts[:-1]), parts[-1]
        if name == ".wh..wh..opq":
            self.remove(parent, keep=added, itself=False)
            return
        if name.startswith(".wh."):
            if name[4:] in ("", ".", ".."):
                self.faults.append(f"path: the whiteout {path} names no file")
            else:
                self.remove("/".join(parts[:-1] + [name[4:]]))
            return
        if member.size > MAX_FILE:
            self.faults.append(f"size: {path} is larger than {MAX_FILE} bytes")
        caps = "SCHILY.xattr.security.capability" in member.pax_headers
        common = dict(mode=member.mode & 0o7777, uid=member.uid, gid=member.gid, caps=caps)
        if member.isdir():
            node = Node("dir", **common)
        elif member.issym():
            node = Node("link", link=member.linkname, **common)
            if not member.linkname.startswith("/") and climbs_out(path, member.linkname):
                self.faults.append(f"path: the link {path} -> {member.linkname} leaves the tree")
        elif member.islnk():
            target = clean(member.linkname)
            node = self.nodes.get(target) if target else None
            if node is None or node.kind != "file":
                self.faults.append(f"path: the hard link {path} -> {member.linkname} has no file in the tree")
                return
        elif member.isreg():
            data = None
            if member.size <= KEPT and path.startswith(KEPT_BELOW):
                data = archive.extractfile(member).read()
            node = Node("file", size=member.size, data=data, **common)
        else:
            self.faults.append(f"file: {path} is a device, a pipe or another special file")
            return
        if node.kind != "dir":
            self.remove(path)
        self.nodes[path] = node
        added.add(path)

    def resolve(self, path):
        """The path with every link followed inside the tree, or None for a loop."""
        rest, done, hops = path.strip("/").split("/"), [], 0
        while rest:
            part = rest.pop(0)
            if part in ("", "."):
                continue
            if part == "..":
                done = done[:-1]
                continue
            node = self.nodes.get("/".join(done + [part]))
            if node is not None and node.kind == "link":
                hops += 1
                if hops > 40:
                    return None
                if node.link.startswith("/"):
                    done = []
                rest = node.link.split("/") + rest
                continue
            done.append(part)
        return "/".join(done)

    def get(self, path):
        real = self.resolve(path)
        return self.nodes.get(real) if real else None

    def text(self, path):
        node = self.get(path)
        return (node.data or b"").decode("utf-8", "replace") if node else ""


def users(tree, faults):
    rows = [line.split(":") for line in tree.text("etc/passwd").splitlines() if line]
    rows = [r for r in rows if len(r) == 7]
    agent = [r for r in rows if r[0] == "agent"]
    if not agent or agent[0][2:4] != ["1000", "1000"] or agent[0][6] != "/bin/bash" \
            or agent[0][5] != "/home/agent":
        faults.append("user: agent must have uid 1000, gid 1000, home /home/agent and shell /bin/bash")
    for row in rows:
        if row[2] == "0" and row[0] != "root":
            faults.append(f"user: {row[0]} is a second user with uid 0")
        if row[2] == "1000" and row[0] != "agent":
            faults.append(f"user: {row[0]} shares uid 1000 with agent")
    for line in tree.text("etc/shadow").splitlines():
        fields = line.split(":")
        if len(fields) > 1 and not fields[1].startswith(("!", "*")):
            faults.append(f"user: {fields[0]} has a password or none is needed to sign in")
    for line in tree.text("etc/group").splitlines():
        fields = line.split(":")
        if len(fields) == 4 and fields[0] in ("sudo", "admin", "wheel", "root") \
                and "agent" in fields[3].split(","):
            faults.append(f"user: agent is in the group {fields[0]}")
    for path, node in tree.nodes.items():
        if (path == "etc/sudoers" or path.startswith("etc/sudoers.d/")) and node.kind == "file":
            for line in (node.data or b"").decode("utf-8", "replace").splitlines():
                if not line.lstrip().startswith("#") and ("NOPASSWD" in line or re.match(r"\s*agent\b", line)):
                    faults.append(f"user: {path} gives standing sudo rights")


def protected(tree, faults, path):
    """A program that root or the person trusts: root's, executable, writable by nobody else."""
    real = tree.resolve(path)
    node = tree.nodes.get(real) if real else None
    if node is None or node.kind != "file" or not node.mode & 0o111:
        faults.append(f"program: /{path} is missing or not an executable file")
        return
    parts = real.split("/")
    for end in range(1, len(parts) + 1):
        at = "/".join(parts[:end])
        entry = tree.nodes.get(at)
        if entry is not None and (entry.uid != 0 or entry.mode & 0o022):
            faults.append(f"program: /{at} can be changed by someone other than root")
            return


def files(tree, faults):
    sudo = tree.resolve("usr/bin/sudo")
    for path, node in sorted(tree.nodes.items()):
        if node.kind == "file" and node.mode & 0o6000 and path != sudo:
            faults.append(f"setuid: {path} has a setuid or setgid bit and is not named in the contract")
        if node.caps:
            faults.append(f"setuid: {path} carries file capabilities")
        if node.kind != "file":
            continue
        if SECRET_PATH.search(path):
            faults.append(f"secret: {path} is a file that holds a key or a sign-in")
        elif node.data and PRIVATE_KEY.search(node.data):
            faults.append(f"secret: {path} holds a private key")
        if re.match(r"var/lib/apt/lists/(?!lock$|partial/)|var/cache/apt/.*\.(deb|bin)$", path):
            faults.append(f"state: {path} is left over from the package manager")


def configuration(config, faults, guest):
    if config.get("os") != "linux" or config.get("architecture") not in ("arm64", "amd64"):
        faults.append("config: the platform must be linux/arm64 or linux/amd64")
    inner = config.get("config") or {}
    if inner.get("User", "") not in ("", "0", "root", "0:0"):
        faults.append("config: the image must start as root; the guest program drops to agent")
    if guest and inner.get("Entrypoint") != ["/" + GUEST]:
        faults.append(f"config: the entry point must be /{GUEST}")
    for entry in inner.get("Env") or []:
        name, _, value = entry.partition("=")
        if value and SECRET_ENV.search(name):
            faults.append(f"secret: the environment variable {name} is set in the image")
    for step in config.get("history") or []:
        if re.search(r"(TOKEN|SECRET|PASSWORD|API_KEY)=[^\s$\"']", str(step.get("created_by", ""))):
            faults.append("secret: the image history shows a value of a secret")
    labels = inner.get("Labels") or {}
    if labels.get(LABEL + "contract") != CONTRACT:
        faults.append(f"label: {LABEL}contract must be {CONTRACT}")
    if labels.get(LABEL + "kind") not in ("base", "agents"):
        faults.append(f"label: {LABEL}kind must be base or agents")
    for name in ("org.opencontainers.image.version", "org.opencontainers.image.licenses"):
        if not labels.get(name):
            faults.append(f"label: {name} is missing")
    return labels


def check_image(layout, manifest, guest):
    faults = []
    config = load(blob(layout, manifest.get("config", {})))
    tree, budget = Tree(faults), [MAX_TOTAL]
    for layer in manifest.get("layers", []):
        kind = str(layer.get("mediaType", ""))
        if not kind.endswith(("tar", "tar+gzip", "tar.gzip")):
            raise Unreadable(f"a layer is {kind!r}; only tar and gzip layers can be read")
        with open(blob(layout, layer), "rb") as raw:
            stream = raw if kind.endswith("tar") else gzip.GzipFile(fileobj=raw)
            tree.layer(Limited(stream, budget))
    labels = configuration(config, faults, guest)
    users(tree, faults)
    files(tree, faults)
    programs = ["bin/sh", "bin/bash", "usr/bin/sudo", "usr/local/bin/sudo"]
    if guest:
        programs.append(GUEST)
    if labels.get(LABEL + "kind") == "agents":
        names = [n for n in labels.get(LABEL + "agents", "").split(",") if n]
        if not names:
            faults.append(f"label: {LABEL}agents names no program")
        programs += ["usr/local/bin/" + n for n in names]
    for path in programs:
        protected(tree, faults, path)
    for name in ("aviary-request", "aviary-sift"):
        node = tree.nodes.get("usr/local/bin/" + name)
        if node is None or node.kind != "link" or node.link != "/" + GUEST:
            faults.append(f"program: /usr/local/bin/{name} must be a link to /{GUEST}")
    if not tree.get("etc/ssl/certs/ca-certificates.crt"):
        faults.append("program: the certificate store is missing")
    try:
        identity = json.loads(tree.text("etc/aviary/image.json"))["imageId"]
    except (ValueError, TypeError, KeyError):
        identity = ""
    if not identity:
        faults.append("file: /etc/aviary/image.json must hold an imageId")
    return faults


def check(layout, guest=True):
    """Every fault of every image in the layout. Raises Unreadable."""
    try:
        images = list(manifests(layout, load(os.path.join(layout, "index.json"))))
        if not images:
            raise Unreadable("the layout holds no image")
        return [fault for image in images for fault in check_image(layout, image, guest)]
    except (OSError, ValueError, tarfile.TarError, EOFError, AttributeError, TypeError, KeyError) as error:
        raise Unreadable(f"the layout cannot be read: {error}") from error


def digest_of(layout):
    """The digest of the one image that a push of this layout sends."""
    entries = load(os.path.join(layout, "index.json")).get("manifests", [])
    if len(entries) != 1 or "manifests" in load(blob(layout, entries[0])):
        raise Unreadable("a digest is given only for a layout with exactly one image")
    return entries[0]["digest"]


# What a digest guard looks like in a RUN line, and an image named by digest.
GUARD = "@sha256:[0-9a-f]{64}"
PINNED = re.compile(r"\S+@sha256:[0-9a-f]{64}")
END_USER = re.compile(r"[1-9][0-9]*:[1-9][0-9]*")


def dockerfile(text):
    """What breaks the rules of the services' Dockerfile."""
    lines, held = [], ""
    for line in text.splitlines():
        if line.lstrip().startswith("#"):
            continue
        held += line
        if held.endswith("\\"):
            held = held[:-1]
            continue
        if held.strip():
            lines.append(held.strip().split(None, 1) + [""])
        held = ""
    stages, faults = [], []
    before = True
    for word, rest, *_ in lines:
        word = word.upper()
        # An image that a FROM takes from an argument has a default, and it is pinned.
        if word == "FROM":
            before = False
        elif before and word == "ARG" and re.match(r"\w*_IMAGE\b", rest):
            if not PINNED.fullmatch(rest.partition("=")[2]):
                faults.append(f"base: {rest.partition('=')[0]} has no digest")
        if word == "FROM":
            parts = [p for p in rest.split() if not p.startswith("--")]
            stages.append({"base": parts[0], "name": parts[-1] if len(parts) == 3 else "", "steps": []})
        elif stages:
            stages[-1]["steps"].append((word, rest))
    runs = [rest for s in stages for word, rest in s["steps"] if word == "RUN"]
    names = {s["name"] for s in stages}
    # COPY gives a folder that it makes the mode of the file, so the build makes those below /tree first.
    made = set()
    for path in (p for run in runs for p in run.split() if p.startswith("/tree/")):
        while path != "/tree":
            made.add(path.removeprefix("/tree"))
            path = path.rpartition("/")[0]
    used = {s["base"] for s in stages}
    for stage in stages:
        for word, rest in stage["steps"]:
            found = re.search(r"--from=(\S+)", rest)
            if word == "COPY" and found:
                used.add(found[1])
            if word == "ADD":
                faults.append("no ADD: it can take a file from an address")
    for stage in stages:
        base = stage["base"]
        argument = re.fullmatch(r"\$\{(\w+)\}", base)
        guarded = argument and any(GUARD in r and f'"${argument[1]}"' in r for r in runs)
        if not (base == "scratch" or base in names or PINNED.fullmatch(base) or guarded):
            faults.append(f"base: {base} is not held to a digest")
        end = stage["name"] not in used
        if not end:
            for word, rest in stage["steps"]:
                if word != "RUN" or rest.startswith("--network=none ") or GUARD in rest:
                    continue
                if "go mod download" not in rest or "go build" in rest:
                    faults.append(f"network: a step of {stage['name']} may reach the network: {rest[:60]}")
            for word, rest in stage["steps"]:
                if word == "RUN" and "go build" in rest and "-X main.version=$VERSION" not in rest:
                    faults.append("version: a program is built without the version")
            continue
        name = stage["name"]
        steps = stage["steps"]
        users = [rest for word, rest in steps if word == "USER"]
        if base != "scratch" or any(word == "RUN" for word, _ in steps):
            faults.append(f"shell: {name} starts from nothing and runs no step")
        if not users or not END_USER.fullmatch(users[-1]):
            faults.append(f"user: {name} needs a numeric user and group that are not root")
        if not any(w == "COPY" and " LICENSE " in f" {r} " and "/usr/share/licenses/" in r for w, r in steps):
            faults.append(f"licence: {name} has no licence file")
        if not any(w == "LABEL" and 'org.opencontainers.image.version="$VERSION"' in r for w, r in steps):
            faults.append(f"version: {name} has no version label")
        if any(w == "COPY" and re.search(r"--chmod=[2-7]\d{3}\b", r) for w, r in steps):
            faults.append(f"setuid: {name} gets a file with a special bit")
        for w, r in steps:
            mode, to = re.search(r"--chmod=(\S+)", r), r.split()[-1]
            folder = to if to.endswith("/") else to.rpartition("/")[0]
            if w == "COPY" and mode and not int(mode[1], 8) & 1 and folder.rstrip("/") not in made:
                faults.append(f"folder: {name} gets {folder}, which nobody can enter with the mode {mode[1]}")
    if "CGO_ENABLED=0" not in " ".join(rest for s in stages for w, rest in s["steps"] if w == "ENV"):
        faults.append("static: the build does not turn cgo off")
    return faults


def builds(text):
    """Each `go build` of a Dockerfile: the folder in the image, the packages, and what the stage
    has from the build context as (source, place in the image)."""
    stages, found = {}, []
    stage = {"copies": [], "workdir": "/"}
    for line in re.sub(r"\\\n", " ", re.sub(r"(?m)^\s*#.*\n", "", text)).splitlines():
        word, _, rest = line.strip().partition(" ")
        word = word.upper()
        if word == "FROM":
            parts = [p for p in rest.split() if not p.startswith("--")]
            parent = stages.get(parts[0], {"copies": [], "workdir": "/"})
            stage = {"copies": list(parent["copies"]), "workdir": parent["workdir"]}
            if len(parts) == 3:
                stages[parts[2]] = stage
        elif word == "WORKDIR":
            stage["workdir"] = posixpath.normpath(posixpath.join(stage["workdir"], rest.strip()))
        elif word == "COPY" and "--from=" not in rest:
            *sources, target = [p for p in rest.split() if not p.startswith("--")]
            place = posixpath.join(stage["workdir"], target)
            for source in sources:
                into = posixpath.join(place, posixpath.basename(source)) if target.endswith("/") else place
                stage["copies"].append((posixpath.normpath(source), posixpath.normpath(into)))
        elif word == "RUN" and "go build" in rest:
            moved = re.search(r"\bcd (\S+) && ", rest)
            folder = posixpath.join(stage["workdir"], moved[1]) if moved else stage["workdir"]
            found.append((posixpath.normpath(folder), re.findall(r"(?<= )\./\S+", rest), stage["copies"]))
    return found


def source_of(copies, place):
    """What of the build context is at this place of the image, or None."""
    for source, into in reversed(copies):
        if place == into or place.startswith(into + "/"):
            return posixpath.normpath(source + place[len(into):])
    return None


def modules(text, root):
    """What breaks: a module that is built, or one that its go.mod replaces by a folder, and that
    is not at the same relative place in the image."""
    faults = []
    for folder, _, copies in builds(text):
        module = source_of(copies, folder)
        if module is None:
            faults.append(f"module: nothing is copied to {folder}")
            continue
        with open(os.path.join(root, module, "go.mod"), encoding="utf-8") as handle:
            replaced = re.findall(r"=>\s+(\.\.?/\S*)", handle.read())
        for relative in replaced:
            wanted = posixpath.normpath(posixpath.join(module, relative))
            place = posixpath.normpath(posixpath.join(folder, relative))
            if source_of(copies, place) != wanted:
                faults.append(f"module: {module} replaces a module with {wanted}, which is not copied to {place}")
    return faults


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("layout", nargs="?")
    parser.add_argument("--dockerfile", help="hold this Dockerfile to the services' rules")
    parser.add_argument("--modules", help="see that this Dockerfile copies each module it builds from")
    parser.add_argument("--without-guest", action="store_true",
                        help="for a base that gets the guest program as a later layer")
    parser.add_argument("--digest-out", help="write the image's digest here when there is no fault")
    args = parser.parse_args()
    if args.dockerfile or args.modules:
        path = args.dockerfile or args.modules
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
        root = os.path.dirname(os.path.dirname(os.path.abspath(path)))
        faults = (dockerfile(text) if args.dockerfile else []) + modules(text, root)
        for fault in faults:
            print(fault.encode("unicode_escape").decode())
        print(f"check: {len(faults)} fault(s)", file=sys.stderr)
        return 1 if faults else 0
    if not args.layout:
        parser.error("a layout folder or --dockerfile is needed")
    try:
        faults = check(args.layout, not args.without_guest)
        if args.digest_out and not faults:
            digest = digest_of(args.layout)
            with open(args.digest_out, "w", encoding="utf-8") as handle:
                handle.write(digest)
    except Unreadable as error:
        print(f"check: {error}", file=sys.stderr)
        return 2
    for fault in faults:
        print(fault.encode("unicode_escape").decode())
    print(f"check: {len(faults)} fault(s)", file=sys.stderr)
    return 1 if faults else 0


if __name__ == "__main__":
    sys.exit(main())
