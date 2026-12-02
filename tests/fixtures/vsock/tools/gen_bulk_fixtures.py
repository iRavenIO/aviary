# Writes the M2b fixtures of the agent's saved state (plan task 16) into tests/fixtures/vsock/.
# Kept as the record of how they were made. It ran once, from the repository root, with
# `python3 -I`:
#
# - every configureRun fixture gains `"persist":[]`, so each case keeps its meaning;
# - new configureRun cases cover `persist`;
# - the M1 placeholder `run-vm-collect-state` goes: `collectState` is now a message, and its
#   cases are in bulk/cases.json with `restoreState`;
# - bulk/cases.json and its streams cover the frames of the bulk channel.
#
# Steps 1 to 3 run once: they are left out when the placeholder is gone. Step 4 writes the
# bulk fixtures again on every run.
import json, os, struct

D = 'tests/fixtures/vsock'
B = f'{D}/bulk'
index = json.load(open(f'{D}/cases.json'))
trailing = open(f'{D}/cases.json').read().endswith('\n')
names = {c['name'] for c in index['cases']}
first = 'run-vm-collect-state' in names
assert first == ('configure-run-persist-one' not in names)


def canon(o):
    return json.dumps(o, sort_keys=True, separators=(',', ':'), ensure_ascii=False).encode()


def frame(t, payload):
    return struct.pack('>IB', len(payload), t) + payload


if first:
    # 1. Add `"persist":[]` to every configureRun fixture, by text: some are not valid JSON on
    #    purpose. Canonical order puts "persist" before "runId", or before "shareTag" when the
    #    case has no runId.
    for c in index['cases']:
        path = f"{D}/{c['file']}.json"
        if not os.path.exists(path):
            continue
        p = open(path, 'rb').read()
        if b'"type":"configureRun"' not in p:
            continue
        h = bytes.fromhex(open(f"{D}/{c['file']}.hex").read().strip())
        assert h == frame(1, p), c['name']
        key = b'"runId"' if b'"runId"' in p else b'"shareTag"'
        at = p.index(key)
        p = p[:at] + b'"persist":[],' + p[at:]
        assert len(p) <= 1 << 20, c['name']
        open(path, 'wb').write(p)
        open(f"{D}/{c['file']}.hex", 'w').write(frame(1, p).hex() + '\n')

    # 2. Drop the collectState placeholder.
    for c in index['cases']:
        if c['name'] == 'run-vm-collect-state':
            for ext in ('json', 'hex'):
                os.remove(f"{D}/{c['file']}.{ext}")
    index['cases'] = [c for c in index['cases'] if c['name'] != 'run-vm-collect-state']
    names.discard('run-vm-collect-state')

    # 3. New configureRun cases for persist, built on configure-run-minimal.
    base = json.loads(open(f'{D}/configure-run-minimal.json', 'rb').read())
    assert base['persist'] == []


    def add(name, expect, reason, payload):
        assert name not in names, name
        names.add(name)
        open(f'{D}/{name}.json', 'wb').write(payload)
        open(f'{D}/{name}.hex', 'w').write(frame(1, payload).hex() + '\n')
        index['cases'].append(dict(name=name, file=name, channel='control', direction='hostToGuest',
                                   expect=expect, reason=reason))


    def persist(tag, value, ok, reason):
        m = dict(base)
        m['persist'] = value
        add(f'configure-run-persist-{tag}', 'value' if ok else 'refuseMessage', reason, canon(m))


    m = dict(base)
    del m['persist']
    add('configure-run-missing-persist', 'refuseMessage', 'configureRun without persist', canon(m))
    long_entry = '~/' + 'a' * 512
    persist('one', ['~/.claude'], True, 'one persist entry')
    persist('two', ['~/.claude', '~/.config/aviary'], True, 'two entries side by side')
    persist('eight', [f'~/d{i}' for i in range(8)], True, 'eight entries, the limit')
    persist('nine', [f'~/d{i}' for i in range(9)], False, 'nine entries, one over the limit')
    persist('long-max', [long_entry], True, 'an entry of 514 bytes, the limit')
    persist('long', [long_entry + 'a'], False, 'an entry of 515 bytes')
    persist('unicode', ['~/café'], True, 'an entry with a non-ASCII name')
    persist('no-prefix', ['.claude'], False, 'an entry without ~/')
    persist('absolute', ['/root/.claude'], False, 'an absolute entry')
    persist('home', ['~/'], False, 'the home itself')
    persist('tilde', ['~'], False, 'the home without a slash')
    persist('tilde-user', ['~root/.claude'], False, 'another user home')
    persist('dotdot', ['~/../etc'], False, 'an entry that leaves the home')
    persist('inner-dotdot', ['~/a/../b'], False, 'an entry with a .. component')
    persist('dot', ['~/./a'], False, 'an entry with a . component')
    persist('double-slash', ['~//a'], False, 'an entry with an empty component')
    persist('trailing-slash', ['~/a/'], False, 'an entry with a trailing slash')
    persist('newline', ['~/a\nb'], False, 'an entry with a line feed')
    persist('nul', ['~/a\u0000b'], False, 'an entry with U+0000')
    persist('empty', [''], False, 'an empty entry')
    persist('twice', ['~/a', '~/a'], False, 'an entry twice')
    persist('nested', ['~/a', '~/a/b'], False, 'an entry below another')
    persist('nested-reverse', ['~/a/b', '~/a'], False, 'an entry above another')
    persist('sibling-prefix', ['~/a', '~/ab'], True, 'entries that share a prefix but no component')
    persist('number', [1], False, 'an entry that is a number')
    m = dict(base)
    m['persist'] = '~/.claude'
    add('configure-run-persist-not-array', 'refuseMessage', 'persist that is a string', canon(m))

    out = json.dumps(index, indent=2, ensure_ascii=False) + ('\n' if trailing else '')
    open(f'{D}/cases.json', 'w').write(out)

# 4. The bulk channel.
os.makedirs(B, exist_ok=True)
bulk = dict(
    limits=dict(payloadBytes=256 * 1024, files=20000, fileBytes=64 << 20,
                totalBytes=256 << 20, pathBytes=1024, modeMax=0o777,
                skippedMax=2 ** 32 - 1, persistEntries=8, persistEntryBytes=514),
    streams=[], control=[])


def f_file(path, mode, size):
    p = path.encode() if isinstance(path, str) else path
    return frame(1, struct.pack('>HQ', mode, size) + p)


def f_data(b):
    return frame(2, b)


def f_end(files, total, skipped=0):
    return frame(3, struct.pack('>IQI', files, total, skipped))


def f_abort():
    return frame(4, b'')


def stream(name, expect, reason, parts, frames=None, result=None, persist=('~/.claude',)):
    raw = b''.join(parts)
    open(f'{B}/{name}.hex', 'w').write(raw.hex() + '\n')
    case = dict(name=name, file=name, persist=list(persist), expect=expect, reason=reason)
    if expect == 'value':
        case['frames'] = frames
        case['result'] = result
    if expect == 'abort':
        case['frames'] = frames
    bulk['streams'].append(case)


def j_file(path, mode, size):
    return dict(type='file', path=path, mode=mode, size=size)


def j_data(b):
    return dict(type='data', hex=b.hex())


def j_end(files, total, skipped=0):
    return dict(type='end', files=files, bytes=total, skipped=skipped)


big = bytes(range(256)) * 1024
V = 'value'
stream('empty', V, 'no record', [f_end(0, 0)], [j_end(0, 0)], dict(files=0, bytes=0, skipped=0))
stream('one-file', V, 'one file in one data frame',
       [f_file('.claude/a', 0o600, 5), f_data(b'hello'), f_end(1, 5)],
       [j_file('.claude/a', 0o600, 5), j_data(b'hello'), j_end(1, 5)],
       dict(files=1, bytes=5, skipped=0))
stream('empty-file', V, 'a file of no bytes has no data frame',
       [f_file('.claude/e', 0o644, 0), f_end(1, 0)],
       [j_file('.claude/e', 0o644, 0), j_end(1, 0)], dict(files=1, bytes=0, skipped=0))
stream('split-data', V, 'two files, the first in two data frames',
       [f_file('.claude/x/y', 0o640, 6), f_data(b'abc'), f_data(b'def'),
        f_file('.claude/z', 0o777, 1), f_data(b'!'), f_end(2, 7, 4)],
       [j_file('.claude/x/y', 0o640, 6), j_data(b'abc'), j_data(b'def'),
        j_file('.claude/z', 0o777, 1), j_data(b'!'), j_end(2, 7, 4)],
       dict(files=2, bytes=7, skipped=4))
stream('mode-zero', V, 'mode 0', [f_file('.claude/m', 0, 0), f_end(1, 0)],
       [j_file('.claude/m', 0, 0), j_end(1, 0)], dict(files=1, bytes=0, skipped=0))
stream('payload-max', V, 'a data frame of 256 KiB, the limit',
       [f_file('.claude/big', 0o600, len(big)), f_data(big), f_end(1, len(big))],
       [j_file('.claude/big', 0o600, len(big)), j_data(big), j_end(1, len(big))],
       dict(files=1, bytes=len(big), skipped=0))
stream('skipped-max', V, 'the largest skipped count', [f_end(0, 0, 2 ** 32 - 1)],
       [j_end(0, 0, 2 ** 32 - 1)], dict(files=0, bytes=0, skipped=2 ** 32 - 1))
stream('unicode-path', V, 'a non-ASCII path',
       [f_file('.claude/café', 0o600, 0), f_end(1, 0)],
       [j_file('.claude/café', 0o600, 0), j_end(1, 0)], dict(files=1, bytes=0, skipped=0))
stream('two-entries', V, 'records below two persist entries',
       [f_file('.a/f', 0o600, 0), f_file('.b/g/h', 0o600, 0), f_end(2, 0)],
       [j_file('.a/f', 0o600, 0), j_file('.b/g/h', 0o600, 0), j_end(2, 0)],
       dict(files=2, bytes=0, skipped=0), persist=('~/.a', '~/.b'))
stream('entry-is-file', V, 'a persist entry that is a file',
       [f_file('.gitconfig', 0o600, 0), f_end(1, 0)],
       [j_file('.gitconfig', 0o600, 0), j_end(1, 0)], dict(files=1, bytes=0, skipped=0),
       persist=('~/.gitconfig',))
stream('abort', 'abort', 'the sender gives up inside a record',
       [f_file('.claude/a', 0o600, 5), f_data(b'he'), f_abort()],
       [j_file('.claude/a', 0o600, 5), j_data(b'he'), dict(type='abort')])

R = 'refuse'
ok_file = f_file('.claude/a', 0o600, 1)
refusals = [
    ('unknown-type', 'frame type 0x05', [frame(5, b'')]),
    ('type-zero', 'frame type 0x00', [frame(0, b'')]),
    ('payload-over', 'a frame longer than 256 KiB',
     [struct.pack('>IB', 256 * 1024 + 1, 2)]),
    ('data-empty', 'a data frame of no bytes', [f_file('.claude/a', 0o600, 1), f_data(b'')]),
    ('file-short', 'a file frame with no path', [frame(1, struct.pack('>HQ', 0o600, 0))]),
    ('file-header-short', 'a file frame of 5 bytes', [frame(1, b'\0' * 5)]),
    ('path-long', 'a path of 1025 bytes', [f_file('.claude/' + 'a' * 1017, 0o600, 0)]),
    ('mode-setuid', 'mode 04755', [f_file('.claude/a', 0o4755, 0)]),
    ('mode-sticky', 'mode 01777', [f_file('.claude/a', 0o1777, 0)]),
    ('size-over', 'a file of 64 MiB and one byte', [f_file('.claude/a', 0o600, (64 << 20) + 1)]),
    ('size-huge', 'a size with the top bit set', [f_file('.claude/a', 0o600, 1 << 63)]),
    ('path-absolute', 'an absolute path', [f_file('/etc/passwd', 0o600, 0)]),
    ('path-dotdot', 'a path that climbs out', [f_file('.claude/../../etc/x', 0o600, 0)]),
    ('path-leading-dotdot', 'a path that starts with ..', [f_file('../x', 0o600, 0)]),
    ('path-dot', 'a path with a . component', [f_file('.claude/./a', 0o600, 0)]),
    ('path-double-slash', 'a path with an empty component', [f_file('.claude//a', 0o600, 0)]),
    ('path-trailing-slash', 'a path with a trailing slash', [f_file('.claude/a/', 0o600, 0)]),
    ('path-newline', 'a path with a line feed', [f_file('.claude/a\nb', 0o600, 0)]),
    ('path-nul', 'a path with a NUL byte', [f_file(b'.claude/a\0b', 0o600, 0)]),
    ('path-invalid-utf8', 'a path that is not UTF-8', [f_file(b'.claude/\xff', 0o600, 0)]),
    ('path-overlong-utf8', 'a path with an overlong slash',
     [f_file(b'.claude/\xc0\xafetc', 0o600, 0)]),
    ('path-outside', 'a record outside the persist entries',
     [f_file('.ssh/id', 0o600, 0), f_end(1, 0)]),
    ('path-entry-sibling', 'a record in a folder that only shares a prefix',
     [f_file('.claudex/a', 0o600, 0), f_end(1, 0)]),
    ('path-twice', 'a path sent twice',
     [f_file('.claude/a', 0o600, 0), f_file('.claude/a', 0o600, 0), f_end(2, 0)]),
    ('path-below-file', 'a record below a file sent before',
     [f_file('.claude/a', 0o600, 0), f_file('.claude/a/b', 0o600, 0), f_end(2, 0)]),
    ('data-outside', 'a data frame before any record', [f_data(b'x')]),
    ('data-over', 'more data than the size', [f_file('.claude/a', 0o600, 2), f_data(b'abc')]),
    ('data-after-complete', 'a data frame after the record was complete',
     [ok_file, f_data(b'x'), f_data(b'y')]),
    ('file-before-complete', 'a file frame before the data was complete',
     [f_file('.claude/a', 0o600, 2), f_data(b'a'), f_file('.claude/b', 0o600, 0)]),
    ('end-before-complete', 'the end frame before the data was complete',
     [f_file('.claude/a', 0o600, 2), f_data(b'a'), f_end(1, 2)]),
    ('end-files-mismatch', 'the end frame names another file count',
     [ok_file, f_data(b'x'), f_end(2, 1)]),
    ('end-bytes-mismatch', 'the end frame names another byte count',
     [ok_file, f_data(b'x'), f_end(1, 2)]),
    ('end-short', 'an end frame of 15 bytes', [frame(3, b'\0' * 15)]),
    ('end-long', 'an end frame of 17 bytes', [frame(3, b'\0' * 17)]),
    ('end-files-over', 'an end frame with 20001 files', [f_end(20001, 0)]),
    ('end-bytes-over', 'an end frame over 256 MiB', [f_end(0, (256 << 20) + 1)]),
    ('abort-payload', 'an abort frame with a payload', [frame(4, b'x')]),
    ('after-end', 'a frame after the end frame', [f_end(0, 0), f_end(0, 0)]),
    ('after-abort', 'a frame after the abort frame', [f_abort(), f_end(0, 0)]),
    ('no-end', 'the stream ends without an end frame', [ok_file, f_data(b'x')]),
    ('nothing', 'an empty stream', []),
    ('cut-inside-frame', 'the stream ends inside a frame', [f_end(0, 0)[:9]]),
]
for name, reason, parts in refusals:
    stream(name, R, reason, parts)
stream('no-persist', R, 'a record when nothing is persisted',
       [f_file('.claude/a', 0o600, 0), f_end(1, 0)],
       persist=())

# The requests on the control channel.
for name, payload, expect, reason in [
    ('restore-state', b'{"type":"restoreState"}', 'value', 'restoreState has no fields'),
    ('collect-state', b'{"type":"collectState"}', 'value', 'collectState has no fields'),
    ('restore-state-field', b'{"persist":[],"type":"restoreState"}', 'refuseMessage',
     'restoreState with a field'),
    ('collect-state-field', b'{"path":"/","type":"collectState"}', 'refuseMessage',
     'collectState with a field'),
]:
    open(f'{B}/{name}.json', 'wb').write(payload)
    bulk['control'].append(dict(name=name, file=name, expect=expect, reason=reason))

open(f'{B}/cases.json', 'w').write(json.dumps(bulk, indent=2, ensure_ascii=False) + '\n')
print(len(index['cases']), len(bulk['streams']), len(bulk['control']))
