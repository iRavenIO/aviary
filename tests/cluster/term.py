#!/usr/bin/env python3
"""Runs a command in a terminal of its own and does what a person does there.

Usage: term.py <output file> <step>... -- <command>...

Steps, in their order:
  size:<rows>x<columns>     the window gets this size; the first one holds from the start
  wait:<seconds>            time passes
  type:<text>               keys; \\r, \\x1d and the like as in Python
  until:<seconds>:<text>    the text comes after the last step that typed or ran something; else a word on stderr
  run:<command>             a command of the shell beside the terminal
  end:<seconds>             the command ends by itself

It ends with the status of the command, with 120 when a text did not come, and with 121 when the command did not end.
"""
import fcntl
import os
import pty
import signal
import struct
import subprocess
import sys
import termios
import threading
import time

cut = sys.argv.index("--")
path, steps, command = sys.argv[1], sys.argv[2:cut], sys.argv[cut + 1:]
seen, said = bytearray(), threading.Lock()


def size(fd, text):
    rows, columns = map(int, text.split("x"))
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))


child, terminal = pty.fork()
if child == 0:
    if steps and steps[0].startswith("size:"):
        size(0, steps[0][5:])
    os.execvp(command[0], command)


def read():
    with open(path, "wb") as out:
        while True:
            try:
                part = os.read(terminal, 65536)
            except OSError:
                return
            if not part:
                return
            out.write(part)
            out.flush()
            with said:
                seen.extend(part)


reader = threading.Thread(target=read, daemon=True)
reader.start()
missing, mark, status = False, 0, None


def over(seconds):
    global status
    limit = time.monotonic() + seconds
    while status is None and time.monotonic() < limit:
        done, code = os.waitpid(child, os.WNOHANG)
        if done:
            status = os.waitstatus_to_exitcode(code)
        else:
            time.sleep(0.1)


for step in steps:
    word, _, rest = step.partition(":")
    if word == "size":
        size(terminal, rest)
    elif word == "wait":
        time.sleep(float(rest))
    elif word == "type":
        mark = len(seen)
        try:
            os.write(terminal, rest.encode().decode("unicode_escape").encode("latin-1"))
        except OSError as problem:
            print(f"term.py: nobody takes the keys: {problem}", file=sys.stderr)
            missing = True
    elif word == "run":
        mark = len(seen)
        subprocess.run(rest, shell=True, check=False)
    elif word == "until":
        seconds, _, text = rest.partition(":")
        limit = time.monotonic() + float(seconds)
        while text.encode() not in bytes(seen[mark:]):
            if time.monotonic() > limit:
                print(f"term.py: this did not come: {text}", file=sys.stderr)
                missing = True
                break
            time.sleep(0.1)
    elif word == "end":
        over(float(rest))
    else:
        sys.exit(f"term.py: no such step: {step}")
over(5)
if status is None:
    os.kill(child, signal.SIGKILL)
    os.waitpid(child, 0)
    status = 121
reader.join(5)
sys.exit(120 if missing else status)
