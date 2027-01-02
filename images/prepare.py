#!/usr/bin/env python3
"""Writes the generated half of an image build context, from where the values already stand.

Nothing here holds a version, an address or a sum of its own: they are read from the image
builder's pins, its seed template, its Ubuntu release and the agent definitions. Usage, from the
repository root:

    python3 -I images/prepare.py [--arch arm64] [--layer agents [--public]] --out <folder> [--image <name@sha256:...>]...

`--image` refuses a container image that is not named by digest. `--public` leaves out every agent
whose licence is not in images/licenses, and adds the licences of the others.
"""
import argparse
import json
import os
import re
import shlex
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TEMPLATE = "imagebuilder/templates/base-user-data.tmpl"
# One pins file per processor. The VM images are arm64, so the pins of amd64 serve only the images here.
PINS = {"arm64": "imagebuilder/templates/pins.json", "amd64": "images/pins-amd64.json"}
ARCH_IN_URL = {"arm64": ("arm64", "aarch64"), "amd64": ("x64", "x86_64", "amd64")}
UBUNTU = "imagebuilder/internal/fetch/source.go"
DEFINITIONS = "apps/Aviary/Resources/agents"
# An agent is in an image for everybody only when its licence allows it: the folder with its id holds that licence.
LICENSES = "images/licenses"
# What the VM image installs and a pod does not have: containers and the SSH server,
# and the libraries and fonts of the browser, which is a layer of its own.
VM_ONLY = re.compile(r"^(podman.*|uidmap|slirp4netns|fuse-overlayfs|docker-.*|openssh-server|lib.*|fonts-.*)$")
# What only a pod needs: the guest program makes the network and the filter with ip and nft, which the VM has by itself.
POD_ONLY = ["iproute2", "nftables"]
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]*")


class Refused(Exception):
    pass


def read(root, path):
    try:
        with open(os.path.join(root, path), encoding="utf-8") as handle:
            return handle.read()
    except FileNotFoundError:
        raise Refused(f"{path} does not exist") from None


def define(template, name):
    found = re.search(r'\{\{-? *define "%s" *-?\}\}\n?(.*?)\{\{-? *end *-?\}\}' % name, template, re.S)
    if not found or "{{" in found[1]:
        raise Refused(f"{TEMPLATE} has no plain block {name}")
    return found[1].rstrip() + "\n"


def written_file(template, path):
    found = re.search(r"- path: %s\n(?:    \w+: .*\n)*    content: \|\n((?:      .*\n)+)" % re.escape(path), template)
    if not found:
        raise Refused(f"{TEMPLATE} writes no file {path}")
    return "".join(line[6:] + "\n" for line in found[1].splitlines())


def packages(template):
    lines = re.findall(r"^apt-get install -y --no-install-recommends (git .*)$", template, re.M)
    if len(lines) != 1:
        raise Refused(f"{TEMPLATE} has no single package line")
    return [p for p in lines[0].split() if not VM_ONLY.match(p)] + POD_ONLY


def release(source):
    found = re.search(r'"ubuntu-(\d\d\.\d\d)-server-cloudimg', source)
    if not found:
        raise Refused(f"{UBUNTU} names no Ubuntu release")
    return found[1]


def download(arch, url, digest):
    if not re.fullmatch(r"https://[A-Za-z0-9._~/%+-]+", url or "") or not re.fullmatch(r"[0-9a-f]{64}", digest or ""):
        raise Refused(f"a download for {arch} has no https address or no SHA-256")
    if not any(part in url for part in ARCH_IN_URL[arch]):
        raise Refused(f"{url} is not a download for {arch}")
    return url, digest


def licenses(root, name):
    """The licence files of an agent, by their place in the context. None: it may not be given to everybody."""
    folder = os.path.join(root, LICENSES, name)
    files = [f for f in ("LICENSE", "NOTICE") if os.path.isfile(os.path.join(folder, f))]
    if "LICENSE" not in files:
        return {}
    return {f"licenses/{name}/{file}": read(root, os.path.join(LICENSES, name, file)) for file in files}


def agents(root, arch, pins, public=False):
    """One row per download: command, form, address, sum, member, destination."""
    rows, verify, names, texts = [], [], [], {}
    folder = os.path.join(root, DEFINITIONS)
    for file in sorted(f for f in os.listdir(folder) if f.endswith(".json")):
        definition = json.loads(read(root, os.path.join(DEFINITIONS, file)))
        if "linux" not in definition.get("guests", []):
            continue
        name, command, install = definition["id"], definition["command"], definition["install"]
        if public and not licenses(root, name):
            continue
        pin = pins["agents"].get(name)
        if pin is None:
            raise Refused(f"{PINS[arch]} has no pin for {name}")
        if pin["Version"] != install["version"]:
            raise Refused(f"{name}: the definition asks {install['version']}, the pin is {pin['Version']}")
        if not NAME.fullmatch(command):
            raise Refused(f"{name}: the command is not a plain program name")
        if "BinaryURL" in pin:
            url, digest = download(arch, pin["BinaryURL"], pin["BinarySHA256"])
            rows.append((command, "binary", url, digest, "-", f"/usr/local/bin/{command}"))
        else:
            for one in [pin, *([pin["Host"]] if "Host" in pin else [])]:
                url, digest = download(arch, one["URL"], one["SHA256"])
                member, dest = one["Member"], one["BinaryPath"]
                if not NAME.fullmatch(member) or not re.fullmatch("/usr/local/bin/" + NAME.pattern, dest):
                    raise Refused(f"{name}: a member or destination is not allowed")
                rows.append((command, "tar", url, digest, member, dest))
        verify.append('runuser -u agent -- env HOME="$1" sh -c %s' % shlex.quote(install["verify"]))
        names.append(command)
        if public:
            texts.update(licenses(root, name))
    if not names:
        raise Refused("no definition has a Linux guest")
    return rows, verify, names, texts


def prepare(arch, root=ROOT, layer="base", public=False):
    """The files of the context as name and text."""
    pins = json.loads(read(root, PINS[arch]))
    if layer == "agents":
        rows, verify, names, texts = agents(root, arch, pins, public)
        return {"agents.tsv": "".join("\t".join(r) + "\n" for r in rows),
                "verify.sh": "set -eu\n" + "".join(v + "\n" for v in verify),
                "agents.label": ",".join(names),
                "download.sh": define(read(root, TEMPLATE), "download"), **texts}
    template = read(root, TEMPLATE)
    node = pins["shared"]["node"]
    url, digest = download(arch, node["TarballURL"], node["SHA256"])
    values = {"NODE_VERSION": node["Version"], "NODE_URL": url, "NODE_SHA256": digest}
    return {
        "packages.txt": "".join(p + "\n" for p in packages(template)),
        "sudo-front": define(template, "sudo-front"),
        "download.sh": define(template, "download"),
        "ssh_config": written_file(template, "/etc/ssh/ssh_config.d/50-aviary.conf"),
        "release": release(read(root, UBUNTU)) + "\n",
        "node.env": "".join(f"{k}={shlex.quote(v)}\n" for k, v in values.items()),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--arch", choices=sorted(PINS), default="arm64")
    parser.add_argument("--layer", choices=("base", "agents"), default="base")
    parser.add_argument("--public", action="store_true", help="only agents that everybody may be given")
    parser.add_argument("--out", required=True)
    parser.add_argument("--image", action="append", default=[])
    args = parser.parse_args()
    try:
        for image in args.image:
            if not re.fullmatch(r"[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}", image):
                raise Refused(f"the image {image!r} is not named by digest")
        files = prepare(args.arch, layer=args.layer, public=args.public)
    except Refused as error:
        print(f"prepare: {error}", file=sys.stderr)
        return 1
    os.makedirs(args.out, exist_ok=True)
    for name, text in files.items():
        os.makedirs(os.path.dirname(os.path.join(args.out, name)), exist_ok=True)
        with open(os.path.join(args.out, name), "w", encoding="utf-8") as handle:
            handle.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
