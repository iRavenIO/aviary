"""Tests of check.py with small layouts made here. Run: python3 -I images/test_check.py"""
import gzip
import hashlib
import io
import json
import os
import sys
import tarfile
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check  # noqa: E402

GUEST = "/usr/local/libexec/aviary-guest"


def entry(name, data=b"", mode=0o644, uid=0, kind=tarfile.REGTYPE, link="", pax=None):
    info = tarfile.TarInfo(name)
    info.type, info.mode, info.uid, info.gid = kind, mode, uid, uid
    info.linkname, info.pax_headers = link, pax or {}
    info.size = len(data) if kind == tarfile.REGTYPE else 0
    return info, data


def link(name, target):
    return entry(name, kind=tarfile.SYMTYPE, link=target)


def good():
    passwd = b"root:x:0:0:root:/root:/bin/bash\nagent:x:1000:1000::/home/agent:/bin/bash\n"
    return [
        entry("usr/bin/bash", b"b", 0o755),
        link("bin", "usr/bin"),
        link("usr/bin/sh", "bash"),
        entry("usr/bin/sudo", b"s", 0o4755),
        entry("usr/local/bin/sudo", b"front", 0o755),
        entry(GUEST[1:], b"guest", 0o755),
        link("usr/local/bin/aviary-request", GUEST),
        link("usr/local/bin/aviary-sift", GUEST),
        entry("etc/passwd", passwd),
        entry("etc/shadow", b"root:*:1::::::\nagent:!:1::::::\n", 0o640),
        entry("etc/ssl/certs/ca-certificates.crt", b"certs"),
        entry("etc/aviary/image.json", b'{"imageId": "x"}'),
    ]


def config(**inner):
    base = {"User": "0", "Entrypoint": [GUEST], "Labels": {
        "com.iraven.aviary.image.contract": "1", "com.iraven.aviary.image.kind": "base",
        "org.opencontainers.image.version": "0.0.0", "org.opencontainers.image.licenses": "Apache-2.0"}}
    base.update(inner)
    return {"os": "linux", "architecture": "arm64", "config": base}


def layout(folder, layers, cfg=None):
    os.makedirs(os.path.join(folder, "blobs", "sha256"))

    def put(data, kind):
        digest = hashlib.sha256(data).hexdigest()
        with open(os.path.join(folder, "blobs", "sha256", digest), "wb") as handle:
            handle.write(data)
        return {"mediaType": kind, "digest": "sha256:" + digest, "size": len(data)}

    descriptors = []
    for layer in layers:
        raw = io.BytesIO()
        with tarfile.open(fileobj=raw, mode="w", format=tarfile.PAX_FORMAT) as archive:
            for info, data in layer:
                archive.addfile(info, io.BytesIO(data))
        descriptors.append(put(gzip.compress(raw.getvalue()), "application/vnd.oci.image.layer.v1.tar+gzip"))
    manifest = {"config": put(json.dumps(cfg or config()).encode(), "application/vnd.oci.image.config.v1+json"),
                "layers": descriptors}
    index = {"manifests": [put(json.dumps(manifest).encode(), "application/vnd.oci.image.manifest.v1+json")]}
    with open(os.path.join(folder, "index.json"), "w", encoding="utf-8") as handle:
        json.dump(index, handle)


class CheckTests(unittest.TestCase):
    def faults(self, *extra, cfg=None, base=None, guest=True):
        with tempfile.TemporaryDirectory() as folder:
            layout(folder, [base or good(), *extra], cfg)
            return check.check(folder, guest)

    def assertFault(self, part, *extra, **more):
        found = self.faults(*extra, **more)
        self.assertTrue(any(part in f for f in found), f"no {part!r} in {found}")

    def test_good_image(self):
        self.assertEqual(self.faults(), [])

    def test_hostile_paths(self):
        self.assertFault("absolute or has", [entry("/etc/passwd", b"x")])
        self.assertFault("absolute or has", [entry("usr/../../x", b"x")])
        self.assertFault("leaves the tree", [link("etc/out", "../../host")])
        self.assertFault("through a link", [link("etc/dir", "/root"), entry("etc/dir/x", b"x")])
        self.assertFault("no file in the tree", [entry("etc/h", kind=tarfile.LNKTYPE, link="../shadow")])

    def test_whiteouts(self):
        self.assertFault("is missing", [entry("usr/local/bin/.wh.sudo")])
        self.assertFault("certificate store", [entry("etc/ssl/certs/.wh..wh..opq")])
        self.assertFault("names no file", [entry("etc/.wh..")])
        # A file that a later layer removes is gone for the checks too.
        self.assertEqual(self.faults([entry("root/.netrc", b"x")], [entry("root/.wh..netrc")]), [])

    def test_sizes(self):
        saved = check.MAX_FILE, check.MAX_TOTAL
        try:
            check.MAX_FILE = 1000
            self.assertFault("larger than", [entry("opt/big", b"0" * 1001)])
            check.MAX_TOTAL = 100_000
            with self.assertRaisesRegex(check.Unreadable, "size limit"):
                self.faults([entry("opt/bomb", bytes(1 << 20))])
        finally:
            check.MAX_FILE, check.MAX_TOTAL = saved

    def test_setuid_and_special_files(self):
        self.assertFault("usr/bin/su has a setuid", [entry("usr/bin/su", b"x", 0o4755)])
        self.assertFault("opt/g has a setuid", [entry("opt/g", b"x", 0o2755)])
        self.assertFault("opt/copy has a setuid", [entry("opt/copy", kind=tarfile.LNKTYPE, link="usr/bin/sudo")])
        caps = {"SCHILY.xattr.security.capability": "x"}
        self.assertFault("capabilities", [entry("opt/c", b"x", 0o755, pax=caps)])
        self.assertFault("special file", [entry("opt/dev", kind=tarfile.CHRTYPE)])

    def test_users_and_rights(self):
        shadow = entry("etc/shadow", b"agent:$6$abc:1::::::\n")
        self.assertFault("has a password", [shadow])
        self.assertFault("standing sudo", [entry("etc/sudoers.d/a", b"agent ALL=(ALL) NOPASSWD: ALL\n")])
        self.assertFault("changed by someone", [entry("usr/local/bin/sudo", b"x", 0o755, uid=1000)])
        self.assertFault("changed by someone", [entry("usr/local/bin", mode=0o777, kind=tarfile.DIRTYPE)])
        passwd = b"root:x:0:0::/root:/bin/bash\nubuntu:x:1000:1000::/home/u:/bin/bash\n"
        self.assertFault("shares uid 1000", [entry("etc/passwd", passwd)])

    def test_secrets_and_state(self):
        self.assertFault("holds a key", [entry("etc/ssh/ssh_host_ed25519_key", b"x")])
        self.assertFault("private key", [entry("etc/x.pem", b"-----BEGIN PRIVATE KEY-----\n")])
        self.assertFault("GIT_TOKEN", cfg=config(Env=["GIT_TOKEN=abc"]))
        self.assertFault("package manager", [entry("var/lib/apt/lists/archive_Packages", b"x")])

    def test_config(self):
        self.assertFault("entry point", cfg=config(Entrypoint=["/bin/sh"]))
        self.assertFault("start as root", cfg=config(User="agent"))
        self.assertFault("contract must be", cfg=config(Labels={}))

    def test_without_guest(self):
        base = [e for e in good() if e[0].name != GUEST[1:]]
        self.assertFault("aviary-guest is missing", base=base)
        cfg = config(Entrypoint=None)
        self.assertEqual(self.faults(base=base, cfg=cfg, guest=False), [])

    def test_agents_layer(self):
        labels = dict(config()["config"]["Labels"], **{"com.iraven.aviary.image.kind": "agents",
                                                       "com.iraven.aviary.image.agents": "tool"})
        self.assertFault("usr/local/bin/tool is missing", cfg=config(Labels=labels))

    def test_digest_of_the_one_image(self):
        with tempfile.TemporaryDirectory() as folder:
            layout(folder, [good()])
            path = os.path.join(folder, "index.json")
            with open(path, encoding="utf-8") as handle:
                index = json.load(handle)
            self.assertEqual(check.digest_of(folder), index["manifests"][0]["digest"])
            index["manifests"] *= 2
            with open(path, "w", encoding="utf-8") as handle:
                json.dump(index, handle)
            with self.assertRaisesRegex(check.Unreadable, "exactly one"):
                check.digest_of(folder)

    def test_damaged_layout(self):
        with tempfile.TemporaryDirectory() as folder:
            layout(folder, [good()])
            blobs = os.path.join(folder, "blobs", "sha256")
            for name in os.listdir(blobs):
                with open(os.path.join(blobs, name), "ab") as handle:
                    handle.write(b"x")
            with self.assertRaisesRegex(check.Unreadable, "stated digest"):
                check.check(folder)
            with open(os.path.join(folder, "index.json"), "w", encoding="utf-8") as handle:
                json.dump({"manifests": [{"digest": "sha256:../../x", "size": 1}]}, handle)
            with self.assertRaisesRegex(check.Unreadable, "not a sha256"):
                check.check(folder)


if __name__ == "__main__":
    unittest.main()
