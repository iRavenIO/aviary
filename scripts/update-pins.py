#!/usr/bin/env python3
"""Brings the downloads of the base image to their newest versions.

The image builder installs only what a commit names, with a SHA-256. This script finds the
newest version of each download, checks it as its publisher allows, and writes the new values.

  scripts/update-pins.py --check   compare only; exit 1 when something is out of date
  scripts/update-pins.py           write the new values (needs gpg, and go for pins.json)

GITHUB_TOKEN, when set, goes with the questions to api.github.com and nowhere else.

What is checked before a value is written:
  Ubuntu       the image is listed in the release folder; the app checks Ubuntu's signature
               at every build
  Node.js      newest LTS; SHASUMS256.txt is signed by a key of nodejs/release-keys
  Claude Code  manifest.json is signed by the release key named in CLAUDE_KEY
  Codex        the digests GitHub publishes for the release's files
  Chromium     newest Stable, never lower than now; no digest is published, so the file is
               downloaded over https and hashed
  chrome-devtools-mcp  the file is downloaded and compared with npm's SHA-512
"""

import argparse
import base64
import gzip
import hashlib
import http.client
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PINS = ROOT / "imagebuilder/internal/seed/pins.go"
SOURCE = ROOT / "imagebuilder/internal/fetch/source.go"
AGENTS = ROOT / "apps/Aviary/Resources/agents"
AMD64 = ROOT / "images/pins-amd64.json"
BROWSER = ROOT / "guest/linux/internal/browser/chromium.go"

UBUNTU = "https://cloud-images.ubuntu.com/releases/noble/"
UBUNTU_IMAGE = "ubuntu-24.04-server-cloudimg-arm64.img"
NODE = "https://nodejs.org/dist/"
NODE_KEYS = "https://github.com/nodejs/release-keys/raw/HEAD/gpg/pubring.kbx"
CLAUDE = "https://downloads.claude.ai/claude-code-releases/"
CLAUDE_KEYS = "https://downloads.claude.ai/keys/claude-code.asc"
CLAUDE_KEY = "31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE"
CODEX = "https://api.github.com/repos/openai/codex/releases/latest"
CHROME = (
    "https://googlechromelabs.github.io/chrome-for-testing/"
    "last-known-good-versions-with-downloads.json"
)
MCP = "https://registry.npmjs.org/chrome-devtools-mcp/latest"


def fail(message):
    raise SystemExit(f"update-pins: {message}")


def refused(url, error):
    if error.code in (403, 429):
        error.close()
        fail(f"{urllib.parse.urlsplit(url).netloc} refused the question ({error.code}); try again later, "
             "or set AVIARY_OLD_PINS=1 to release without this check")


def authorize(request):
    """The token of GitHub, for its API only. Unredirected: urllib does not take it to where a redirect leads."""
    token = os.environ.get("GITHUB_TOKEN", "").strip()
    address = urllib.parse.urlsplit(request.full_url)
    if not token or (address.scheme, address.netloc) != ("https", "api.github.com"):
        return
    # http.client would print a value that it refuses.
    if not re.fullmatch(r"[!-~]+", token):
        fail("GITHUB_TOKEN holds characters that no token has")
    request.add_unredirected_header("Authorization", f"Bearer {token}")


def get(url, seconds=60, tries=4):
    """A small file. A connection that breaks is tried again; an answer of the publisher is not.

    It is asked for compressed: a server may close a slow connection before a long answer ends."""
    headers = {"User-Agent": "update-pins", "Accept-Encoding": "gzip"}
    request = urllib.request.Request(url, headers=headers)
    authorize(request)
    for left in reversed(range(tries)):
        try:
            with urllib.request.urlopen(request, timeout=seconds) as answer:
                data = answer.read()
                return gzip.decompress(data) if answer.headers.get("Content-Encoding") == "gzip" else data
        except urllib.error.HTTPError as error:
            refused(url, error)
            raise
        except (OSError, http.client.HTTPException):
            if not left:
                raise
            time.sleep(2)


def get_json(url):
    return json.loads(get(url))


def digest_of(url, kind="sha256"):
    """The digest and size of a download that is not kept."""
    digest, size = hashlib.new(kind), 0
    extra = hashlib.sha256()
    request = urllib.request.Request(url, headers={"User-Agent": "update-pins"})
    try:
        with urllib.request.urlopen(request, timeout=60) as answer:
            while block := answer.read(1 << 20):
                digest.update(block)
                extra.update(block)
                size += len(block)
    except urllib.error.HTTPError as error:
        refused(url, error)
        raise
    return digest.digest(), extra.hexdigest(), size


def plain_version(text, what):
    if not re.fullmatch(r"\d+(\.\d+){2,3}", text):
        fail(f"{what}: {text!r} is not a plain version")
    return text


def number(version):
    return tuple(int(part) for part in version.split("."))


def check_signature(signed, signature, keys, fingerprint=None):
    """Fails unless a key of `keys` (and the one named, if any) signed `signed`."""
    with tempfile.TemporaryDirectory(dir="/tmp") as folder:
        home = Path(folder)
        for name, data in (("signed", signed), ("sig", signature), ("keys", keys)):
            (home / name).write_bytes(data)
        ring = home / "keys"
        if keys.startswith(b"-----BEGIN"):
            ring = home / "ring"
            subprocess.run(
                ["gpg", "--homedir", folder, "--batch", "--quiet", "--dearmor",
                 "--output", str(ring), str(home / "keys")],
                check=True, timeout=60,
            )
        answer = subprocess.run(
            ["gpgv", "--homedir", folder, "--status-fd", "1", "--keyring", str(ring),
             str(home / "sig"), str(home / "signed")],
            capture_output=True, text=True, timeout=60,
        )
    # VALIDSIG ends with the fingerprint of the primary key.
    signers = re.findall(r"^\[GNUPG:\] VALIDSIG .* ([0-9A-F]{40})$", answer.stdout, re.M)
    if answer.returncode != 0 or not signers:
        fail(f"a signature is not valid: {answer.stderr.strip()}")
    if fingerprint and signers != [fingerprint]:
        fail(f"signed by {signers}, not by {fingerprint}")


def constant(text, name):
    found = re.search(rf'^\s*(?:const )?{name}\s*=\s*"?([^"\n]*)"?$', text, re.M)
    if not found:
        fail(f"no constant {name}")
    return found.group(1)


def newest():
    """The newest version of each download, by name. Reads only small files."""
    def ubuntu():
        folders = sorted(set(re.findall(r'href="(release-\d{8}(?:\.\d+)?)/"', get(UBUNTU).decode())))
        for folder in reversed(folders):
            if f"*{UBUNTU_IMAGE}\n" in get(f"{UBUNTU}{folder}/SHA256SUMS").decode():
                return folder
        return fail("no Ubuntu release folder holds the image")

    def node():
        # The index lists the newest first.
        return plain_version(
            next(r["version"] for r in get_json(NODE + "index.json") if r["lts"])[1:], "Node.js")

    def claude():
        return plain_version(get(CLAUDE + "latest").decode().strip(), "Claude Code")

    def codex():
        return plain_version(get_json(CODEX)["tag_name"].removeprefix("rust-v"), "Codex")

    def chromium():
        return plain_version(get_json(CHROME)["channels"]["Stable"]["version"], "Chromium")

    def mcp():
        return plain_version(get_json(MCP)["version"], "chrome-devtools-mcp")

    jobs = {"Ubuntu": ubuntu, "Node.js": node, "Claude Code": claude, "Codex": codex,
            "Chromium": chromium, "chrome-devtools-mcp": mcp}
    with ThreadPoolExecutor() as pool:
        running = {name: pool.submit(job) for name, job in jobs.items()}
        return {name: job.result() for name, job in running.items()}


def node_values(version, arch="arm64"):
    base = f"{NODE}v{version}/"
    name = f"node-v{version}-linux-{arch}.tar.xz"
    sums = get(base + "SHASUMS256.txt")
    check_signature(sums, get(base + "SHASUMS256.txt.sig"), get(NODE_KEYS))
    found = re.search(rf"^([0-9a-f]{{64}})  {re.escape(name)}$", sums.decode(), re.M)
    if not found:
        fail(f"{name} is not in SHASUMS256.txt")
    return {"NodeVersion": version, "NodeTarballURL": base + name, "NodeSHA256": found.group(1)}


def claude_values(version, arch="arm64"):
    manifest = get(f"{CLAUDE}{version}/manifest.json")
    check_signature(manifest, get(f"{CLAUDE}{version}/manifest.json.sig"), get(CLAUDE_KEYS), CLAUDE_KEY)
    told = json.loads(manifest)
    if told["version"] != version:
        fail(f"the manifest of Claude Code {version} names {told['version']}")
    return {"ClaudeCodeVersion": version,
            "ClaudeCodeSHA256": told["platforms"][f"linux-{arch}"]["checksum"]}


def codex_values(version, arch="aarch64"):
    release = get_json(CODEX)
    if release["tag_name"] != f"rust-v{version}":
        fail("Codex was released again just now; run this once more")
    files = {f["name"]: f for f in release["assets"]}
    values = {"CodexVersion": version}
    for prefix, member in (("Codex", f"codex-{arch}-unknown-linux-musl"),
                           ("CodexHost", f"codex-code-mode-host-{arch}-unknown-linux-musl")):
        file = files.get(member + ".tar.gz") or fail(f"Codex {version} has no {member}.tar.gz")
        values[prefix + "TarballURL"] = file["browser_download_url"]
        values[prefix + "SHA256"] = file["digest"].removeprefix("sha256:")
    return values


def chromium_values(version):
    url = ("https://storage.googleapis.com/chrome-for-testing-public/"
           f"{version}/linux-arm64/chrome-linux-arm64.zip")
    _, sha256, size = digest_of(url)
    return {"ChromiumVersion": version, "ChromiumURL": url, "ChromiumSHA256": sha256,
            "ChromiumSize": str(size)}


def mcp_values(version):
    dist = get_json(MCP)["dist"]
    sha512, sha256, _ = digest_of(dist["tarball"], "sha512")
    if "sha512-" + base64.b64encode(sha512).decode() != dist["integrity"]:
        fail("chrome-devtools-mcp does not match npm's digest")
    return {"ChromeDevtoolsMCPVersion": version, "ChromeDevtoolsMCPURL": dist["tarball"],
            "ChromeDevtoolsMCPSHA256": sha256}


def amd64_pins(text, latest, old):
    """images/pins-amd64.json with the new versions: the container images are built for amd64 too."""
    pins = json.loads(text)
    if "Node.js" in old:
        new = node_values(latest["Node.js"], "x64")
        pins["shared"]["node"] = {"Version": new["NodeVersion"], "TarballURL": new["NodeTarballURL"],
                                  "SHA256": new["NodeSHA256"]}
    if "Claude Code" in old:
        version = latest["Claude Code"]
        pins["agents"]["claude-code"] = {
            "Version": version, "BinaryURL": f"{CLAUDE}{version}/linux-x64/claude",
            "BinarySHA256": claude_values(version, "x64")["ClaudeCodeSHA256"]}
    if "Codex" in old:
        new = codex_values(latest["Codex"], "x86_64")
        codex = pins["agents"]["codex"]
        codex["Version"] = new["CodexVersion"]
        for pin, prefix in ((codex, "Codex"), (codex["Host"], "CodexHost")):
            pin["URL"], pin["SHA256"] = new[prefix + "TarballURL"], new[prefix + "SHA256"]
    return json.dumps(pins, indent=2) + "\n"


def replace_constants(text, values):
    for name, value in values.items():
        if name.endswith("SHA256") and not re.fullmatch(r"[0-9a-f]{64}", value):
            fail(f"{name}: {value!r} is not a SHA-256")
        if name.endswith("URL") and not re.fullmatch(r"https://[A-Za-z0-9./_-]+", value):
            fail(f"{name}: {value!r} is not a plain address")
        text, count = re.subn(rf'^(\s*(?:const )?{name}\s*=\s*"?)[^"\n]*("?)$',
                              lambda m, v=value: m[1] + v + m[2], text, flags=re.M)
        if count != 1:
            fail(f"{count} constants {name}, expected one")
    return text


def main():
    options = argparse.ArgumentParser(description="Bring the image's downloads up to date.")
    options.add_argument("--check", action="store_true", help="compare only")
    check = options.parse_args().check

    pins, source = PINS.read_text(), SOURCE.read_text()
    current = {
        "Ubuntu": constant(source, "PinnedRelease"),
        "Node.js": constant(pins, "NodeVersion"),
        "Claude Code": constant(pins, "ClaudeCodeVersion"),
        "Codex": constant(pins, "CodexVersion"),
        "Chromium": constant(pins, "ChromiumVersion"),
        "chrome-devtools-mcp": constant(pins, "ChromeDevtoolsMCPVersion"),
    }
    latest = newest()
    old = []
    for name, now in current.items():
        if name == "Ubuntu":
            behind = latest[name] > now
        else:
            behind = number(latest[name]) > number(now)
        print(f"{name:20} {now:20} " + (f"-> {latest[name]}" if behind else "newest"))
        if behind:
            old.append(name)
    if not old or check:
        return 1 if old else 0

    makers = {"Node.js": node_values, "Claude Code": claude_values, "Codex": codex_values,
              "Chromium": chromium_values, "chrome-devtools-mcp": mcp_values}
    values = {}
    for name in old:
        if name in makers:
            values |= makers[name](latest[name])

    amd64 = amd64_pins(AMD64.read_text(), latest, old)

    # Everything is read and checked before the first file is written.
    AMD64.write_text(amd64)
    PINS.write_text(replace_constants(pins, values))
    if "Ubuntu" in old:
        SOURCE.write_text(replace_constants(source, {"PinnedRelease": latest["Ubuntu"]}))
    for name, file in (("Claude Code", "claude-code.json"), ("Codex", "codex.json")):
        if name in old:
            path = AGENTS / file
            text, count = re.subn(rf'("version": "){re.escape(current[name])}"',
                                  rf'\g<1>{latest[name]}"', path.read_text())
            if count != 1:
                fail(f"{file}: {count} versions, expected one")
            path.write_text(text)
    if "Chromium" in old:
        major = latest["Chromium"].split(".")[0]
        text, count = re.subn(r"(UserAgent = .*Chrome/)\d+", rf"\g<1>{major}", BROWSER.read_text())
        if count != 1:
            fail("chromium.go: no User-Agent to change")
        BROWSER.write_text(text)
    subprocess.run(["go", "test", "./internal/seed", "-run", "^TestPinsFileHoldsThePins$", "-update"],
                   cwd=ROOT / "imagebuilder", check=True, timeout=300)
    print("Written. Run the tests of imagebuilder and Images, build an image, then commit.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
