# Writes the M2a run-message and terminal-frame fixtures into tests/fixtures/vsock/.
# Kept as the record of how the M2a fixtures were made. It ran once, from the
# repository root, against the M1 fixture set: it removes the three M1 placeholders
# and refuses to overwrite a case that exists, so it does not run a second time
# as it is. New cases are added by hand or by a new script.
import json, os, base64, struct, copy

D = 'tests/fixtures/vsock'
index = json.load(open(f'{D}/cases.json'))
assert json.dumps(index, indent=2, ensure_ascii=False) + '\n' == open(f'{D}/cases.json').read() or \
    json.dumps(index, indent=2, ensure_ascii=False) == open(f'{D}/cases.json').read()
trailing = open(f'{D}/cases.json').read().endswith('\n')

# Drop the M1 placeholders that become real messages.
drop = {'run-vm-agent-exited', 'run-vm-configure-run', 'run-vm-start-agent'}
for c in index['cases']:
    if c['name'] in drop:
        for ext in ('json', 'hex'):
            os.remove(f"{D}/{c['file']}.{ext}")
index['cases'] = [c for c in index['cases'] if c['name'] not in drop]
names = {c['name'] for c in index['cases']}

def canon(o):
    return json.dumps(o, sort_keys=True, separators=(',', ':'), ensure_ascii=False).encode()

def frame(t, payload):
    return struct.pack('>IB', len(payload), t) + payload

def add(name, channel, direction, expect, reason, framed, payload=None):
    assert name not in names, name
    names.add(name)
    if payload is not None:
        open(f'{D}/{name}.json', 'wb').write(payload)
    open(f'{D}/{name}.hex', 'w').write(framed.hex() + '\n')
    index['cases'].append(dict(name=name, file=name, channel=channel, direction=direction,
                               expect=expect, reason=reason))

def ctrl(name, direction, msg, expect, reason, raw=None):
    payload = raw if raw is not None else canon(msg)
    add(name, 'control', direction, expect, reason, frame(1, payload), payload)

H, G = 'hostToGuest', 'guestToHost'
V, R = 'value', 'refuseMessage'

# ---- agentExited
def exited(**kw):
    m = {'type': 'agentExited', 'code': 0, 'signal': 0}
    m.update(kw)
    return m
ctrl('agent-exited', G, exited(), V, 'the agent exited with code 0 and no signal')
ctrl('agent-exited-signal', G, exited(signal=9), V, 'the agent was killed by signal 9; code is 0')
ctrl('agent-exited-max', G, exited(code=255, signal=64), V, 'the largest code (255) and signal (64)')
m = exited(); del m['signal']
ctrl('agent-exited-missing-field', G, m, R, 'agentExited without signal')
ctrl('agent-exited-unknown-field', G, exited(extra=1), R, 'agentExited with an unknown field')
ctrl('agent-exited-code-256', G, exited(code=256), R, 'code above 255')
ctrl('agent-exited-code-negative', G, exited(code=-1), R, 'a negative code')
ctrl('agent-exited-signal-65', G, exited(signal=65), R, 'signal above 64')
ctrl('agent-exited-code-string', G, exited(code='0'), R, 'code is a string')
ctrl('agent-exited-from-host', H, exited(), R, 'agentExited sent by the host')

# ---- configureRun
base = {
    'type': 'configureRun', 'runId': 'run_01JD6Z8K2Q3W4E5R6T7Y8V9X0P',
    'filesystemMode': 'isolated', 'shareTag': 'share',
    'mountPath': '/Users/dev/projects/demo', 'workspaceSubpath': 'workspace',
    'guestUser': {'name': 'agent', 'uid': 1000, 'gid': 1000, 'home': '/home/agent'},
    'workingFolder': '/Users/dev/projects/demo/packages/app',
    'environment': {'LANG': 'en_US.UTF-8', 'TERM': 'xterm-256color'},
    'argv': ['claude', '--version'], 'caCertificate': '',
    'vmLocalFolders': ['node_modules', 'packages/app/node_modules'],
    'homeFiles': [
        {'path': '.claude.json', 'mode': '0600', 'data': base64.b64encode(b'{"theme":"dark"}\n').decode()},
        {'path': '.config/aviary/empty', 'mode': '0644', 'data': ''},
    ],
}
def cr(**kw):
    m = copy.deepcopy(base)
    for k, v in kw.items():
        if k == 'user':
            m['guestUser'].update(v)
        else:
            m[k] = v
    return m
def without(m, k):
    m = copy.deepcopy(m); del m[k]; return m

ctrl('configure-run', H, base, V, 'every field: two variables, three arguments, two VM-local folders, two home files')
ctrl('configure-run-minimal', H, cr(workingFolder='/Users/dev/projects/demo', environment={},
     argv=['/bin/bash'], vmLocalFolders=[], homeFiles=[]), V,
     'no variables, one argument, no folders, no files; working folder equals the mount path')
ctrl('configure-run-empty-later-argument', H, cr(argv=['sh', '-c', '']), V, 'an empty argument after the first is allowed')
ctrl('configure-run-with-ca', H, cr(caCertificate='-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n'), V, 'a CA certificate with line breaks')
ctrl('configure-run-from-guest', G, base, R, 'configureRun sent by the guest')
ctrl('configure-run-missing-field', H, without(base, 'argv'), R, 'configureRun without argv')
for k in ['runId','filesystemMode','shareTag','mountPath','workspaceSubpath','guestUser','workingFolder','environment','caCertificate','vmLocalFolders','homeFiles']:
    ctrl(f'configure-run-missing-{k}', H, without(base, k), R, f'configureRun without {k}')
ctrl('configure-run-unknown-field', H, cr(extra='x'), R, 'configureRun with an unknown field')
ctrl('configure-run-unknown-field-case', H, cr(RunId='x'), R, 'a field name in the wrong case (and runId present)')
ctrl('configure-run-duplicate-key', H, None, R, 'a duplicate member name',
     raw=canon(base)[:-1] + b',"runId":"run_other"}')
ctrl('configure-run-run-id-empty', H, cr(runId=''), R, 'empty runId')
ctrl('configure-run-run-id-space', H, cr(runId='run 1'), R, 'runId with a space')
ctrl('configure-run-run-id-long', H, cr(runId='r' * 129), R, 'runId of 129 bytes, one over the limit')
ctrl('configure-run-mode-direct', H, cr(filesystemMode='direct'), R, 'only isolated exists in v1')
ctrl('configure-run-mode-number', H, cr(filesystemMode=1), R, 'filesystemMode is a number')
ctrl('configure-run-share-tag', H, cr(shareTag='other'), R, 'shareTag must be share')
ctrl('configure-run-workspace-subpath', H, cr(workspaceSubpath='..'), R, 'workspaceSubpath must be workspace')
ctrl('configure-run-workspace-subpath-root', H, cr(workspaceSubpath=''), R, 'an empty workspaceSubpath')
# paths
for tag, bad, why in [
    ('relative', 'Users/dev/demo', 'mountPath is not absolute'),
    ('root', '/', 'the root as mountPath'),
    ('dotdot', '/Users/dev/../demo', 'a .. component in mountPath'),
    ('dot', '/Users/./dev', 'a . component in mountPath'),
    ('trailing-slash', '/Users/dev/demo/', 'a trailing slash in mountPath'),
    ('double-slash', '/Users//dev', 'an empty component in mountPath'),
    ('nul', '/Users/dev\u0000/demo', 'a NUL in mountPath'),
    ('newline', '/Users/dev\n/demo', 'a line break in mountPath'),
    ('empty', '', 'an empty mountPath'),
    ('long', '/' + 'a' * 4096, 'mountPath of 4097 bytes, one over the limit'),
]:
    wf = bad if tag in ('nul', 'newline', 'long', 'relative') else '/Users/dev/projects/demo'
    ctrl(f'configure-run-mount-path-{tag}', H, cr(mountPath=bad, workingFolder=wf if tag != 'dotdot' else '/Users/demo'), R, why)
ctrl('configure-run-mount-path-max', H, cr(mountPath='/' + 'a' * 4095, workingFolder='/' + 'a' * 4095, argv=['x'], environment={}, vmLocalFolders=[], homeFiles=[]), V, 'mountPath of 4096 bytes, the limit')
for tag, bad, why in [
    ('outside', '/Users/dev/other', 'workingFolder outside the mount path'),
    ('sibling-prefix', '/Users/dev/projects/demonstration', 'workingFolder shares a name prefix with the mount path but is not below it'),
    ('parent', '/Users/dev/projects', 'workingFolder above the mount path'),
    ('dotdot', '/Users/dev/projects/demo/../other', 'workingFolder escapes the mount path with ..'),
    ('relative', 'packages/app', 'workingFolder is not absolute'),
    ('nul', '/Users/dev/projects/demo/a\u0000b', 'a NUL in workingFolder'),
    ('empty', '', 'an empty workingFolder'),
]:
    ctrl(f'configure-run-working-folder-{tag}', H, cr(workingFolder=bad), R, why)
# guest user
for tag, kw, why in [
    ('name-root-uid', dict(name='root', uid=0, gid=0), 'root is not a run user in v1'),
    ('uid-0', dict(uid=0), 'uid 0'),
    ('gid-0', dict(gid=0), 'gid 0'),
    ('uid-65535', dict(uid=65535), 'uid 65535, above the limit'),
    ('uid-negative', dict(uid=-1), 'a negative uid'),
    ('uid-string', dict(uid='1000'), 'uid is a string'),
    ('name-upper', dict(name='Agent'), 'an upper case user name'),
    ('name-empty', dict(name=''), 'an empty user name'),
    ('name-digit-first', dict(name='1agent'), 'a user name that starts with a digit'),
    ('name-colon', dict(name='a:b'), 'a user name with a colon'),
    ('name-long', dict(name='a' * 33), 'a user name of 33 bytes, one over the limit'),
    ('home-relative', dict(home='home/agent'), 'a relative home'),
    ('home-root', dict(home='/'), 'the root as home'),
    ('home-dotdot', dict(home='/home/../root'), 'a .. component in home'),
]:
    ctrl(f'configure-run-user-{tag}', H, cr(user=kw), R, why)
ctrl('configure-run-user-max-ids', H, cr(user=dict(uid=65534, gid=65534)), V, 'uid and gid 65534, the largest')
u = copy.deepcopy(base['guestUser']); del u['gid']
ctrl('configure-run-user-missing-field', H, cr(guestUser=u), R, 'guestUser without gid')
u = copy.deepcopy(base['guestUser']); u['shell'] = '/bin/sh'
ctrl('configure-run-user-unknown-field', H, cr(guestUser=u), R, 'guestUser with an unknown field')
ctrl('configure-run-user-not-object', H, cr(guestUser='agent'), R, 'guestUser is a string')
# environment
ctrl('configure-run-env-name-dash', H, cr(environment={'A-B': '1'}), R, 'a variable name with a dash')
ctrl('configure-run-env-name-digit-first', H, cr(environment={'1A': '1'}), R, 'a variable name that starts with a digit')
ctrl('configure-run-env-name-empty', H, cr(environment={'': '1'}), R, 'an empty variable name')
ctrl('configure-run-env-name-long', H, cr(environment={'A' * 129: '1'}), R, 'a variable name of 129 bytes')
ctrl('configure-run-env-value-long', H, cr(environment={'A': 'x' * 2049}), R, 'a variable value of 2049 bytes')
ctrl('configure-run-env-value-max', H, cr(environment={'A': 'x' * 2048}), V, 'a variable value of 2048 bytes, the limit')
ctrl('configure-run-env-value-newline', H, cr(environment={'A': 'a\nb'}), R, 'a line break in a variable value')
ctrl('configure-run-env-value-nul', H, cr(environment={'A': 'a\u0000b'}), R, 'a NUL in a variable value')
ctrl('configure-run-env-value-number', H, cr(environment={'A': 1}), R, 'a variable value that is a number')
ctrl('configure-run-env-65-entries', H, cr(environment={f'V{i}': '1' for i in range(65)}), R, '65 variables, one over the limit')
ctrl('configure-run-env-64-entries', H, cr(environment={f'V{i}': '1' for i in range(64)}), V, '64 variables, the limit')
ctrl('configure-run-env-not-object', H, cr(environment=['A=1']), R, 'environment is a list')
# argv
ctrl('configure-run-argv-empty', H, cr(argv=[]), R, 'argv with no entry')
ctrl('configure-run-argv-first-empty', H, cr(argv=['']), R, 'an empty program')
ctrl('configure-run-argv-65-entries', H, cr(argv=['a'] * 65), R, '65 arguments, one over the limit')
ctrl('configure-run-argv-64-entries', H, cr(argv=['a'] * 64), V, '64 arguments, the limit')
ctrl('configure-run-argv-long', H, cr(argv=['a' * 1025]), R, 'an argument of 1025 bytes')
ctrl('configure-run-argv-max', H, cr(argv=['a' * 1024]), V, 'an argument of 1024 bytes, the limit')
ctrl('configure-run-argv-nul', H, cr(argv=['a\u0000b']), R, 'a NUL in an argument')
ctrl('configure-run-argv-newline', H, cr(argv=['claude', 'a\nb']), R, 'a line break in an argument')
ctrl('configure-run-argv-number', H, cr(argv=['claude', 1]), R, 'an argument that is a number')
ctrl('configure-run-argv-string', H, cr(argv='claude'), R, 'argv is a string')
# CA
ctrl('configure-run-ca-long', H, cr(caCertificate='a' * 16385), R, 'a CA of 16385 bytes, one over the limit')
ctrl('configure-run-ca-nul', H, cr(caCertificate='a\u0000b'), R, 'a NUL in the CA')
# vmLocalFolders
for tag, folders, why, ok in [
    ('absolute', ['/node_modules'], 'an absolute VM-local folder', False),
    ('dotdot', ['a/../b'], 'a .. component in a VM-local folder', False),
    ('dot', ['./a'], 'a . component in a VM-local folder', False),
    ('trailing-slash', ['a/'], 'a trailing slash in a VM-local folder', False),
    ('empty-entry', [''], 'an empty VM-local folder', False),
    ('duplicate', ['a', 'a'], 'the same VM-local folder twice', False),
    ('nul', ['a\u0000b'], 'a NUL in a VM-local folder', False),
    ('long', ['a' * 513], 'a VM-local folder of 513 bytes', False),
    ('max-length', ['a' * 512], 'a VM-local folder of 512 bytes, the limit', True),
    ('65-entries', [f'd{i}' for i in range(65)], '65 VM-local folders, one over the limit', False),
    ('64-entries', [f'd{i}' for i in range(64)], '64 VM-local folders, the limit', True),
    ('number', [1], 'a VM-local folder that is a number', False),
]:
    ctrl(f'configure-run-local-folders-{tag}', H, cr(vmLocalFolders=folders), V if ok else R, why)
# homeFiles
def hf(path='a', mode='0600', data=''):
    return {'path': path, 'mode': mode, 'data': data}
for tag, files, why, ok in [
    ('absolute-path', [hf(path='/etc/passwd')], 'an absolute home file path', False),
    ('dotdot-path', [hf(path='../.ssh/authorized_keys')], 'a .. component in a home file path', False),
    ('empty-path', [hf(path='')], 'an empty home file path', False),
    ('duplicate-path', [hf(), hf()], 'the same home file twice', False),
    ('long-path', [hf(path='a' * 513)], 'a home file path of 513 bytes', False),
    ('mode-setuid', [hf(mode='4755')], 'a mode with the setuid bit', False),
    ('mode-sticky', [hf(mode='1777')], 'a mode with the sticky bit', False),
    ('mode-three-digits', [hf(mode='600')], 'a mode of three digits', False),
    ('mode-five-digits', [hf(mode='00600')], 'a mode of five digits', False),
    ('mode-not-octal', [hf(mode='0800')], 'a mode with a digit 8', False),
    ('mode-number', [hf(mode=420)], 'a mode that is a number', False),
    ('data-not-base64', [hf(data='not base64!')], 'data that is not base64', False),
    ('data-no-padding', [hf(data='QQ')], 'base64 without its padding', False),
    ('data-non-canonical', [hf(data='QR==')], 'base64 with a non-zero trailing bit (not the canonical form)', False),
    ('data-newline', [hf(data='QUJD\n')], 'base64 with a line break', False),
    ('data-url-alphabet', [hf(data='_-8=')], 'base64 of the URL alphabet', False),
    ('data-number', [hf(data=1)], 'data that is a number', False),
    ('17-files', [hf(path=f'f{i}') for i in range(17)], '17 home files, one over the limit', False),
    ('16-files', [hf(path=f'f{i}') for i in range(16)], '16 home files, the limit', True),
    ('missing-field', [{'path': 'a', 'mode': '0600'}], 'a home file without data', False),
    ('unknown-field', [dict(hf(), owner='root')], 'a home file with an unknown field', False),
    ('not-object', ['a'], 'a home file that is a string', False),
]:
    ctrl(f'configure-run-home-files-{tag}', H, cr(homeFiles=files), V if ok else R, why)
ctrl('configure-run-home-files-65536-bytes', H, cr(homeFiles=[hf(data=base64.b64encode(b'z' * 65536).decode())]), V, 'one home file of 64 KiB')
# 256 KiB total is checked by the Swift and Go unit tests; a fixture would be 700 KB.

# ---- startAgent
sa = {'type': 'startAgent', 'columns': 80, 'rows': 24, 'term': 'xterm-256color',
      'stdin': 'tty', 'stdout': 'tty', 'stderr': 'tty'}
def st(**kw):
    m = dict(sa); m.update(kw); return m
ctrl('start-agent', H, sa, V, 'a terminal on all three streams, 80 by 24')
ctrl('start-agent-pipes', H, st(stdin='pipe', stdout='pipe', stderr='pipe'), V, 'pipe mode: no stream is a terminal (B1)')
ctrl('start-agent-mixed', H, st(stdin='tty', stdout='pipe', stderr='tty'), V, 'stdout is a pipe, the others terminals')
ctrl('start-agent-max', H, st(columns=65535, rows=65535, term='x' * 64), V, 'the largest size and a TERM of 64 bytes')
ctrl('start-agent-min', H, st(columns=1, rows=1, term='a'), V, 'the smallest size')
ctrl('start-agent-from-guest', G, sa, R, 'startAgent sent by the guest')
ctrl('start-agent-columns-0', H, st(columns=0), R, 'zero columns')
ctrl('start-agent-columns-65536', H, st(columns=65536), R, 'columns above 16 bits')
ctrl('start-agent-rows-0', H, st(rows=0), R, 'zero rows')
ctrl('start-agent-rows-65536', H, st(rows=65536), R, 'rows above 16 bits')
ctrl('start-agent-rows-negative', H, st(rows=-1), R, 'negative rows')
ctrl('start-agent-columns-string', H, st(columns='80'), R, 'columns is a string')
ctrl('start-agent-term-empty', H, st(term=''), R, 'an empty TERM')
ctrl('start-agent-term-space', H, st(term='xterm 256'), R, 'a TERM with a space')
ctrl('start-agent-term-long', H, st(term='x' * 65), R, 'a TERM of 65 bytes, one over the limit')
ctrl('start-agent-stream-unknown', H, st(stdin='terminal'), R, 'a stream that is neither tty nor pipe')
ctrl('start-agent-stream-upper', H, st(stdout='TTY'), R, 'TTY in upper case')
ctrl('start-agent-stream-bool', H, st(stderr=True), R, 'a stream that is a boolean')
ctrl('start-agent-missing-stderr', H, without(sa, 'stderr'), R, 'startAgent without stderr')
ctrl('start-agent-missing-term', H, without(sa, 'term'), R, 'startAgent without term')
ctrl('start-agent-unknown-field', H, st(env={}), R, 'startAgent with an unknown field')

# ---- signal
for n in ['TERM', 'INT', 'HUP', 'QUIT', 'KILL']:
    ctrl(f'signal-{n.lower()}', H, {'type': 'signal', 'name': n}, V, f'signal {n}')
ctrl('signal-from-guest', G, {'type': 'signal', 'name': 'TERM'}, R, 'signal sent by the guest')
ctrl('signal-unknown-name', H, {'type': 'signal', 'name': 'USR1'}, R, 'a signal name not in the list')
ctrl('signal-lower-case', H, {'type': 'signal', 'name': 'term'}, R, 'a signal name in lower case')
ctrl('signal-with-prefix', H, {'type': 'signal', 'name': 'SIGTERM'}, R, 'a signal name with the SIG prefix')
ctrl('signal-number', H, {'type': 'signal', 'name': 15}, R, 'the signal as a number')
ctrl('signal-empty-name', H, {'type': 'signal', 'name': ''}, R, 'an empty signal name')
ctrl('signal-missing-name', H, {'type': 'signal'}, R, 'signal without a name')
ctrl('signal-unknown-field', H, {'type': 'signal', 'name': 'TERM', 'pid': 1}, R, 'signal with an unknown field')

# ---- terminal frames. channel "terminal"; hostToGuest means towards the guest.
# value: the frame decodes in that direction. refuseFrame: the frame layer refuses it (type,
# length field, cut short). refuseMessage: the frame layer accepts it and the typed decode refuses.
def term(name, direction, expect, reason, t, payload):
    add(name, 'terminal', direction, expect, reason, frame(t, payload))
def termraw(name, direction, reason, raw):
    add(name, 'terminal', direction, 'refuseFrame', reason, raw)
u16 = lambda a, b: struct.pack('>HH', a, b)
u32 = lambda a, b: struct.pack('>II', a, b)
term('terminal-data-to-guest', H, V, 'data 68 65 6c 6c 6f 0d 0a ("hello\\r\\n") to the guest', 1, b'hello\r\n')
term('terminal-data-from-guest', G, V, 'data "$ " from the guest', 1, b'$ ')
term('terminal-data-empty', H, V, 'data with no bytes', 1, b'')
term('terminal-data-binary', G, V, 'data holding every byte value 0x00 to 0xff', 1, bytes(range(256)))
term('terminal-data-max', H, V, 'data of 65536 bytes, the limit; every byte 0x61', 1, b'a' * 65536)
termraw('terminal-data-oversize', H, 'data length field 65537, header only: refused at the header', struct.pack('>IB', 65537, 1))
termraw('terminal-data-length-max', G, 'the largest length field 0xffffffff on a data frame', struct.pack('>IB', 0xFFFFFFFF, 1))
term('terminal-resize', H, V, 'resize rows=24 columns=80 (payload 00 18 00 50)', 2, u16(24, 80))
term('terminal-resize-max', H, V, 'resize rows=65535 columns=65535', 2, u16(65535, 65535))
term('terminal-resize-min', H, V, 'resize rows=1 columns=1', 2, u16(1, 1))
term('terminal-resize-short', H, R, 'resize payload of 3 bytes', 2, b'\x00\x18\x00')
term('terminal-resize-long', H, R, 'resize payload of 5 bytes', 2, b'\x00\x18\x00\x50\x00')
term('terminal-resize-empty', H, R, 'resize payload of 0 bytes', 2, b'')
term('terminal-resize-rows-0', H, R, 'resize with 0 rows', 2, u16(0, 80))
term('terminal-resize-columns-0', H, R, 'resize with 0 columns', 2, u16(24, 0))
term('terminal-resize-from-guest', G, R, 'a resize frame sent by the guest', 2, u16(24, 80))
for n, num in [('hup', 1), ('int', 2), ('quit', 3), ('term', 15)]:
    term(f'terminal-signal-{n}', H, V, f'signal frame, Linux signal number {num} (SIG{n.upper()})', 3, bytes([num]))
term('terminal-signal-kill', H, R, 'signal 9 (KILL) is sent on the control channel only', 3, bytes([9]))
term('terminal-signal-0', H, R, 'signal number 0', 3, bytes([0]))
term('terminal-signal-4', H, R, 'signal number 4, not in the list', 3, bytes([4]))
term('terminal-signal-255', H, R, 'signal number 255', 3, bytes([255]))
term('terminal-signal-empty', H, R, 'signal payload of 0 bytes', 3, b'')
term('terminal-signal-long', H, R, 'signal payload of 2 bytes', 3, bytes([15, 0]))
term('terminal-signal-from-guest', G, R, 'a signal frame sent by the guest', 3, bytes([15]))
term('terminal-exit', G, V, 'exit code=0 signal=0 (payload 8 bytes)', 4, u32(0, 0))
term('terminal-exit-code', G, V, 'exit code=3 signal=0', 4, u32(3, 0))
term('terminal-exit-signal', G, V, 'exit code=0 signal=9', 4, u32(0, 9))
term('terminal-exit-max', G, V, 'exit code=255 signal=64', 4, u32(255, 64))
term('terminal-exit-code-256', G, R, 'exit with code 256', 4, u32(256, 0))
term('terminal-exit-code-32bit', G, R, 'exit with code 0xffffffff', 4, u32(0xFFFFFFFF, 0))
term('terminal-exit-signal-65', G, R, 'exit with signal 65', 4, u32(0, 65))
term('terminal-exit-signal-32bit', G, R, 'exit with signal 0xffffffff', 4, u32(0, 0xFFFFFFFF))
term('terminal-exit-short', G, R, 'exit payload of 7 bytes', 4, u32(0, 0)[:7])
term('terminal-exit-long', G, R, 'exit payload of 9 bytes', 4, u32(0, 0) + b'\x00')
term('terminal-exit-empty', G, R, 'exit payload of 0 bytes', 4, b'')
term('terminal-exit-to-guest', H, R, 'an exit frame sent towards the guest', 4, u32(0, 0))
term('terminal-end-of-input', H, V, 'end of input, empty payload', 5, b'')
term('terminal-end-of-input-payload', H, R, 'end of input with 1 byte', 5, b'\x00')
term('terminal-end-of-input-from-guest', G, R, 'an end of input frame sent by the guest', 5, b'')
term('terminal-stderr', G, V, 'stderr "oops\\n" from the guest', 6, b'oops\n')
term('terminal-stderr-empty', G, V, 'stderr with no bytes', 6, b'')
term('terminal-stderr-max', G, V, 'stderr of 65536 bytes, the limit; every byte 0x62', 6, b'b' * 65536)
termraw('terminal-stderr-oversize', G, 'stderr length field 65537, header only', struct.pack('>IB', 65537, 6))
term('terminal-stderr-to-guest', H, R, 'a stderr frame sent towards the guest', 6, b'x')
for t in (0x00, 0x07, 0x7F, 0xFF):
    termraw(f'terminal-type-{t:02x}', H, f'frame type 0x{t:02x}, not one of 0x01 to 0x06', struct.pack('>IB', 1, t) + b'x')
termraw('terminal-type-08', H, 'frame type 0x08, not one of 0x01 to 0x06', struct.pack('>IB', 1, 8) + b'x')
termraw('terminal-short-header', G, 'the stream ends in the header (3 bytes)', b'\x00\x00\x00')
termraw('terminal-short-payload', G, 'the stream ends in the payload: length 4, 2 bytes follow', struct.pack('>IB', 4, 1) + b'ab')

out = json.dumps(index, indent=2, ensure_ascii=False) + ('\n' if trailing else '')
open(f'{D}/cases.json', 'w').write(out)
print(len(index['cases']), 'cases')
