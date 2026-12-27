import base64
import gzip
import io
import os
import shutil
import tarfile
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

from aviary_bench import leaks

KEY = "sk-test-not-a-real-key-000"


def tar(data: bytes) -> bytes:
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w") as archive:
        info = tarfile.TarInfo("inside.txt")
        info.size = len(data)
        archive.addfile(info, io.BytesIO(data))
    return out.getvalue()


def zipped(data: bytes) -> bytes:
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("inside.txt", data)
    return out.getvalue()


class Scan(unittest.TestCase):
    def setUp(self):
        self.folder = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.folder)

    def found(self, name: str, data: bytes) -> list[str]:
        path = self.folder / name
        path.write_bytes(data)
        try:
            return leaks.scan(self.folder, KEY)
        finally:
            path.unlink()

    def test_a_folder_without_the_key_has_nothing(self):
        (self.folder / "a.json").write_text('{"n": 1}')
        (self.folder / "b.gz").write_bytes(gzip.compress(tar(b"nothing")))
        self.assertEqual(leaks.scan(self.folder, KEY), [])

    def test_plain_base64_and_hex(self):
        raw = KEY.encode()
        cases = {"plain": raw, "hex": raw.hex().encode(), "HEX": raw.hex().upper().encode()}
        for offset in range(3):
            text = b"z" * offset + raw + b"tail"
            cases[f"b64.{offset}"] = base64.b64encode(text)
            cases[f"url.{offset}"] = base64.urlsafe_b64encode(text)
            cases[f"wrapped.{offset}"] = base64.encodebytes(b"z" * (50 + offset) + text)
        for name, data in cases.items():
            self.assertEqual(self.found(name, b"<" + data + b">"), [name])

    def test_a_plain_key_is_taken_out(self):
        (self.folder / "c").write_text(f"a {KEY} b")
        leaks.scan(self.folder, KEY)
        self.assertEqual((self.folder / "c").read_text(), "a [removed] b")

    def test_the_contents_of_archives(self):
        data = f"x {KEY}".encode()
        for name, packed in (
            ("a.gz", gzip.compress(data)),
            ("a.zip", zipped(data)),
            ("a.tar", tar(data)),
            ("a.tar.gz", gzip.compress(tar(zipped(data)))),
        ):
            self.assertEqual(self.found(name, packed), [name])

    def test_what_cannot_be_searched_counts_as_a_leak(self):
        self.assertEqual(self.found("cut.gz", gzip.compress(b"abc" * 100)[:20]), ["cut.gz"])
        with mock.patch.object(leaks, "LIMIT", 1000):
            self.assertEqual(self.found("big", b"0" * 2000), ["big"])
            self.assertEqual(self.found("bomb.gz", gzip.compress(b"0" * 5000)), ["bomb.gz"])
            self.assertEqual(self.found("bomb.zip", zipped(b"0" * 5000)), ["bomb.zip"])
        path = self.folder / "shut"
        path.write_text("x")
        path.chmod(0)
        self.assertEqual(leaks.scan(self.folder, KEY), ["shut"])
        path.unlink()
        (self.folder / "dir").mkdir(mode=0)
        self.assertEqual(leaks.scan(self.folder, KEY), ["dir"])
        (self.folder / "dir").chmod(0o700)
        os.mkfifo(self.folder / "pipe")
        self.assertEqual(leaks.scan(self.folder, KEY), ["pipe"])

    def test_names_and_the_target_of_a_link(self):
        (self.folder / KEY).mkdir()
        (self.folder / KEY / "empty").write_text("")
        self.assertEqual(len(leaks.scan(self.folder, KEY)), 1)
        shutil.rmtree(self.folder / KEY)
        (self.folder / "link").symlink_to(f"/nowhere/{KEY}")
        self.assertEqual(leaks.scan(self.folder, KEY), ["link"])


if __name__ == "__main__":
    unittest.main()
