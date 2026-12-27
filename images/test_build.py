"""Tests of prepare.py and of the build files. Nothing is built. Run: python3 -I images/test_build.py"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import check  # noqa: E402
import prepare  # noqa: E402

ROOT = prepare.ROOT


def definitions():
    folder = os.path.join(ROOT, prepare.DEFINITIONS)
    return [json.loads(source(os.path.join(folder, f))) for f in sorted(os.listdir(folder)) if f.endswith(".json")]


def copy_of_sources(folder):
    """The files prepare.py reads, copied so that a test can change them."""
    for path in (prepare.TEMPLATE, prepare.PINS["arm64"], prepare.UBUNTU, prepare.DEFINITIONS):
        source, target = os.path.join(ROOT, path), os.path.join(folder, path)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        (shutil.copytree if os.path.isdir(source) else shutil.copy)(source, target)


def edit_pins(folder, change):
    path = os.path.join(folder, prepare.PINS["arm64"])
    with open(path, encoding="utf-8") as handle:
        pins = json.load(handle)
    change(pins)
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(pins, handle)


def shell_check(case, texts):
    with tempfile.TemporaryDirectory() as folder:
        for name, (shell, text) in texts.items():
            path = os.path.join(folder, name)
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(text)
            case.assertEqual(subprocess.run([shell, "-n", path]).returncode, 0, name)
            if shutil.which("shellcheck"):
                done = subprocess.run(["shellcheck", "-s", shell, path], capture_output=True, text=True)
                case.assertEqual(done.returncode, 0, name + "\n" + done.stdout)


def source(name):
    with open(os.path.join(HERE, name), encoding="utf-8") as handle:
        return handle.read()


class BaseTests(unittest.TestCase):
    def test_context_from_the_repository(self):
        files = prepare.prepare("arm64")
        names = files["packages.txt"].split()
        for wanted in ("git", "curl", "ca-certificates", "sudo", "openssh-client", "iproute2", "nftables"):
            self.assertIn(wanted, names)
        for refused in ("podman", "openssh-server", "docker-compose-v2", "libnss3"):
            self.assertNotIn(refused, names)
        self.assertIn('real=/usr/bin/sudo', files["sudo-front"])
        self.assertIn("StrictHostKeyChecking accept-new", files["ssh_config"])
        self.assertRegex(files["release"], r"^\d\d\.\d\d\n$")

    def test_shell_files(self):
        files = prepare.prepare("arm64")
        shell_check(self, {"install-base.sh": ("bash", source("install-base.sh")),
                           "sudo-front": ("sh", files["sudo-front"]),
                           "node.env": ("sh", "# shellcheck disable=SC2034\n" + files["node.env"]),
                           "download.sh": ("bash", files["download.sh"])})

    def test_amd64_has_no_pins_yet(self):
        # When pins-amd64.json exists, this becomes a test of the amd64 context.
        if not os.path.exists(os.path.join(ROOT, prepare.PINS["amd64"])):
            with self.assertRaisesRegex(prepare.Refused, "does not exist"):
                prepare.prepare("amd64")

    def test_refuses_a_download_for_the_other_processor(self):
        with tempfile.TemporaryDirectory() as folder:
            copy_of_sources(folder)
            shutil.copy(os.path.join(folder, prepare.PINS["arm64"]), os.path.join(folder, prepare.PINS["amd64"]))
            with self.assertRaisesRegex(prepare.Refused, "not a download for amd64"):
                prepare.prepare("amd64", folder)

    def test_refuses_a_missing_or_hostile_pin(self):
        for value in ("", "0" * 63, "$(id)"):
            with tempfile.TemporaryDirectory() as folder:
                copy_of_sources(folder)
                edit_pins(folder, lambda p: p["shared"]["node"].update(SHA256=value))
                with self.assertRaisesRegex(prepare.Refused, "SHA-256"):
                    prepare.prepare("arm64", folder)

    def test_refuses_an_image_without_a_digest(self):
        with tempfile.TemporaryDirectory() as folder:
            command = [sys.executable, "-I", os.path.join(HERE, "prepare.py"), "--arch", "arm64", "--out", folder]
            tag = subprocess.run(command + ["--image", "ubuntu:24.04"], capture_output=True)
            self.assertEqual(tag.returncode, 1)
            digest = subprocess.run(command + ["--image", "ubuntu@sha256:" + "0" * 64], capture_output=True)
            self.assertEqual(digest.returncode, 0)


class AgentsTests(unittest.TestCase):
    def test_every_definition_is_installed_at_its_version(self):
        files = prepare.prepare("arm64", layer="agents")
        rows = [line.split("\t") for line in files["agents.tsv"].splitlines()]
        wanted = [d for d in definitions() if "linux" in d["guests"]]
        self.assertEqual(files["agents.label"].split(","), [d["command"] for d in wanted])
        for definition in wanted:
            mine = [r for r in rows if r[0] == definition["command"]]
            self.assertIn("/usr/local/bin/" + definition["command"], [r[5] for r in mine])
            self.assertIn(definition["install"]["verify"], files["verify.sh"])
        for row in rows:
            self.assertRegex(row[3], "^[0-9a-f]{64}$")

    def test_refuses_another_version_than_the_definition_asks(self):
        with tempfile.TemporaryDirectory() as folder:
            copy_of_sources(folder)

            def raise_all(pins):
                for pin in pins["agents"].values():
                    pin["Version"] += ".1"
            edit_pins(folder, raise_all)
            with self.assertRaisesRegex(prepare.Refused, "the definition asks"):
                prepare.prepare("arm64", folder, "agents")

    def test_refuses_a_destination_outside_the_bin_folder(self):
        with tempfile.TemporaryDirectory() as folder:
            copy_of_sources(folder)

            def move(pins):
                for pin in pins["agents"].values():
                    if "BinaryPath" in pin:
                        pin["BinaryPath"] = "/usr/local/bin/../libexec/aviary-guest"
            edit_pins(folder, move)
            with self.assertRaisesRegex(prepare.Refused, "not allowed"):
                prepare.prepare("arm64", folder, "agents")

    def test_shell_files(self):
        files = prepare.prepare("arm64", layer="agents")
        shell_check(self, {"install-agents.sh": ("bash", source("install-agents.sh")),
                           "verify.sh": ("sh", files["verify.sh"])})


DOCKERFILES = ("base.Dockerfile", "services.Dockerfile")


class ModuleTests(unittest.TestCase):
    """A build sees only what its Dockerfile copies."""

    def test_every_replaced_module_is_copied(self):
        for name in DOCKERFILES:
            self.assertTrue(check.builds(source(name)), name)
            self.assertEqual(check.modules(source(name), ROOT), [], name)

    def test_a_missing_module_is_seen(self):
        for name, old, new in (("base.Dockerfile", "COPY go/link /src/go/link\n", ""),
                               ("base.Dockerfile", "COPY go/link /src/go/link", "COPY go/link /src/link"),
                               ("services.Dockerfile", "COPY gateway ./gateway\n", "")):
            text = source(name)
            self.assertIn(old, text)
            self.assertTrue(check.modules(text.replace(old, new), ROOT), (name, old, new))

    @unittest.skipUnless(shutil.which("go") or os.path.exists("/opt/homebrew/bin/go"), "no Go")
    def test_the_build_works_with_only_what_is_copied(self):
        go = shutil.which("go") or "/opt/homebrew/bin/go"
        env = dict(os.environ, GOWORK="off", GOTOOLCHAIN="local", GOPROXY="off", CGO_ENABLED="0",
                   GOOS="linux", GOARCH="arm64", GOFLAGS="-mod=readonly")
        for name in DOCKERFILES:
            for folder, packages, copies in check.builds(source(name)):
                with tempfile.TemporaryDirectory() as image:
                    for copied, place in copies:
                        shutil.copytree(os.path.join(ROOT, copied), image + place, dirs_exist_ok=True)
                    done = subprocess.run([go, "build", "-p", "2", "-o", os.path.join(image, "out") + os.sep, *packages],
                                          cwd=image + folder, env=env, capture_output=True, text=True)
                    self.assertEqual(done.returncode, 0, (name, folder, done.stderr[-2000:]))


class ServicesTests(unittest.TestCase):
    """images/services.Dockerfile, read and not built."""

    def faults(self, old="", new=""):
        text = source("services.Dockerfile")
        self.assertIn(old, text)
        return check.dockerfile(text.replace(old, new, 1) if old else text)

    def test_the_file_keeps_the_rules(self):
        self.assertEqual(self.faults(), [])

    def test_an_empty_digest_is_refused(self):
        for name in ("services.Dockerfile", "base.Dockerfile"):
            text = source(name)
            defaults = re.findall(r"(?m)^ARG (\w+_IMAGE)=(\S+)$", text)
            self.assertTrue(defaults, name)
            for argument, image in defaults:
                self.assertRegex(image, r"@sha256:[0-9a-f]{64}$")
                for bad in ("", "=ubuntu:24.04", "=" + image.split("@")[0] + "@sha256:"):
                    changed = text.replace(f"ARG {argument}={image}", f"ARG {argument}{bad}", 1)
                    self.assertIn(f"base: {argument} has no digest", check.dockerfile(changed), (name, argument, bad))

    def test_each_broken_rule_is_seen(self):
        for old, new, word in (
                ("FROM scratch AS system", "FROM alpine AS system", "base"),
                ('echo "$GO_IMAGE" | grep', "true || grep", "base"),
                ("RUN --network=none mkdir", "RUN mkdir", "network"),
                ("RUN --network=none cd go/core", "RUN cd go/core", "network"),
                ("USER 10010:10010", "USER 0:0", "user"),
                ("USER 10000:10000", "USER keeper", "user"),
                ("USER 10000:10000", "USER 10000:10000\nRUN /bin/sh", "shell"),
                ("LICENSE NOTICE", "NOTICE", "licence"),
                ('org.opencontainers.image.version="$VERSION"', 'x="y"', "version"),
                ("-X main.version=$VERSION", "", "version"),
                ("CGO_ENABLED=0 ", "", "static"),
                ("--chmod=0755 /out/keeper/", "--chmod=4755 /out/keeper/", "setuid")):
            found = self.faults(old, new)
            self.assertTrue(any(f.startswith(word) for f in found), (old, new, found))

    def test_every_program_the_chart_and_the_pods_name_is_built(self):
        named = set()
        for path in ("chart/templates/system.yaml", "chart/templates/netcheck.yaml", "go/operator/runs/pods.go"):
            with open(os.path.join(ROOT, path), encoding="utf-8") as handle:
                named.update(re.findall(r"/usr/local/bin/(a[v]?[a-z-]+)", handle.read()))
        named -= {"aviary-guest"}  # in the base image of a run
        text = source("services.Dockerfile")
        self.assertLessEqual(named, set(re.findall(r"\./cmd/([a-z-]+)", text)))

    def test_the_versions_have_a_variable(self):
        for path in re.findall(r"cd ([a-z/]+) && GOARCH", source("services.Dockerfile")):
            for program in os.listdir(os.path.join(ROOT, path, "cmd")):
                folder = os.path.join(ROOT, path, "cmd", program)
                if program in source("services.Dockerfile") and os.path.isdir(folder):
                    with open(os.path.join(folder, "main.go"), encoding="utf-8") as handle:
                        self.assertRegex(handle.read(), r"\bversion\s*=", program)


if __name__ == "__main__":
    unittest.main()
