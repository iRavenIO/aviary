"""Tests of chart-release.sh. Run: python3 -I scripts/test_chart_release.py"""
import os
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "scripts", "chart-release.sh")


def release(version, folder):
    return subprocess.run([SCRIPT, version, folder], capture_output=True, text=True)


def tree(folder):
    found = {}
    for base, folders, files in os.walk(folder):
        folders[:] = [f for f in folders if f != ".git"]
        for name in files:
            path = os.path.join(base, name)
            with open(path, "rb") as handle:
                found[os.path.relpath(path, folder)] = (os.stat(path).st_mode & 0o777, handle.read())
    return found


class ChartReleaseTests(unittest.TestCase):
    def test_two_runs_give_the_same_files(self):
        with tempfile.TemporaryDirectory() as one, tempfile.TemporaryDirectory() as two:
            self.assertEqual(release("1.2.3", one).returncode, 0)
            self.assertEqual(release("1.2.3", two).returncode, 0)
            self.assertEqual(tree(one), tree(two))
            # A second run over the first, as the build does with a checkout.
            self.assertEqual(release("1.2.3", one).returncode, 0)
            self.assertEqual(tree(one), tree(two))

    def test_the_handover_of_the_other_repository_stays(self):
        with tempfile.TemporaryDirectory() as folder:
            self.assertEqual(release("1.2.3", folder).returncode, 0)
            os.mkdir(os.path.join(folder, "docs"))
            for name in ("HANDOVER.md", "old.md"):
                with open(os.path.join(folder, "docs", name), "w", encoding="utf-8") as handle:
                    handle.write("# State\n")
            self.assertEqual(release("1.2.4", folder).returncode, 0)
            self.assertEqual(os.listdir(os.path.join(folder, "docs")), ["HANDOVER.md"])

    def test_what_the_folder_holds(self):
        with tempfile.TemporaryDirectory() as folder:
            os.mkdir(os.path.join(folder, ".git"))
            self.assertEqual(release("1.2.3", folder).returncode, 0)
            files = tree(folder)
            for name in ("Chart.yaml", "README.md", "LICENSE", "values.yaml", "templates/system.yaml"):
                self.assertIn(name, files)
            chart = files["Chart.yaml"][1].decode()
            self.assertIn("\nversion: 1.2.3\n", chart)
            self.assertIn('\nappVersion: "1.2.3"\n', chart)
            for name, (_, data) in files.items():
                for link in re.findall(r"\]\((?!https?:|#)([^)#]+)", data.decode() if name.endswith(".md") else ""):
                    path = os.path.normpath(os.path.join(folder, os.path.dirname(name), link))
                    self.assertTrue(path.startswith(folder) and os.path.exists(path), (name, link))

    @unittest.skipUnless(shutil.which("helm"), "no helm")
    def test_an_empty_image_stops_the_render(self):
        with tempfile.TemporaryDirectory() as folder:
            self.assertEqual(release("1.2.3", folder).returncode, 0)
            done = subprocess.run(["helm", "template", "aviary", folder, "--namespace", "aviary-system"],
                                  capture_output=True, text=True)
            self.assertNotEqual(done.returncode, 0)
            self.assertIn("image needs an image with a digest (@sha256:...).", done.stderr)

    def test_the_check_refuses_what_strangers_must_not_read(self):
        check = os.path.join(ROOT, "scripts", "chart-check.sh")
        os.environ["CHART_CHECK_NAMES"] = "alice|ops-team"
        self.addCleanup(os.environ.pop, "CHART_CHECK_NAMES")
        for text in ("Ask Ops-Team.", "as Alice says", "[a](gone.md)", "cd go/operator && x", "helm install aviary chart -n x"):
            with tempfile.TemporaryDirectory() as folder:
                self.assertEqual(release("1.2.3", folder).returncode, 0)
                self.assertEqual(subprocess.run([check, folder], capture_output=True).returncode, 0)
                with open(os.path.join(folder, "README.md"), "a", encoding="utf-8") as handle:
                    handle.write("\n" + text + "\n")
                self.assertEqual(subprocess.run([check, folder], capture_output=True).returncode, 1, text)

    def test_refusals(self):
        with tempfile.TemporaryDirectory() as folder:
            for version in ("v1.2.3", "1.2", "1.2.3-rc1", "1.2.3\n4", "1/g"):
                self.assertEqual(release(version, folder).returncode, 1, version)
            with open(os.path.join(folder, "mine"), "w", encoding="utf-8") as handle:
                handle.write("x")
            self.assertEqual(release("1.2.3", folder).returncode, 1)
            self.assertEqual(os.listdir(folder), ["mine"])


if __name__ == "__main__":
    unittest.main()
