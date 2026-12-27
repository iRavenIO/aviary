# Writes the fixtures of guest protocol 6 into
# tests/fixtures/vsock/: `systemFiles` and `contextFiles` in `configureRun`, and the messages
# `contextList`, `contextRead`, `contextListed` and `contextData`. Kept as the record of how
# they were made. It ran once, from the repository root, with `python3 -I`. The refusals a
# fixture would make too large (the byte limits) are tests in Swift and Go.
#
# It refuses to run a second time: `configure-run-context` then exists.
import base64, json, struct

D = 'tests/fixtures/vsock'
index = json.load(open(f'{D}/cases.json'))
trailing = open(f'{D}/cases.json').read().endswith('\n')
names = {c['name'] for c in index['cases']}
assert 'configure-run-context' not in names


def canon(o):
    return json.dumps(o, sort_keys=True, separators=(',', ':'), ensure_ascii=False).encode()


def frame(t, payload):
    return struct.pack('>IB', len(payload), t) + payload


H, G = 'hostToGuest', 'guestToHost'
V, R = 'value', 'refuseMessage'


def ctrl(name, direction, msg, expect, reason):
    assert name not in names, name
    names.add(name)
    payload = canon(msg)
    open(f'{D}/{name}.json', 'wb').write(payload)
    open(f'{D}/{name}.hex', 'w').write(frame(1, payload).hex() + '\n')
    index['cases'].append(dict(name=name, file=name, channel='control', direction=direction,
                               expect=expect, reason=reason))


def b64(data):
    return base64.b64encode(data).decode()


BASE = json.load(open(f'{D}/configure-run.json'))
SETTINGS = '/etc/claude-code/managed-settings.d/50-aviary-run.json'


def sfile(path=SETTINGS, mode='0644', data=b'{}\n'):
    return {'path': path, 'mode': mode, 'data': b64(data)}


def cfile(id='claude-md', base='workspace', path='CLAUDE.md', folder=False):
    return {'id': id, 'base': base, 'path': path, 'folder': folder}


def run(system=None, context=None):
    m = dict(BASE)
    if system is not None:
        m['systemFiles'] = system
    if context is not None:
        m['contextFiles'] = context
    return m


def without(m, k):
    m = dict(m)
    del m[k]
    return m


# configureRun with both new fields.
ctrl('configure-run-context', H,
     run([sfile()], [cfile(), cfile(id='memory', base='home', path='.claude/projects',
                                    folder=True)]),
     V, 'systemFiles and contextFiles, protocol 6')
ctrl('configure-run-system-files-max', H,
     run([sfile(path=f'/etc/a{i}', mode='0600', data=b'x') for i in range(3)]
         + [sfile(path='/etc/' + 'b' * 251)]), V,
     'four system files, a path of 256 bytes, both modes')
ctrl('configure-run-context-files-max', H,
     run(context=[cfile(id=f'e{i:02d}', path=f'f{i}') for i in range(15)]
         + [cfile(id='z' * 32, base='home', path='p' * 512, folder=True)]), V,
     'sixteen context entries, an id of 32 bytes and a path of 512 bytes')

# systemFiles refused.
for name, path, why in [
        ('not-etc', '/usr/local/etc/x', 'a system file outside /etc/'),
        ('etc-itself', '/etc', 'the system file /etc itself'),
        ('etc-prefix', '/etcx/a', 'a system file below /etcx, not /etc/'),
        ('dotdot', '/etc/../root/x', 'a system file path with ..'),
        ('dot', '/etc/./x', 'a system file path with .'),
        ('empty-part', '/etc//x', 'a system file path with an empty part'),
        ('trailing-slash', '/etc/x/', 'a system file path with a trailing slash'),
        ('relative', 'etc/x', 'a relative system file path'),
        ('nul', '/etc/x\u0000', 'a system file path with U+0000'),
        ('control', '/etc/x\u001b', 'a system file path with an escape character'),
        ('path-long', '/etc/' + 'a' * 252, 'a system file path of 257 bytes'),
        ('path-empty', '', 'an empty system file path')]:
    ctrl(f'configure-run-system-file-{name}', H, run([sfile(path=path)]), R, why)
for mode in ['0755', '0666', '4644', '0640', '644', '00644', 'rw-r']:
    ctrl(f'configure-run-system-file-mode-{mode}', H, run([sfile(mode=mode)]), R,
         f'a system file of mode {mode}')
ctrl('configure-run-system-file-twice', H, run([sfile(), sfile(data=b'x')]), R,
     'one system file path twice')
# Protocol 16 raised the limit to 16: the fixture was remade with 17.
ctrl('configure-run-system-files-too-many', H,
     run([sfile(path=f'/etc/a{i}') for i in range(17)]), R,
     'seventeen system files (protocol 16)')
ctrl('configure-run-system-files-empty', H, run([]), R, 'systemFiles present but empty')
ctrl('configure-run-system-files-object', H, run(sfile()), R, 'systemFiles is an object')
ctrl('configure-run-system-file-unknown-field', H, run([dict(sfile(), owner='root')]), R,
     'a system file with an unknown field')
ctrl('configure-run-system-file-missing-mode', H, run([without(sfile(), 'mode')]), R,
     'a system file without a mode')
ctrl('configure-run-system-file-data-not-base64', H, run([{**sfile(), 'data': 'e30'}]), R,
     'system file data that is not canonical base64')

# contextFiles refused.
for name, kw, why in [
        ('id-upper', dict(id='Claude'), 'an id with a capital letter'),
        ('id-underscore', dict(id='a_b'), 'an id with _'),
        ('id-dot', dict(id='a.b'), 'an id with .'),
        ('id-slash', dict(id='../x'), 'an id with a slash'),
        ('id-empty', dict(id=''), 'an empty id'),
        ('id-long', dict(id='a' * 33), 'an id of 33 bytes'),
        ('id-number', dict(id=1), 'the id as a number'),
        ('base-other', dict(base='root'), 'a base that is neither home nor workspace'),
        ('path-absolute', dict(path='/etc/passwd'), 'an absolute path'),
        ('path-dotdot', dict(path='../secret'), 'a path with ..'),
        ('path-inner-dotdot', dict(path='a/../../b'), 'a path with .. inside'),
        ('path-dot', dict(path='./a'), 'a path with .'),
        ('path-trailing-slash', dict(path='docs/'), 'a path with a trailing slash'),
        ('path-empty', dict(path=''), 'an empty path'),
        ('path-nul', dict(path='a\u0000'), 'a path with U+0000'),
        ('path-long', dict(path='p' * 513), 'a path of 513 bytes'),
        ('folder-string', dict(folder='true'), 'folder is a string'),
        ('folder-number', dict(folder=1), 'folder is a number')]:
    ctrl(f'configure-run-context-file-{name}', H, run(context=[cfile(**kw)]), R, why)
ctrl('configure-run-context-file-id-twice', H,
     run(context=[cfile(), cfile(path='other.md')]), R, 'one id twice')
ctrl('configure-run-context-files-too-many', H,
     run(context=[cfile(id=f'e{i:02d}') for i in range(17)]), R, 'seventeen context entries')
ctrl('configure-run-context-files-empty', H, run(context=[]), R,
     'contextFiles present but empty')
ctrl('configure-run-context-file-unknown-field', H,
     run(context=[dict(cfile(), uid=0)]), R, 'a context entry with an unknown field')
ctrl('configure-run-context-file-missing-folder', H,
     run(context=[without(cfile(), 'folder')]), R, 'a context entry without folder')


# contextList and contextRead.
def clist(**kw):
    m = {'type': 'contextList', 'request': 1, 'entry': 'claude-md'}
    m.update(kw)
    return m


def cread(**kw):
    m = {'type': 'contextRead', 'request': 2, 'entry': 'memory', 'index': 0}
    m.update(kw)
    return m


ctrl('context-list', H, clist(), V, 'list entry claude-md')
ctrl('context-list-max', H, clist(request=9007199254740991, entry='a' * 32), V,
     'the largest request and an entry of 32 bytes')
ctrl('context-list-request-zero', H, clist(request=0), V, 'request 0')
ctrl('context-list-request-negative', H, clist(request=-1), R, 'a negative request')
ctrl('context-list-request-string', H, clist(request='1'), R, 'request is a string')
ctrl('context-list-entry-empty', H, clist(entry=''), R, 'an empty entry')
ctrl('context-list-entry-long', H, clist(entry='a' * 33), R, 'an entry of 33 bytes')
ctrl('context-list-entry-path', H, clist(entry='../etc'), R, 'an entry that is a path')
ctrl('context-list-entry-upper', H, clist(entry='Memory'), R, 'an entry with a capital')
ctrl('context-list-path-field', H, clist(path='/etc/shadow'), R,
     'a path from the client is an unknown field')
ctrl('context-list-missing-entry', H, without(clist(), 'entry'), R, 'no entry')
ctrl('context-list-from-guest', G, clist(), R, 'contextList sent by the guest')
ctrl('context-read', H, cread(), V, 'read file 0 of entry memory')
ctrl('context-read-index-max', H, cread(index=63), V, 'index 63, the limit')
ctrl('context-read-index-over', H, cread(index=64), R, 'index 64')
ctrl('context-read-index-negative', H, cread(index=-1), R, 'a negative index')
ctrl('context-read-entry-bad', H, cread(entry='a/b'), R, 'an entry with a slash')
ctrl('context-read-missing-index', H, without(cread(), 'index'), R, 'no index')
ctrl('context-read-unknown-field', H, cread(name='x'), R, 'a name from the client')
ctrl('context-read-from-guest', G, cread(), R, 'contextRead sent by the guest')


# contextListed.
def listed(**kw):
    m = {'type': 'contextListed', 'request': 1, 'status': 'ok',
         'files': [{'name': 'a.md', 'size': 10}, {'name': 'sub/b.md', 'size': 0}]}
    m.update(kw)
    return m


def lfile(name='a.md', size=1):
    return {'name': name, 'size': size}


ctrl('context-listed', G, listed(), V, 'two files of a folder entry')
ctrl('context-listed-file-entry', G, listed(files=[lfile(name='', size=5)]), V,
     'a file entry: one file with an empty name')
ctrl('context-listed-not-found', G, listed(status='notFound', files=[]), V,
     'the entry does not exist')
ctrl('context-listed-max', G,
     listed(request=9007199254740991,
            files=[lfile(name=f'f{i:02d}', size=9007199254740991) for i in range(63)]
            + [lfile(name='n' * 512)]), V,
     'sixty-four files, a name of 512 bytes and the largest size')
for status in ['refused', 'failed']:
    ctrl(f'context-listed-{status}', G, listed(status=status, files=[]), V,
         f'status {status}')
ctrl('context-listed-status-unknown', G, listed(status='error'), R, 'an unknown status')
ctrl('context-listed-status-upper', G, listed(status='OK'), R, 'status OK in capitals')
ctrl('context-listed-failed-with-files', G, listed(status='failed'), R,
     'files with a failed status')
ctrl('context-listed-too-many', G,
     listed(files=[lfile(name=f'f{i:02d}') for i in range(65)]), R, 'sixty-five files')
for name, fname, why in [
        ('absolute', '/etc/passwd', 'an absolute name'),
        ('dotdot', '../x', 'a name with ..'),
        ('dot', './x', 'a name with .'),
        ('empty-part', 'a//b', 'a name with an empty part'),
        ('trailing-slash', 'a/', 'a name with a trailing slash'),
        ('control', 'a\u001b[31m', 'a name with an escape character'),
        ('newline', 'a\nb', 'a name with a line feed'),
        ('nul', 'a\u0000', 'a name with U+0000'),
        ('long', 'n' * 513, 'a name of 513 bytes')]:
    ctrl(f'context-listed-name-{name}', G, listed(files=[lfile(name=fname)]), R, why)
ctrl('context-listed-name-twice', G, listed(files=[lfile(), lfile()]), R, 'one name twice')
ctrl('context-listed-size-negative', G, listed(files=[lfile(size=-1)]), R, 'a negative size')
ctrl('context-listed-size-string', G, listed(files=[lfile(size='1')]), R, 'size is a string')
ctrl('context-listed-request-negative', G, listed(request=-1), R, 'a negative request')
ctrl('context-listed-unknown-field', G, listed(path='/'), R, 'an unknown field')
ctrl('context-listed-file-unknown-field', G, listed(files=[dict(lfile(), mode='0644')]), R,
     'a file with an unknown field')
ctrl('context-listed-missing-files', G, without(listed(), 'files'), R, 'no files')
ctrl('context-listed-from-host', H, listed(), R, 'contextListed sent by the host')


# contextData.
def cdata(**kw):
    m = {'type': 'contextData', 'request': 2, 'status': 'ok', 'size': 5,
         'data': b64(b'hello'), 'truncated': False}
    m.update(kw)
    return m


FAILED = dict(size=0, data='', truncated=False)
ctrl('context-data', G, cdata(), V, 'a whole file of five bytes')
ctrl('context-data-truncated', G, cdata(size=1000, truncated=True), V,
     'the first five bytes of a file of 1000 bytes')
ctrl('context-data-empty-file', G, cdata(size=0, data=''), V, 'an empty file')
ctrl('context-data-binary', G, cdata(size=4, data=b64(b'\x00\xff\x1b\n')), V,
     'bytes that are not text')
for status in ['notFound', 'refused', 'failed']:
    ctrl(f'context-data-{status}', G, cdata(status=status, **FAILED), V, f'status {status}')
ctrl('context-data-status-unknown', G, cdata(status='partial'), R, 'an unknown status')
ctrl('context-data-refused-with-data', G, cdata(status='refused', size=0), R,
     'data with a refused status')
ctrl('context-data-refused-with-size', G, cdata(status='refused', size=5, data=''), R,
     'a size with a refused status')
ctrl('context-data-refused-truncated', G,
     cdata(status='refused', size=0, data='', truncated=True), R,
     'truncated with a refused status')
ctrl('context-data-longer-than-size', G, cdata(size=4), R, 'data longer than size')
ctrl('context-data-truncated-missing', G, cdata(size=6), R,
     'data shorter than size without truncated')
ctrl('context-data-truncated-wrong', G, cdata(truncated=True), R,
     'truncated while data is the whole file')
ctrl('context-data-size-negative', G, cdata(size=-1, data='', truncated=False), R,
     'a negative size')
ctrl('context-data-not-base64', G, cdata(data='aGVsbG8'), R, 'data that is not base64')
ctrl('context-data-base64-newline', G, cdata(data='aGVs\nbG8='), R,
     'base64 with a line break')
ctrl('context-data-truncated-string', G, cdata(truncated='false'), R,
     'truncated is a string')
ctrl('context-data-unknown-field', G, cdata(name='a.md'), R, 'an unknown field')
ctrl('context-data-missing-truncated', G, without(cdata(), 'truncated'), R, 'no truncated')
ctrl('context-data-from-host', H, cdata(), R, 'contextData sent by the host')

out = json.dumps(index, indent=2, ensure_ascii=False) + ('\n' if trailing else '')
open(f'{D}/cases.json', 'w').write(out)
print(len(index['cases']), 'cases')
