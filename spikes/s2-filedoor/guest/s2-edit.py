#!/usr/bin/env python3
"""Spike 2 guest helper: edit visibility, inotify, locks and mmap on the share.

Throwaway code. Run as agent from s2-measure.sh. Every result line starts
with "S2 "; a line "S2 HOST <verb> <id> <guest_ns> <args>" asks the launcher
on the Mac to act on the share. Times are the guest's CLOCK_REALTIME in
nanoseconds; the launcher logs the Mac's, and the "sync" lines let the two
clocks be lined up afterwards.

  s2-edit.py sync COUNT
  s2-edit.py m2g inplace|rename RUNS DIR REL
  s2-edit.py g2m close|fsync RUNS DIR REL
  s2-edit.py inotify DIR REL
  s2-edit.py locks DIR REL

DIR is a folder on the share as the guest sees it; REL is the same folder
relative to the share root, as the launcher sees it.
"""
import ctypes
import ctypes.util
import fcntl
import hashlib
import mmap
import os
import secrets
import select
import struct
import subprocess
import sys
import time


def out(text):
    print("S2 " + text, flush=True)


def host(verb, ident, *args):
    print("S2 HOST", verb, ident, time.time_ns(), *args, flush=True)


def write_synced(path, data):
    with open(path, "wb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())


def sync_burst(count):
    for n in range(1, count + 1):
        host("sync", f"sync-{n}")
        time.sleep(0.05)


def mac_to_guest(mode, runs, folder, rel):
    """The Mac writes; the guest polls until it reads the new content."""
    for n in range(1, runs + 1):
        name = f"m2g-{mode}-{n}"
        path = os.path.join(folder, name)
        write_synced(path, b"old\n")
        time.sleep(1.0)
        token = secrets.token_hex(8)
        printed = time.time_ns()
        host("write-" + mode, name, f"{rel}/{name}", token)
        polls, seen, last = 0, 0, ""
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            polls += 1
            try:
                with open(path) as f:
                    last = f.read()
            except OSError as e:
                last = f"<{e.strerror}>"
            if last.strip() == token:
                seen = time.time_ns()
                break
            time.sleep(0.001)
        if seen:
            out(f"EDIT m2g mode={mode} run={n} id={name} g_print_ns={printed} g_seen_ns={seen} "
                f"guest_ms={(seen - printed) / 1e6:.3f} polls={polls}")
        else:
            out(f"EDIT m2g mode={mode} run={n} id={name} g_print_ns={printed} NOT-SEEN-30s "
                f"polls={polls} last={last[:40]!r}")
        time.sleep(0.5)


def guest_to_mac(mode, runs, folder, rel):
    """The guest writes; the launcher polls the Mac's copy and listens to FSEvents."""
    for n in range(1, runs + 1):
        name = f"g2m-{mode}-{n}"
        path = os.path.join(folder, name)
        content = (secrets.token_hex(8) + "\n").encode()
        host("watch", name, f"{rel}/{name}", hashlib.sha256(content).hexdigest())
        time.sleep(1.0)  # the launcher arms its watch when the line arrives
        start = time.time_ns()
        with open(path, "wb") as f:
            f.write(content)
            f.flush()
            if mode == "fsync":
                os.fsync(f.fileno())
        closed = time.time_ns()
        out(f"EDIT g2m mode={mode} run={n} id={name} g_write_start_ns={start} g_close_ns={closed}")
        time.sleep(3.0)


IN_MODIFY, IN_ATTRIB, IN_CLOSE_WRITE = 0x2, 0x4, 0x8
IN_MOVED_FROM, IN_MOVED_TO, IN_CREATE, IN_DELETE = 0x40, 0x80, 0x100, 0x200
NAMES = {IN_MODIFY: "MODIFY", IN_ATTRIB: "ATTRIB", IN_CLOSE_WRITE: "CLOSE_WRITE",
         IN_MOVED_FROM: "MOVED_FROM", IN_MOVED_TO: "MOVED_TO", IN_CREATE: "CREATE", IN_DELETE: "DELETE"}


def inotify_events(fd, seconds):
    events = []
    deadline = time.monotonic() + seconds
    while True:
        left = deadline - time.monotonic()
        if left <= 0:
            return events
        ready, _, _ = select.select([fd], [], [], left)
        if not ready:
            continue
        data = os.read(fd, 65536)
        offset = 0
        while offset < len(data):
            _, mask, _, length = struct.unpack_from("iIII", data, offset)
            name = data[offset + 16:offset + 16 + length].rstrip(b"\0").decode(errors="replace")
            flags = "|".join(v for k, v in NAMES.items() if mask & k) or hex(mask)
            events.append(f"{name}:{flags}")
            offset += 16 + length


def check_inotify(folder, rel):
    """Check 5: does inotify in the guest fire for edits made on the Mac?"""
    libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
    fd = libc.inotify_init1(os.O_NONBLOCK)
    if fd < 0:
        out(f"CHECK5 inotify_init1 failed errno={ctypes.get_errno()}")
        return
    mask = IN_MODIFY | IN_ATTRIB | IN_CLOSE_WRITE | IN_MOVED_FROM | IN_MOVED_TO | IN_CREATE | IN_DELETE
    target = os.path.join(folder, "notify-target")
    write_synced(target, b"old\n")
    wd = libc.inotify_add_watch(fd, folder.encode(), mask)
    out(f"CHECK5 watch on {folder} wd={wd} errno={ctypes.get_errno() if wd < 0 else 0}")
    time.sleep(1.0)
    inotify_events(fd, 0.5)
    # Positive control: the guest's own write must be seen.
    with open(target, "a") as f:
        f.write("guest\n")
    out(f"CHECK5 guest-write events={inotify_events(fd, 2.0)}")
    for mode in ("inplace", "rename"):
        token = secrets.token_hex(8)
        host("write-" + mode, f"check5-{mode}", f"{rel}/notify-target", token)
        events = inotify_events(fd, 10.0)
        with open(target) as f:
            content = f.read().strip()
        out(f"CHECK5 mac-write mode={mode} events={events} content-now-new={content == token}")
        time.sleep(1.0)
    os.close(fd)


CHILD_LOCK = """
import fcntl, os, sys
fd = os.open(sys.argv[1], os.O_RDWR)
try:
    if sys.argv[2] == "flock":
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    else:
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB, 100, 0)
    print("acquired")
except OSError as e:
    print("refused errno=%d %s" % (e.errno, e.strerror))
"""


def child_lock(path, kind):
    r = subprocess.run([sys.executable, "-c", CHILD_LOCK, path, kind], capture_output=True, text=True)
    return (r.stdout.strip() + " " + r.stderr.strip()[-120:]).strip()


def check_locks(folder, rel):
    """Check 6: flock, an fcntl lock and a write through mmap on the share."""
    path = os.path.join(folder, "lockfile")
    write_synced(path, b"x" * 4096)
    fd = os.open(path, os.O_RDWR)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        out(f"CHECK6 flock exclusive: acquired; second process: {child_lock(path, 'flock')} (expected refused)")
        fcntl.flock(fd, fcntl.LOCK_UN)
        out(f"CHECK6 flock after unlock, second process: {child_lock(path, 'flock')} (expected acquired)")
    except OSError as e:
        out(f"CHECK6 flock exclusive: error errno={e.errno} {e.strerror}")
    try:
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB, 100, 0)
        out(f"CHECK6 fcntl lock: acquired; second process: {child_lock(path, 'fcntl')} (expected refused)")
        fcntl.lockf(fd, fcntl.LOCK_UN, 100, 0)
    except OSError as e:
        out(f"CHECK6 fcntl lock: error errno={e.errno} {e.strerror}")
    os.close(fd)

    payload = b"mmap-write-test\n"
    try:
        with open(path, "r+b") as f:
            mapped = mmap.mmap(f.fileno(), 4096)
            mapped[0:len(payload)] = payload
            mapped.flush()
            mapped.close()
        with open(path, "rb") as f:
            data = f.read()
        out(f"CHECK6 mmap write: ok; guest reads it back={data.startswith(payload)} "
            f"expected sha256={hashlib.sha256(data).hexdigest()}")
    except OSError as e:
        out(f"CHECK6 mmap write: error errno={e.errno} {e.strerror}")
    host("hash", "check6-mmap", f"{rel}/lockfile")
    time.sleep(1.0)


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    mode = sys.argv[1]
    if mode == "sync":
        sync_burst(int(sys.argv[2]))
    elif mode == "m2g":
        mac_to_guest(sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5])
    elif mode == "g2m":
        guest_to_mac(sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5])
    elif mode == "inotify":
        check_inotify(sys.argv[2], sys.argv[3])
    elif mode == "locks":
        check_locks(sys.argv[2], sys.argv[3])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
