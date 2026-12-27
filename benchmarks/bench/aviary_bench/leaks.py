"""Looks for the key in the files of a paid gate.

It searches names, the targets of links, the bytes of files and what gzip, zip and tar files hold,
for the key as it is, in hex and in base64. What it cannot search counts as a leak. It does not
find a key that was changed in another way, so a clean search never says that the results may be
published.
"""

import base64
import gzip
import io
import os
import stat
import tarfile
import zipfile
from pathlib import Path

LIMIT = 256 * 1024 * 1024  # of one file, and of all that is unpacked from it
DEPTH = 4  # of an archive in an archive


class _TooMuch(Exception):
    pass


def needles(key: str) -> list[bytes]:
    raw = key.encode()
    found = [raw, raw.hex().encode(), raw.hex().upper().encode()]
    for offset in range(3):
        text = base64.b64encode(bytes(offset) + raw)
        # Only the characters that the bytes before and after the key cannot change.
        part = text[(offset * 8 + 5) // 6 : (offset + len(raw)) * 8 // 6]
        found += [part, part.translate(bytes.maketrans(b"+/", b"-_"))]
    return found


def _hit(data: bytes, wanted: list[bytes]) -> bool:
    joined = data.replace(b"\r", b"").replace(b"\n", b"")  # base64 in lines
    return any(part in data or part in joined for part in wanted)


def _inside(data: bytes, wanted: list[bytes], left: list[int], depth: int) -> bool:
    """Whether the archive `data` holds the key. `left` is what may still be unpacked."""

    def part(stream) -> bool:
        content = stream.read(left[0] + 1)
        left[0] -= len(content)
        if left[0] < 0:
            raise _TooMuch
        return _hit(content, wanted) or _inside(content, wanted, left, depth + 1)

    packed = data[:2] == b"\x1f\x8b"
    zipped = data[:4] == b"PK\x03\x04" or zipfile.is_zipfile(io.BytesIO(data))
    tarred = data[257:262] == b"ustar"
    if not (packed or zipped or tarred):
        return False
    if depth >= DEPTH:
        raise _TooMuch
    if packed:
        with gzip.GzipFile(fileobj=io.BytesIO(data)) as stream:
            return part(stream)
    if zipped:
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            for info in archive.infolist():
                with archive.open(info) as stream:
                    if _hit(info.filename.encode(), wanted) or part(stream):
                        return True
        return False
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:") as archive:
        for member in archive:
            if member.isfile() and part(archive.extractfile(member)):
                return True
    return False


def _file(path: str, wanted: list[bytes]) -> bool:
    mode = os.lstat(path).st_mode
    if stat.S_ISLNK(mode):
        return _hit(os.fsencode(os.readlink(path)), wanted)
    if stat.S_ISDIR(mode):
        return False
    if not stat.S_ISREG(mode) or os.path.getsize(path) > LIMIT:
        return True
    with open(path, "rb") as stream:
        data = stream.read()
    if _hit(data, wanted):
        clean = data
        for part in wanted:
            clean = clean.replace(part, b"[removed]")
        with open(path, "wb") as stream:
            stream.write(clean)
        return True
    return _inside(data, wanted, [LIMIT], 0)


def scan(folder: Path, key: str) -> list[str]:
    """The names under `folder` that hold the key or could not be searched. The key is taken out
    of a file that holds it openly; anything else is left for the person."""
    wanted = needles(key)
    found: list[str] = []
    if not folder.exists():
        return found

    def shown(path: str) -> str:
        return os.path.relpath(path, folder).replace(key, "[key]")

    def unreadable(error: OSError) -> None:
        found.append(shown(error.filename))

    for root, folders, files in os.walk(folder, onerror=unreadable):
        for name in folders + files:
            path = os.path.join(root, name)
            try:
                leaked = _hit(os.fsencode(name), wanted) or _file(path, wanted)
            except Exception:  # whatever stops the search: it was not searched
                leaked = True
            if leaked:
                found.append(shown(path))
    return found
