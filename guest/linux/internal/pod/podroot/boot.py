#!/usr/bin/env python3
"""Makes a copy of a built disk run the script at the start of its second disk, and nothing else.

    boot.py <disk.raw>

systemd takes one command from the kernel's arguments and powers off after it. macOS cannot mount the disk, so
the text of grub.cfg is changed in place at the same length: the root is named by its label, which is shorter
than its UUID. Only for a copy of an image that is thrown away.
"""

import re
import struct
import sys

SMALL = 4 << 30  # the root is larger than this, and the folder /boot has a partition of its own
ENTRY = re.compile(rb"\tlinux\t\S+ (root=UUID=[0-9a-f-]{36} ro +console=tty1 console=hvc0)")
NEW = b'root=LABEL=cloudimg-rootfs ro console=hvc0 "systemd.run=sh /dev/vdb"'


def change(path: str) -> int:
    changed = 0
    with open(path, "r+b") as disk:
        disk.seek(512)
        head = disk.read(512)
        if head[:8] != b"EFI PART":
            sys.exit("boot.py: this is no disk with a partition table")
        (table,) = struct.unpack("<Q", head[72:80])
        count, size = struct.unpack("<II", head[80:88])
        disk.seek(table * 512)
        entries = disk.read(count * size)
        for n in range(count):
            entry = entries[n * size : (n + 1) * size]
            first, last = struct.unpack("<QQ", entry[32:48])
            length = (last - first + 1) * 512
            if entry[:16] == bytes(16) or length > SMALL:
                continue
            disk.seek(first * 512)
            data = disk.read(length)
            for found in ENTRY.finditer(data):
                old = found.group(1)
                new = NEW.ljust(len(old))
                if len(new) != len(old):
                    sys.exit("boot.py: there is no room in the boot entry")
                disk.seek(first * 512 + found.start(1))
                disk.write(new)
                changed += 1
    return changed


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    if change(sys.argv[1]) == 0:
        sys.exit("boot.py: no boot entry was found")
