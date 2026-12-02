# Writes the M4 fixtures of `flush` and `flushed` (plan task 6, ruling H3) into
# tests/fixtures/vsock/. Kept as the record of how they were made. It ran once, from the
# repository root, with `python3 -I`:
#
# - the M1 placeholder `run-vm-flushed` goes: `flushed` is now a message;
# - `hello-newer-protocol` moves from protocol 2 to 3: protocol 2 is now the current one;
# - new cases cover `flush` and `flushed`.
#
# It refuses to run a second time: the placeholder is then gone.
import json, os, struct

D = 'tests/fixtures/vsock'
index = json.load(open(f'{D}/cases.json'))
trailing = open(f'{D}/cases.json').read().endswith('\n')
names = {c['name'] for c in index['cases']}
assert 'run-vm-flushed' in names and 'flush' not in names


def canon(o):
    return json.dumps(o, sort_keys=True, separators=(',', ':'), ensure_ascii=False).encode()


def frame(t, payload):
    return struct.pack('>IB', len(payload), t) + payload


# 1. Drop the flushed placeholder.
for c in index['cases']:
    if c['name'] == 'run-vm-flushed':
        for ext in ('json', 'hex'):
            os.remove(f"{D}/{c['file']}.{ext}")
index['cases'] = [c for c in index['cases'] if c['name'] != 'run-vm-flushed']
names.discard('run-vm-flushed')

# 2. The newer protocol of `hello-newer-protocol` is now 3.
p = open(f'{D}/hello-newer-protocol.json', 'rb').read()
assert bytes.fromhex(open(f'{D}/hello-newer-protocol.hex').read().strip()) == frame(1, p)
assert p.count(b'"protocolNumber":2,') == 1
p = p.replace(b'"protocolNumber":2,', b'"protocolNumber":3,')
open(f'{D}/hello-newer-protocol.json', 'wb').write(p)
open(f'{D}/hello-newer-protocol.hex', 'w').write(frame(1, p).hex() + '\n')

# 3. New cases.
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


def flush(**kw):
    m = {'type': 'flush', 'token': 'ck_01'}
    m.update(kw)
    return m


def flushed(**kw):
    m = {'type': 'flushed', 'token': 'ck_01', 'frozen': 3, 'synced': True}
    m.update(kw)
    return m


def without(m, k):
    m = dict(m)
    del m[k]
    return m


ctrl('flush', H, flush(), V, 'flush with token ck_01')
ctrl('flush-token-max', H, flush(token='a' * 128), V, 'a token of 128 bytes, the limit')
ctrl('flush-token-long', H, flush(token='a' * 129), R, 'a token of 129 bytes')
ctrl('flush-token-empty', H, flush(token=''), R, 'an empty token')
ctrl('flush-token-space', H, flush(token='ck 01'), R, 'a token with a space')
ctrl('flush-token-slash', H, flush(token='../x'), R, 'a token with a slash')
ctrl('flush-token-nul', H, flush(token='ck\u0000'), R, 'a token with U+0000')
ctrl('flush-token-number', H, flush(token=1), R, 'the token as a number')
ctrl('flush-missing-token', H, without(flush(), 'token'), R, 'flush without a token')
ctrl('flush-unknown-field', H, flush(pid=1), R, 'flush with an unknown field')
ctrl('flush-from-guest', G, flush(), R, 'flush sent by the guest')
ctrl('flushed', G, flushed(), V, 'three processes stopped and the share synced')
ctrl('flushed-not-synced', G, flushed(frozen=0, synced=False), V,
     'no process stopped and syncfs failed')
ctrl('flushed-frozen-max', G, flushed(frozen=4194304, token='a' * 128), V,
     'frozen 4194304 and a token of 128 bytes, the limits')
ctrl('flushed-frozen-over', G, flushed(frozen=4194305), R, 'frozen above 4194304')
ctrl('flushed-frozen-negative', G, flushed(frozen=-1), R, 'a negative frozen')
ctrl('flushed-frozen-string', G, flushed(frozen='3'), R, 'frozen is a string')
ctrl('flushed-synced-number', G, flushed(synced=1), R, 'synced is a number')
ctrl('flushed-synced-string', G, flushed(synced='true'), R, 'synced is a string')
ctrl('flushed-synced-null', G, flushed(synced=None), R, 'synced is null')
ctrl('flushed-token-long', G, flushed(token='a' * 129), R, 'a token of 129 bytes')
ctrl('flushed-token-empty', G, flushed(token=''), R, 'an empty token')
ctrl('flushed-token-control', G, flushed(token='ck\u001b'), R, 'a token with an escape character')
ctrl('flushed-missing-synced', G, without(flushed(), 'synced'), R, 'flushed without synced')
ctrl('flushed-missing-token', G, without(flushed(), 'token'), R, 'flushed without a token')
ctrl('flushed-unknown-field', G, flushed(thawed=True), R, 'flushed with an unknown field')
ctrl('flushed-from-host', H, flushed(), R, 'flushed sent by the host')

out = json.dumps(index, indent=2, ensure_ascii=False) + ('\n' if trailing else '')
open(f'{D}/cases.json', 'w').write(out)
print(len(index['cases']), 'cases')
