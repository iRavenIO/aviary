"""Tar archives between the Mac and a container.

What comes out of a container was written by an agent. It is unpacked with Python's `data` filter:
no path or link leaves the target folder, no device is made and no owner is taken over.
"""

import errno
import logging
import os
import tarfile
import tempfile
from pathlib import Path
from typing import BinaryIO

# Names that Linux takes and the Mac's file system does not.
_REFUSED_BY_THE_MAC = {errno.EILSEQ, errno.EINVAL, errno.ENAMETOOLONG}


def pack_folder(source: Path, into: BinaryIO) -> None:
    """The contents of `source`, owned by root, links kept as links. Not the folder itself."""

    def owned_by_root(member: tarfile.TarInfo) -> tarfile.TarInfo:
        member.uid = member.gid = 0
        member.uname = member.gname = ""
        return member

    if not source.is_dir():
        raise FileNotFoundError(f"There is no folder {source}.")
    with tarfile.open(fileobj=into, mode="w") as archive:
        for child in sorted(source.iterdir()):
            archive.add(child, arcname=child.name, filter=owned_by_root)


def _members(archive: tarfile.TarFile, most: int) -> list[tarfile.TarInfo]:
    """All members. Reads to the end first, so a cut archive fails before a file is written."""
    members = archive.getmembers()
    # A sparse member can say more than the archive holds.
    if sum(member.size for member in members) > most:
        raise ValueError(f"The files are larger than {most} bytes together.")
    return members


def unpack_folder(source: BinaryIO, target: Path, most: int, logger: logging.Logger) -> None:
    """Unpacks into `target`. A member that is refused is left out and named in the log."""
    target.mkdir(parents=True, exist_ok=True)
    left_out = 0
    with tarfile.open(fileobj=source, mode="r:") as archive:
        for member in _members(archive, most):
            try:
                archive.extract(member, target, filter="data")
                continue
            except tarfile.FilterError as error:
                reason = type(error).__name__
            except OSError as error:
                if error.errno not in _REFUSED_BY_THE_MAC:
                    raise
                reason = os.strerror(error.errno)
            left_out += 1
            if left_out <= 10:
                logger.warning("Left out of the copy: %r (%s)", member.name, reason)
    if left_out > 10:
        logger.warning("Left out of the copy: %d entries in all", left_out)


def unpack_file(source: BinaryIO, target: Path, most: int) -> None:
    """Writes the one regular file of the archive to `target`, never through a link."""
    with tarfile.open(fileobj=source, mode="r:") as archive:
        members = _members(archive, most)
        if len(members) != 1 or not members[0].isreg():
            raise ValueError("The copy does not hold exactly one regular file.")
        target.parent.mkdir(parents=True, exist_ok=True)
        # Written beside the target and moved over it: `tarfile` writes through a link that is
        # already there.
        with tempfile.TemporaryDirectory(dir=target.parent, prefix=".copy-") as beside:
            members[0].name = "file"
            archive.extract(members[0], beside, filter="data")
            os.replace(Path(beside, "file"), target)
