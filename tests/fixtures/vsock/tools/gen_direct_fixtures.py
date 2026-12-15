# Writes the fixtures of guest protocol 11 (shared folder plan, task W1) into
# tests/fixtures/vsock/: `filesystemMode` `direct` and `protectedPaths` in `configureRun`. The
# case `configure-run-mode-direct` stays a refusal: it has VM-local folders, which a direct run
# may not have. Kept as the
# record of how they were made. It ran once, from the repository root, with `python3 -I`. The
# byte limit of one entry past a fixture's size is a test in Swift and Go.
#
# It refuses to run a second time: `configure-run-protected-paths` then exists.
import json, struct

D = 'tests/fixtures/vsock'
index = json.load(open(f'{D}/cases.json'))
trailing = open(f'{D}/cases.json').read().endswith('\n')
names = {c['name'] for c in index['cases']}
assert 'configure-run-protected-paths' not in names


def canon(o):
    return json.dumps(o, sort_keys=True, separators=(',', ':'), ensure_ascii=False).encode()


def frame(t, payload):
    return struct.pack('>IB', len(payload), t) + payload


H = 'hostToGuest'
V, R = 'value', 'refuseMessage'


def ctrl(name, direction, msg, expect, reason):
    assert name not in names, name
    names.add(name)
    payload = canon(msg)
    open(f'{D}/{name}.json', 'wb').write(payload)
    open(f'{D}/{name}.hex', 'w').write(frame(1, payload).hex() + '\n')
    index['cases'].append(dict(name=name, file=name, channel='control', direction=direction,
                               expect=expect, reason=reason))


BASE = json.load(open(f'{D}/configure-run.json'))


def run(paths=None, mode='direct'):
    m = dict(BASE)
    m['filesystemMode'] = mode
    if mode == 'direct':
        m['vmLocalFolders'] = []
    if paths is not None:
        m['protectedPaths'] = paths
    return m


# The old refusal stays one from protocol 11 on, for another reason; its payload does not change.
for case in index['cases']:
    if case['name'] == 'configure-run-mode-direct':
        assert case['expect'] == R
        case['reason'] = 'a direct run with VM-local folders'

ctrl('configure-run-direct', H, run(), V, 'Direct mount without protected paths, protocol 11')

ctrl('configure-run-protected-paths', H, run(['.git/hooks', '.claude', '.envrc']), V,
     'Direct mount with three protected paths, protocol 11')
ctrl('configure-run-protected-paths-max', H,
     run([f'p{i:02d}' for i in range(63)] + ['q' * 255]), V,
     '64 protected paths, one of 255 bytes')
ctrl('configure-run-mode-other', H, run(mode='shared'), R, 'an unknown filesystem mode')
ctrl('configure-run-protected-paths-isolated', H, run(['.envrc'], mode='isolated'), R,
     'protectedPaths on an isolated run')
ctrl('configure-run-protected-paths-empty', H, run([]), R, 'protectedPaths present but empty')
ctrl('configure-run-protected-paths-too-many', H, run([f'p{i:02d}' for i in range(65)]), R,
     '65 protected paths, one over the limit')
ctrl('configure-run-protected-paths-long', H, run(['q' * 256]), R,
     'a protected path of 256 bytes, one over the limit')
ctrl('configure-run-protected-paths-absolute', H, run(['/etc']), R, 'an absolute path')
ctrl('configure-run-protected-paths-dot', H, run(['.']), R, 'the path .')
ctrl('configure-run-protected-paths-dotdot', H, run(['..']), R, 'the path ..')
ctrl('configure-run-protected-paths-inner-dotdot', H, run(['.git/../../etc']), R,
     'a .. component inside')
ctrl('configure-run-protected-paths-empty-entry', H, run(['']), R, 'an empty path')
ctrl('configure-run-protected-paths-trailing-slash', H, run(['.git/hooks/']), R,
     'a trailing slash')
ctrl('configure-run-protected-paths-double-slash', H, run(['.git//hooks']), R,
     'an empty component')
ctrl('configure-run-protected-paths-nul', H, run(['.env\u0000rc']), R, 'a NUL')
ctrl('configure-run-protected-paths-newline', H, run(['.env\nrc']), R, 'a line feed')
ctrl('configure-run-protected-paths-c1', H, run(['.env\u0085rc']), R, 'a C1 control')
ctrl('configure-run-protected-paths-twice', H, run(['.envrc', '.claude', '.envrc']), R,
     'a path twice')
ctrl('configure-run-protected-paths-number', H, run([1]), R, 'an entry that is a number')
ctrl('configure-run-protected-paths-not-array', H, run('.envrc'), R, 'a string, not a list')

out = json.dumps(index, indent=2, ensure_ascii=False) + ('\n' if trailing else '')
open(f'{D}/cases.json', 'w').write(out)
print(len(index['cases']), 'cases')
