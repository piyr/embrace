#!/usr/bin/env python3
# Drives remote_harness over HTTP and checks the transport and the guard rules.
#   remote_test.py /path/to/remote_harness [--quick] [--equalizer saved.plist] [--port 18264]
#                                       [--part basics,list]
#
# --quick leaves out the timeouts, which are half a minute of waiting. The tests come in parts
# that need nothing from one another (basics, list, equalizer, undo, timeouts, plugin); --part takes
# one or more of them, and --port the port to use, so that parts and builds can run side by side.
#
# --equalizer adds the last part, plugin, with the real equalizer plug-in in place of the
# stand-in, loaded with that saved state (see the harness). It leaves the plug-in's own settings
# alone: what it changes is a copy that lives in the harness.

import atexit, http.client, json, math, os, re, socket, subprocess, sys, threading, time

HARNESS = sys.argv[1]
QUICK   = '--quick' in sys.argv
EQ_FILE = sys.argv[sys.argv.index('--equalizer') + 1] if '--equalizer' in sys.argv else None
PARTS   = sys.argv[sys.argv.index('--part') + 1].split(',') if '--part' in sys.argv else None
PORT    = int(sys.argv[sys.argv.index('--port') + 1]) if '--port' in sys.argv else 18264
TOKEN   = 'testkey0123456789'

# A run that would test nothing must not end as a pass.
if PARTS:
    unknown = set(PARTS) - {'basics', 'list', 'equalizer', 'undo', 'timeouts', 'plugin'}
    if unknown: sys.exit('no such part: ' + ', '.join(sorted(unknown)))
    if 'plugin' in PARTS and not EQ_FILE: sys.exit('the part plugin needs --equalizer')
    if 'timeouts' in PARTS and QUICK: sys.exit('--quick leaves the part timeouts out')

failures = []
checks = 0

def wanted(part):
    return PARTS is None or part in PARTS


def check(condition, label, detail=''):
    global checks
    checks += 1
    if not condition:
        failures.append(label)
        print('  FAIL  %s  %s' % (label, detail))

def near(a, b, eps=1e-9):
    return abs(a - b) <= eps


all_harnesses = []

def _stop_all():
    # A check that raises must not leave a harness behind holding the port.
    for harness in all_harnesses:
        if harness.process.poll() is None: harness.process.kill()

atexit.register(_stop_all)


class Harness:
    def __init__(self, port=PORT, unlock=None, extra=()):
        self.port = port
        self.process = subprocess.Popen(
            [HARNESS, '--port', str(port), '--token', TOKEN, *(['--unlock', str(unlock)] if unlock else []), *extra],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
        self.log = []
        all_harnesses.append(self)
        threading.Thread(target=self._drain, daemon=True).start()
        deadline = time.time() + 5
        while time.time() < deadline:
            if any('listening=1' in line for line in self.log): break
            if any('not listening' in line for line in self.log): break
            time.sleep(0.02)

    def _drain(self):
        for line in self.process.stderr:
            self.log.append(line.rstrip())

    def mac(self, command):
        # Applies a "Mac side" change and waits until the harness has carried it out.
        self.process.stdin.write(command + '\n')
        self.process.stdin.flush()
        if command.startswith('quit'): return
        line = self.process.stdout.readline()
        assert line.startswith('ack'), line

    def mac_async(self, command):
        self.process.stdin.write(command + '\n')
        self.process.stdin.flush()

    def alive(self):
        return self.process.poll() is None

    def quit(self):
        try:
            self.mac('quit')
            self.process.wait(timeout=3)
        except Exception:
            self.process.kill()


seen = {}      # the state that came with the last answer, which is what a page would be showing
kept = {}      # by port, a connection that is kept alive, as a browser keeps one
fields = set() # every field there has been in a state so far

def exchange(connection, method, path, data, headers):
    connection.request(method, path, body=data, headers=headers)
    response = connection.getresponse()
    return response, response.read()


def request(method, path, body=None, key=TOKEN, port=PORT, connection=None, timeout=5):
    global seen
    headers = {}
    if key is not None: headers['X-Remote-Key'] = key
    data = None
    if body is not None:
        data = json.dumps(body).encode() if not isinstance(body, bytes) else body
        headers['Content-Type'] = 'application/json'

    if connection:
        response, raw = exchange(connection, method, path, data, headers)
    else:
        try:
            connection = kept.pop(port)
            response, raw = exchange(connection, method, path, data, headers)
        except (KeyError, OSError, http.client.HTTPException):
            # There is none yet, or the harness it was to has gone.
            connection = http.client.HTTPConnection('127.0.0.1', port, timeout=timeout)
            response, raw = exchange(connection, method, path, data, headers)
        kept[port] = connection

    try:
        parsed = json.loads(raw) if raw else None
    except ValueError:
        parsed = None
    if isinstance(parsed, dict) and parsed.get('status'):
        seen = parsed['status']
        fields.update(seen, ('undo.' + name for name in seen.get('undo', {})))
    return response.status, parsed, response, raw


def state(revision=None, **kw):
    path = '/api/state' + ('?revision=%s' % revision if revision is not None else '')
    status, parsed, response, raw = request('GET', path, **kw)
    return parsed


def next_sample():
    # The harness looks at its stand-in app again, and this is what it saw. By itself it looks
    # once a second while somebody is asking, and at once after a command.
    h.mac('look')
    return state()


def next_tick(limit=3.0):
    # As above, but waits for it to look by itself.
    before = state()['status']['serial']
    deadline = time.time() + limit
    while True:
        j = state()
        if j['status']['serial'] != before or time.time() > deadline: return j
        time.sleep(0.03)


def fresh_status(after_mac=False):
    # What the Mac side did a moment ago shows only once the harness has looked again.
    return (next_sample() if after_mac else state())['status']


def command(name, body=None, **kw):
    body = dict(body or {})
    # An undo names the change it is to take back: the one the page was offering.
    if name == 'undo' and 'expect' not in body: body['expect'] = seen.get('undo', {}).get('key', '')
    status, parsed, response, raw = request('POST', '/api/' + name, body=body, **kw)
    if isinstance(parsed, dict): parsed.setdefault('reason', None)
    return status, parsed


def offer(parsed):
    # What the state offers to undo, less the name that it has there.
    return {k: v for k, v in parsed['status'].get('undo', {}).items() if k != 'key'}

def nothing_to_undo(parsed):
    return parsed['status']['undoCount'] == 0 and 'undo' not in parsed['status']


def raw_exchange(payload, port=PORT, wait=1.0, read_all=True):
    s = socket.create_connection(('127.0.0.1', port), timeout=5)
    s.sendall(payload)
    s.settimeout(wait)
    chunks = []
    try:
        while True:
            chunk = s.recv(65536)
            if not chunk: break
            chunks.append(chunk)
            if not read_all: break
    except socket.timeout:
        pass
    closed = False
    try:
        s.settimeout(0.3)
        closed = (s.recv(1) == b'')
    except socket.timeout:
        closed = False
    except OSError:
        closed = True
    s.close()
    return b''.join(chunks), closed


TAP   = 0.02                   # what a tap moves the volume by, of a slider that goes from 0 to 1
FLOOR = 0.1                    # and how far down it can take it


def step(session, control, direction, expect, **body):
    # A step of the speed names the track it is for too: the one a page would be showing.
    if control == 'rate': body.setdefault('track', seen.get('rateTrack') or '')
    return command('step', dict(body, session=session, control=control, direction=direction, expect=expect))


def listing(after_mac=False):
    # The ids in list order, and the name the Mac gives that order.
    j = next_sample() if after_mac else state()
    return [t['id'] for t in j['tracks']], j['status']['orderKey'], j

def move(session, track, before, expect):
    # One track, or a run of them given as a list.
    tracks = track if isinstance(track, list) else [track]
    return command('move', {'session': session, 'tracks': tracks, 'before': before, 'expect': expect})

def moved(ids, track, before):
    tracks = track if isinstance(track, list) else [track]
    rest = [i for i in ids if i not in tracks]
    at = rest.index(before) if before is not None else len(rest)
    return rest[:at] + tracks + rest[at:]

def mark(session, tracks, played, expect):
    return command('mark', {'session': session, 'tracks': tracks, 'played': played, 'expect': expect})

def fresh(played=4, extra=()):
    # A new stand-in app, so that a section starts with nothing on the undo list: the first
    # tracks played, nothing playing, the rest queued.
    global h
    if h: h.quit()
    h = Harness(extra=extra)
    if played:
        h.mac('play %d' % played)
        h.mac('context -')

    # Nobody has asked yet, so the snapshot is the one from the start. Asking wakes it.
    next_sample()

def statuses(j):
    return [t['status'] for t in j['tracks']]

def marks_of(j, some):
    by_id = {t['id']: t['status'] for t in j['tracks']}
    return [by_id[i] for i in some]

def order_and_marks(j):
    return [(t['id'], t['status']) for t in j['tracks']]

def everything(j):
    # A whole state less what moves by itself, to hold a command against that is to change nothing.
    return {k: v for k, v in j['status'].items() if k not in ('serial', 'sessionLeft')}, j['tracks']

def range_from(parsed, low):
    # Up to full volume, and down to the floor or to where the volume was found under it.
    return near(parsed['status']['volumeRange'][0], low) and parsed['status']['volumeRange'][1] == 1

def eq_step(session, setting, direction, expect):
    return command('step', {'session': session, 'control': 'eq', 'setting': setting, 'direction': direction, 'expect': expect})

def eq_switch(session, bands, off, expect):
    return command('bypass', {'session': session, 'bands': bands, 'off': off, 'expect': expect})

def eq_near(a, b):
    # A gain has been through a float, so it comes back a few millionths of a decibel away.
    return abs(a - b) < 1e-4

def hz_near(a, b):
    # So has a frequency, and it is counted in octaves.
    return a > 0 and b > 0 and abs(math.log2(a / b)) < 1e-5

def app_source():
    # Where the app sets the limits. The harness has a copy of them of its own.
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'Source', 'RemoteManager.m')
    return open(path, encoding='utf-8').read()

BANDS = ['bypass4', 'bypass2', 'bypass3']      # the stand-in equalizer's, from the lowest frequency up
SIXTH = 2 ** (1 / 6)                            # of an octave: a tap on one of its frequencies



# --------------------------------------------------------------------------------------------
h = None

if wanted('basics'):
    print('transport')
    h = Harness()
    check(any('listening=1' in line for line in h.log), 'harness is listening', str(h.log))

    status, parsed, response, raw = request('GET', '/', key=None)
    check(status == 200 and response.getheader('Content-Type', '').startswith('text/html'), 'page is served without a key')
    check('default-src' in (response.getheader('Content-Security-Policy') or ''), 'page carries a content security policy')
    check(response.getheader('X-Content-Type-Options') == 'nosniff', 'nosniff header')

    status, parsed, response, raw = request('GET', '/nope', key=None)
    check(status == 404, 'unknown path is 404', str(status))

    status, parsed, response, raw = request('GET', '/api/state', key=None)
    check(status == 401 and parsed == {'ok': False, 'reason': 'key'}, 'state without a key is refused', str((status, parsed)))
    status, parsed, response, raw = request('GET', '/api/state', key='wrong')
    check(status == 401, 'state with a wrong key is refused')
    status, parsed, response, raw = request('GET', '/api/state', key=TOKEN + 'x')
    check(status == 401, 'a key with the right prefix is refused')
    status, parsed = command('unlock', key='wrong')
    check(status == 401, 'unlock with a wrong key is refused')

    first = state()
    check(first is not None and set(first) <= {'age', 'status', 'tracks'} and first['age'] >= 0, 'state has an age', str(first)[:200])
    time.sleep(0.3)
    first = state()
    check('status' in first and 'tracks' in first, 'first state carries the tracks', str(first.keys()))
    check(first['age'] < 2.5, 'snapshot is fresh once a client is asking', str(first['age']))
    revision = first['status']['tracksRevision']
    again = state(revision=revision)
    check('tracks' not in again and 'status' in again, 'tracks are left out when the page already has them')
    check(len(first['tracks']) == 25 and first['tracks'][0]['title'] == 'El Último Café', 'tracks survive as UTF-8', first['tracks'][0]['title'])

    connection = http.client.HTTPConnection('127.0.0.1', PORT, timeout=5)
    ok, serials = True, []
    for i in range(40):
        status, parsed, response, raw = request('GET', '/api/state?revision=%s' % revision, connection=connection)
        ok = ok and status == 200 and response.getheader('Connection') == 'keep-alive'
        serials.append(parsed['status']['serial'])
    connection.close()
    check(ok, '40 requests on one kept-alive connection')
    check(serials[-1] - serials[0] <= 2, 'answered from what the Mac last saw: asking does not make it look again', str(serials[-1] - serials[0]))

    get = ('GET /api/state?revision=%s HTTP/1.1\r\nHost: x\r\nX-Remote-Key: %s\r\n\r\n' % (revision, TOKEN)).encode()
    data, closed = raw_exchange(get + get + get, wait=0.5)
    check(data.count(b'HTTP/1.1 200 OK') == 3, 'three pipelined requests get three answers', str(data.count(b'HTTP/1.1 200 OK')))

    data, closed = raw_exchange(b'NONSENSE\r\n\r\n')
    check(data.startswith(b'HTTP/1.1 400') and closed, 'malformed request line is 400 and closes', str(data[:40]))
    data, closed = raw_exchange(b'DELETE / HTTP/1.1\r\nHost: x\r\n\r\n')
    check(data.startswith(b'HTTP/1.1 405') and closed, 'unsupported method is 405', str(data[:40]))
    data, closed = raw_exchange(b'GET / HTTP/1.1\r\nX-Junk: ' + b'a' * 9000 + b'\r\n\r\n')
    check(data.startswith(b'HTTP/1.1 431') and closed, 'oversized header is 431', str(data[:40]))
    data, closed = raw_exchange(b'POST /api/unlock HTTP/1.1\r\nContent-Length: 9000\r\n\r\n')
    check(data.startswith(b'HTTP/1.1 413') and closed, 'oversized body is 413', str(data[:40]))
    data, closed = raw_exchange(b'POST /api/unlock HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n')
    check(data.startswith(b'HTTP/1.1 400') and closed, 'chunked body is refused', str(data[:40]))
    data, closed = raw_exchange(b'POST /api/unlock HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\nabcdef')
    check(data.startswith(b'HTTP/1.1 400'), 'conflicting content lengths are refused', str(data[:40]))
    data, closed = raw_exchange(b'GET / HTTP/1.1\r\nBad Header: x\r\n\r\n')
    check(data.startswith(b'HTTP/1.1 400'), 'header name with a space is refused', str(data[:40]))
    data, closed = raw_exchange(b'GET / HTTP/1.0\r\n\r\n')
    check(data.startswith(b'HTTP/1.1 200') and b'Connection: close' in data and closed, 'HTTP/1.0 is answered and closed')
    data, closed = raw_exchange(b'\x00\xff\xfe' * 300 + b'\r\n\r\n')
    check(data.startswith(b'HTTP/1.1 400'), 'binary junk is 400', str(data[:40]))

    status, parsed, response, raw = request('POST', '/api/step', body=b'{not json', key=TOKEN)
    check(status == 400 and parsed and parsed.get('reason') == 'bad', 'invalid JSON is refused', str((status, parsed)))
    status, parsed, response, raw = request('POST', '/api/step', body=b'[1,2,3]', key=TOKEN)
    check(status == 400, 'a JSON body that is not an object is refused')
    status, parsed, response, raw = request('POST', '/api/step', body=b'[' * 4000, key=TOKEN)
    check(status == 400, 'deeply nested JSON is refused', str(status))
    status, parsed, response, raw = request('GET', '/api/unlock')
    check(status == 405 and next_sample()['status']['session'] is None, 'GET on a command is 405, and does nothing', str(status))
    status, parsed, response, raw = request('POST', '/api/state', body={})
    check(status == 405, 'POST on state is 405', str(status))
    status, parsed, response, raw = request('POST', '/api/explode', body={})
    check(status == 404, 'unknown command is 404', str(status))
    status, parsed, response, raw = request('POST', '/', body={}, key=None)
    check(status == 405, 'POST on the page is 405', str(status))

    sockets = []
    for i in range(40):
        try:
            sockets.append(socket.create_connection(('127.0.0.1', PORT), timeout=2))
        except OSError:
            pass
    time.sleep(0.5)
    open_count = 0
    for s in sockets:
        try:
            s.settimeout(0.05)
            if s.recv(1) == b'': continue
        except socket.timeout:
            open_count += 1
        except OSError:
            continue
    check(open_count <= 24, 'no more than 24 connections are held open', str(open_count))
    for s in sockets: s.close()
    time.sleep(0.3)
    check(state() is not None, 'server answers after a connection flood')
    check(h.alive(), 'harness survived the transport tests')

    # --------------------------------------------------------------------------------------------
    print('guard rules: volume')
    base = fresh_status(after_mac=True)['volume']
    check(near(base, 0.5515553544207320, 1e-12), 'starting volume', repr(base))

    status, parsed = step('nope', 'volume', 1, base)
    check(parsed['ok'] is False and parsed['reason'] == 'locked', 'a step without an unlock is refused', str(parsed))
    check(fresh_status()['volume'] == base, 'volume untouched by the refused step')

    status, parsed = command('unlock')
    check(parsed['ok'] is True and parsed['status']['session'], 'unlock gives a session', str(parsed)[:120])
    session = parsed['status']['session']
    check(range_from(parsed, FLOOR), 'the volume can go from the floor to the top', str(parsed['status']['volumeRange']))
    check(parsed['status']['rateAvailable'] is False and parsed['status']['volumeBusy'] is False, 'speed is unavailable with nothing playing, as real booleans', str((parsed['status']['rateAvailable'], parsed['status']['volumeBusy'])))
    check(0 < parsed['status']['sessionLeft'] <= parsed['status']['limits']['unlockDuration'], 'unlock reports the time left')

    status, parsed = step(session, 'volume', 1, base)
    v1 = parsed['status']['volume']
    check(parsed['ok'] and near(v1, base + TAP, 1e-12), 'one step up is two percent of the slider', repr(v1))
    check(nothing_to_undo(parsed), 'and is not something to undo', str(parsed['status'].get('undo')))

    status, parsed = step(session, 'volume', 1, base)
    check(parsed['ok'] is False and parsed['reason'] == 'stale' and parsed['status']['volume'] == v1, 'the same tap sent twice is refused', str(parsed.get('reason')))

    # One unlock goes as far as there is slider.
    def steps(direction, value):
        values = [value]
        while True:
            status, parsed = step(session, 'volume', direction, values[-1])
            if not parsed['ok'] or len(values) > 60: return values, parsed
            values.append(parsed['status']['volume'])

    ups, parsed = steps(1, v1)
    whole = all(near(b - a, TAP, 1e-9) for a, b in zip(ups[:-2], ups[1:-1]))
    check(whole and 0.9999 < ups[-1] <= 1 and 0 < ups[-1] - ups[-2] <= TAP + 1e-9 and len(ups) == 23, 'steps go all the way up, the last of them a short one', str((len(ups), ups[-3:])))
    check(parsed['reason'] == 'limit' and parsed['status']['volume'] == ups[-1], 'and no further', str(parsed.get('reason')))

    downs, parsed = steps(-1, ups[-1])
    whole = all(near(a - b, TAP, 1e-9) for a, b in zip(downs[1:-2], downs[2:-1]))
    check(near(downs[1], ups[-2], 1e-9) and whole and near(downs[-1], FLOOR, 1e-12) and near(downs[-2], 0.1115553544207320, 1e-9), 'and all the way down to the floor', str(downs[-3:]))
    check(parsed['reason'] == 'limit' and parsed['status']['volume'] == downs[-1], 'but not under it', str(parsed.get('reason')))
    check(parsed['status']['session'] == session, 'all in one unlock')

    # There is no undo of a step. What takes it back is a step the other way.
    while parsed['status']['volume'] < base - 1e-9:
        status, parsed = step(session, 'volume', 1, parsed['status']['volume'])
    current = parsed['status']['volume']
    check(parsed['ok'] and near(current, base, 1e-9), 'as many back up end where the first began', repr(current))
    status, parsed = command('undo', {'session': session})
    check(parsed['reason'] == 'nothing' and parsed['status']['volume'] == current, 'after all of which there is nothing to undo', str(parsed.get('reason')))

    h.mac('volume %r' % base)
    next_sample()

    for body, label in [
        ({'session': session, 'control': 'volume', 'direction': 2, 'expect': base}, 'direction 2'),
        ({'session': session, 'control': 'volume', 'direction': 0, 'expect': base}, 'direction 0'),
        ({'session': session, 'control': 'volume', 'direction': '1', 'expect': base}, 'direction as text'),
        ({'session': session, 'control': 'volume', 'direction': 1}, 'no expected value'),
        ({'session': session, 'control': 'volume', 'direction': 1, 'expect': 'x'}, 'expected value as text'),
        ({'session': session, 'control': 'eq', 'direction': 1, 'expect': base}, 'unknown control'),
        ({'session': session, 'control': ['volume'], 'direction': 1, 'expect': base}, 'control as a list'),
        ({'session': session}, 'empty step'),
    ]:
        status, parsed = command('step', body)
        check(parsed['ok'] is False and parsed['reason'] == 'bad' and parsed['status']['volume'] == base, 'bad step refused: ' + label, str(parsed.get('reason')))

    status, parsed = command('step', {'session': 12345, 'control': 'volume', 'direction': 1, 'expect': base})
    check(parsed['reason'] == 'locked', 'a session that is not text is refused')

    print('guard rules: the Mac wins')
    status, parsed = step(session, 'volume', 1, base)
    moved_to = parsed['status']['volume']
    h.mac('volume 0.7')
    s = next_tick()['status']
    check(s['volume'] == 0.7, 'a change on the Mac shows by itself', str(s['volume']))
    status, parsed = step(session, 'volume', 1, moved_to)
    check(parsed['reason'] == 'stale' and parsed['status']['volume'] == 0.7, 'a step based on the old value is refused')
    status, parsed = step(session, 'volume', -1, 0.7)
    check(parsed['ok'] and near(parsed['status']['volume'], 0.7 - TAP, 1e-12), 'a step from the Mac value works')

    h.mac('volume 0.5')
    status, parsed = step(session, 'volume', 1, 0.5)
    check(parsed['ok'] and near(parsed['status']['volume'], 0.5 + TAP, 1e-12), 'a Mac change is noticed even between samples', str(parsed.get('reason')))

    # Under the floor is only for where the Mac has put it, and only until it puts it elsewhere.
    h.mac('volume 0.05')
    j = next_sample()
    check(range_from(j, 0.05), 'a volume the Mac puts under the floor is the lower end', str(j['status']['volumeRange']))
    status, parsed = step(session, 'volume', 1, 0.05)
    check(parsed['ok'] and near(parsed['status']['volume'], 0.05 + TAP) and range_from(parsed, 0.05), 'and stays that while a phone raises it', str(parsed['status']['volumeRange']))
    h.mac('volume 0.5')
    j = next_sample()
    check(range_from(j, FLOOR), 'until the Mac puts it above the floor', str(j['status']['volumeRange']))
    h.mac('volume 0.07')
    j = next_sample()
    check(range_from(j, 0.07), 'or back under it, where a phone had left it', str(j['status']['volumeRange']))
    h.mac('volume 0.5')
    status, parsed = step(session, 'volume', 1, 0.5)

    # A fade passes through many values and ends where it began.
    before_fade = parsed['status']['volume']
    h.mac('busy 1')
    h.mac('volume 0.2')
    s = fresh_status(after_mac=True)
    check(s['volume'] == 0.2 and s['volumeBusy'] is True, 'a fade shows as it goes', str((s['volume'], s['volumeBusy'])))
    status, parsed = step(session, 'volume', 1, 0.2)
    check(parsed['reason'] == 'busy' and parsed['status']['volume'] == 0.2, 'no step while the Mac is fading')
    h.mac('volume %r' % before_fade)
    h.mac('busy 0')
    j = next_sample()
    check(j['status']['volumeBusy'] is False and j['status']['volume'] == before_fade, 'and ends where it began', str(j['status']['volume']))
    status, parsed = step(session, 'volume', 1, before_fade)
    check(parsed['ok'] and near(parsed['status']['volume'], before_fade + TAP, 1e-12), 'and a step works again after it', str(parsed.get('reason')))

    # An unlock that finds a fade in progress. Nobody has put the volume where the fade is.
    before_fade = parsed['status']['volume']
    h.mac('busy 1')
    h.mac('volume 0.04')
    status, parsed = command('unlock'); session = parsed['status']['session']
    check(parsed['status']['volume'] == 0.04 and range_from(parsed, FLOOR), 'an unlock during a fade goes by where the volume was before it', str(parsed['status']['volumeRange']))
    h.mac('volume %r' % before_fade)
    h.mac('busy 0')
    j = next_sample()
    check(range_from(j, FLOOR), 'and so it is once the fade is over', str(j['status']['volumeRange']))
    h.mac('busy 1')
    h.mac('volume 0.06')
    status, parsed = command('unlock'); session = parsed['status']['session']
    h.mac('busy 0')
    j = next_sample()
    check(j['status']['volume'] == 0.06 and range_from(j, 0.06), 'but a volume the Mac has moved for good is where it has put it, whoever unlocked meanwhile', str(j['status']['volumeRange']))

    print('guard rules: edges')
    h.mac('volume 0.103')
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = step(session, 'volume', -1, 0.103)
    check(parsed['ok'] and near(parsed['status']['volume'], 0.10, 1e-12), 'the last step down stops at the floor', repr(parsed['status']['volume']))
    status, parsed = step(session, 'volume', -1, parsed['status']['volume'])
    check(parsed['reason'] == 'limit', 'nothing goes below the floor')

    h.mac('volume 0.05')
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = step(session, 'volume', -1, 0.05)
    check(parsed['reason'] == 'limit' and parsed['status']['volume'] == 0.05, 'a volume already under the floor cannot be lowered')
    check(parsed['status']['volumeRange'][0] == 0.05, 'and is itself the lower end of its range', str(parsed['status']['volumeRange']))
    status, parsed = step(session, 'volume', 1, 0.05)
    check(parsed['ok'] and near(parsed['status']['volume'], 0.05 + TAP, 1e-12), 'but it can be raised')
    status, parsed = step(session, 'volume', -1, parsed['status']['volume'])
    check(parsed['ok'] and near(parsed['status']['volume'], 0.05, 1e-12), 'and lowered to where it was found', repr(parsed['status']['volume']))
    for i in range(3):
        status, parsed = step(session, 'volume', 1, parsed['status']['volume'])
    check(near(parsed['status']['volume'], 0.05 + 3 * TAP, 1e-12) and range_from(parsed, FLOOR), 'until it has been above the floor, which holds from then on', str((parsed['status']['volume'], parsed['status']['volumeRange'])))
    status, parsed = step(session, 'volume', -1, parsed['status']['volume'])
    check(parsed['ok'] and near(parsed['status']['volume'], FLOOR, 1e-12), 'so the step back ends there', repr(parsed['status']['volume']))
    status, parsed = step(session, 'volume', -1, parsed['status']['volume'])
    check(parsed['reason'] == 'limit' and near(parsed['status']['volume'], FLOOR, 1e-12), 'and goes no further', str((parsed.get('reason'), parsed['status']['volume'])))
    h.mac('volume 0.06')
    status, parsed = command('unlock'); session = parsed['status']['session']
    for direction in (1, 1, -1, -1):
        status, parsed = step(session, 'volume', direction, parsed['status']['volume'])
    check(parsed['ok'] and near(parsed['status']['volume'], 0.06, 1e-9), 'one that has only been up to it goes all the way back', str((parsed.get('reason'), parsed['status']['volume'])))

    h.mac('volume 0')
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = step(session, 'volume', 1, 0)
    check(parsed['ok'] and near(parsed['status']['volume'], TAP, 1e-12), 'one that was found at zero too', str((parsed.get('reason'), parsed['status']['volume'])))

    h.mac('volume 0.99')
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = step(session, 'volume', 1, 0.99)
    top = parsed['status']['volume']
    check(parsed['ok'] and 0.99 < top < 1.0, 'the last step up stops at full volume', repr(top))
    status, parsed = step(session, 'volume', 1, top)
    check(parsed['reason'] == 'limit', 'nothing goes above full volume')

    # A short step is taken back by a step the other way, like any other.
    status, parsed = step(session, 'volume', -1, top)
    check(parsed['ok'] and near(parsed['status']['volume'], 0.99), 'a step down from there goes back to where the short one began', repr(parsed['status']['volume']))
    status, parsed = step(session, 'volume', -1, parsed['status']['volume'])
    check(parsed['ok'] and near(parsed['status']['volume'], 0.99 - TAP), 'and the next one is a whole one', repr(parsed['status']['volume']))
    status, parsed = step(session, 'volume', 1, parsed['status']['volume'])
    status, parsed = step(session, 'volume', 1, parsed['status']['volume'])
    check(parsed['ok'] and near(parsed['status']['volume'], top), 'two up again are at the top again', repr(parsed['status']['volume']))
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = step(session, 'volume', -1, top)
    check(parsed['ok'] and near(parsed['status']['volume'], 0.99), 'also after another unlock', repr(parsed['status']['volume']))
    status, parsed = step(session, 'volume', 1, parsed['status']['volume'])
    h.mac('volume 0.5')
    next_sample()
    h.mac('volume %r' % top)
    next_sample()
    status, parsed = step(session, 'volume', -1, top)
    check(parsed['ok'] and near(parsed['status']['volume'], top - TAP), 'but not once the Mac has moved it: then the step down is a whole one', repr(parsed['status']['volume']))
    status, parsed = step(session, 'volume', 1, parsed['status']['volume'])
    h.mac('volume 0.8')
    h.mac('volume 0.98')
    status, parsed = step(session, 'volume', -1, 0.98)
    check(parsed['ok'] and near(parsed['status']['volume'], 0.98 - TAP), 'from where the Mac has put it a step is a whole one', repr(parsed['status']['volume']))

    h.mac('volume 0.103')
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = step(session, 'volume', -1, 0.103)
    check(parsed['ok'] and near(parsed['status']['volume'], 0.10), 'the last step down stops at the floor', repr(parsed['status']['volume']))
    status, parsed = step(session, 'volume', 1, parsed['status']['volume'])
    check(parsed['ok'] and near(parsed['status']['volume'], 0.103), 'and a step up goes back to where it began', repr(parsed['status']['volume']))
    h.mac('volume %r' % base)

    print('guard rules: speed')
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = step(session, 'rate', 1, 1.0)
    check(parsed['reason'] == 'unavailable', 'no speed change with nothing playing', str(parsed.get('reason')))
    h.mac('context trackA')
    status, parsed = command('unlock'); session = parsed['status']['session']
    check(parsed['status']['rateAvailable'] is True and near(parsed['status']['rateRange'][0], 0.985, 1e-9) and near(parsed['status']['rateRange'][1], 1.015, 1e-9), 'speed range is 1.5% either side', str(parsed['status'].get('rateRange')))
    rate = 1.0
    for i in range(3):
        status, parsed = step(session, 'rate', 1, rate)
        check(parsed['ok'], 'speed step up %d' % (i + 1), str(parsed.get('reason')))
        rate = parsed['status']['rate']
    check(near(rate, 1.015, 1e-9), 'three steps reach +1.5%', repr(rate))
    status, parsed = step(session, 'rate', 1, rate)
    check(parsed['reason'] == 'limit', 'a fourth speed step is refused')
    status, parsed = step(session, 'rate', -1, rate)
    check(parsed['ok'] and near(parsed['status']['rate'], 1.010, 1e-9), 'a step down takes the last one back')
    check(nothing_to_undo(parsed), 'and none of them is something to undo', str(parsed['status'].get('undo')))

    # A new track begins at a speed of its own, which can be the very number the last one had.
    h.mac('context the-track-after-that')
    s = fresh_status(after_mac=True)
    check(near(s['rate'], 1.010, 1e-9) and near(s['rateRange'][0], 0.995, 1e-9) and near(s['rateRange'][1], 1.025, 1e-9), 'a new track has its speed measured from where it begins', str(s['rateRange']))
    rate = s['rate']
    for i in range(3):
        status, parsed = step(session, 'rate', 1, rate)
        rate = parsed['status']['rate']
    status, parsed = step(session, 'rate', 1, rate)
    check(near(rate, 1.025, 1e-9) and parsed['reason'] == 'limit', 'three steps from there and no fourth', str((rate, parsed.get('reason'))))
    h.mac('context the-track-after-that')
    s = fresh_status(after_mac=True)
    check(near(s['rateRange'][1], 1.025, 1e-9), 'the same track named once more is not a new one', str(s['rateRange']))

    # The speed is that of a track, and the page may still be showing the one before.
    check(seen['rateTrack'] == 'the-track-after-that', 'the state names the track the speed belongs to', str(seen.get('rateTrack')))
    for body, label in [({'track': None}, 'null'), ({'track': 3}, 'a number'), ({'track': ['the-track-after-that']}, 'it in a list')]:
        status, parsed = step(session, 'rate', -1, rate, **body)
        check(parsed['reason'] == 'bad' and parsed['status']['rate'] == rate, 'refused: a step of the speed that names %s for its track' % label, str(parsed.get('reason')))
    status, parsed, response, raw = request('POST', '/api/step', body={'session': session, 'control': 'rate', 'direction': -1, 'expect': rate})
    check(parsed['reason'] == 'bad' and parsed['status']['rate'] == rate, 'or none', str(parsed.get('reason')))
    h.mac('context trackC')
    status, parsed = step(session, 'rate', 1, rate)
    check(parsed['reason'] == 'stale' and near(parsed['status']['rate'], rate, 1e-9), 'a step meant for the last track is not for this one, though its speed is the same', str(parsed.get('reason')))
    status, parsed = step(session, 'rate', 1, rate)
    check(parsed['ok'] and near(parsed['status']['rate'], 1.03, 1e-9), 'one for this track is counted from where it began, and stops at the app maximum', str(parsed.get('reason')))

    h.mac('rate 1.03')
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = step(session, 'rate', 1, 1.03)
    check(parsed['reason'] == 'limit', 'speed stops at the app maximum')
    status, parsed = step(session, 'rate', -1, 1.03)
    check(parsed['ok'] and near(parsed['status']['rate'], 1.025, 1e-9), 'and steps down from it')

    # Where the Mac puts it is where it is measured from, also when a phone had left it there.
    def rate_from(parsed, found):
        low, high = parsed['status']['rateRange']
        return near(low, found - 0.015, 1e-9) and near(high, found + 0.015, 1e-9)

    h.mac('rate 1.0')
    j = next_sample()
    check(rate_from(j, 1.0), 'a speed the Mac has changed is measured from there', str(j['status']['rateRange']))
    status, parsed = step(session, 'rate', 1, 1.0)
    check(parsed['ok'] and rate_from(parsed, 1.0), 'and not from where a phone has taken it since', str(parsed['status']['rateRange']))
    here = parsed['status']['rate']
    h.mac('rate 0.99')
    next_sample()
    h.mac('rate %r' % here)
    j = next_sample()
    check(rate_from(j, here), 'moved away on the Mac and back it is measured from where it is', str(j['status']['rateRange']))
    h.mac('rate 1.0055')
    j = next_sample()
    check(rate_from(j, 1.0055), 'however little it has been moved', str(j['status']['rateRange']))

    h.mac('rate 1.028')
    status, parsed = step(session, 'rate', 1, 1.028)
    status, parsed = step(session, 'rate', -1, parsed['status']['rate'])
    check(parsed['ok'] and near(parsed['status']['rate'], 1.028, 1e-9), 'a short step up to it is taken back by one down', repr(parsed['status']['rate']))
    status, parsed = step(session, 'rate', 1, parsed['status']['rate'])
    before = parsed['status']['rateTrack']
    h.mac('context track-20')
    s = fresh_status(after_mac=True)
    status, parsed = step(session, 'rate', -1, s['rate'])
    check(s['rateTrack'] == 'track-20' and near(s['rate'], 1.03, 1e-9) and parsed['ok'] and near(parsed['status']['rate'], 1.025, 1e-9), 'but not on another track, whatever its speed', repr((s['rateTrack'], s['rate'], parsed['status']['rate'])))
    h.mac('context %s' % before)
    h.mac('rate 1.0')
    check(any('volume 55.2% -> 57.2%' in line for line in h.log) and any('rate +0.0% -> +0.5%' in line for line in h.log), 'the log gives the volume and the speed in percent', str([line for line in h.log if '->' in line][:3]))

    print('guard rules: order')
    h.mac('context -')
    h.mac('volume %r' % base)

    ids0, key0, j = listing(after_mac=True)
    check(len(ids0) == 25 and len(key0) == 16, 'the state names the order of the list', key0)
    check(all(t['status'] == 0 for t in j['tracks']), 'every track is queued to begin with')

    status, parsed = move('nope', ids0[10], ids0[6], key0)
    check(parsed['reason'] == 'locked' and listing()[0] == ids0, 'a move without an unlock is refused', str(parsed.get('reason')))

    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = move(session, ids0[10], ids0[6], 'deadbeefdeadbeef')
    check(parsed['reason'] == 'stale' and listing()[0] == ids0, 'a move made against another order is refused', str(parsed.get('reason')))

    status, parsed = move(session, ids0[10], ids0[6], key0)
    ids1, key1, _ = listing()
    check(parsed['ok'] and ids1 == moved(ids0, ids0[10], ids0[6]), 'a track moves to just before another', str(parsed.get('reason')))
    check(key1 != key0 and parsed['status']['orderKey'] == key1, 'and the order has a new name')
    check(parsed['status']['undoCount'] == 1 and offer(parsed) == {'control': 'order', 'tracks': [ids0[10]]}, 'the move is on the undo list', str(parsed['status'].get('undo')))
    sent = state(revision=j['status']['tracksRevision'])
    check([t['id'] for t in sent.get('tracks', [])] == ids1, 'a page that has the list from before it is sent the new one', str(sent.get('tracks'))[:80])
    check('tracks' not in state(revision=sent['status']['tracksRevision']), 'but not one it has already')

    status, parsed = move(session, ids0[10], ids0[6], key0)
    check(parsed['reason'] == 'stale' and listing()[0] == ids1, 'the same move sent twice is refused', str(parsed.get('reason')))

    status, parsed = move(session, ids1[3], None, key1)
    ids2, key2, _ = listing()
    check(parsed['ok'] and ids2 == moved(ids1, ids1[3], None) and ids2[-1] == ids1[3], 'a track moves to the end', str(parsed.get('reason')))

    status, parsed = move(session, ids2[5], ids2[6], key2)
    check(parsed['reason'] == 'same' and listing()[0] == ids2, 'moving a track to where it is changes nothing', str(parsed.get('reason')))
    status, parsed = move(session, ids2[5], ids2[5], key2)
    check(parsed['reason'] == 'same', 'nor does moving it before itself', str(parsed.get('reason')))
    status, parsed = move(session, ids2[-1], None, key2)
    check(parsed['reason'] == 'same' and parsed['status']['undoCount'] == 2, 'nor the last track to the end', str(parsed.get('reason')))

    for body, label in [
        ({'session': session, 'tracks': ['no-such-track'], 'before': ids2[2], 'expect': key2}, 'unknown track'),
        ({'session': session, 'tracks': [ids2[4]], 'before': 'no-such-track', 'expect': key2}, 'unknown place'),
        ({'session': session, 'tracks': [12], 'before': ids2[2], 'expect': key2}, 'track as a number'),
        ({'session': session, 'tracks': ids2[4], 'before': ids2[2], 'expect': key2}, 'tracks not as a list'),
        ({'session': session, 'tracks': [], 'before': ids2[2], 'expect': key2}, 'no tracks in the list'),
        ({'session': session, 'tracks': [ids2[4], ids2[4]], 'before': ids2[2], 'expect': key2}, 'the same track twice'),
        ({'session': session, 'tracks': [ids2[4], ids2[6]], 'before': ids2[2], 'expect': key2}, 'tracks that are not neighbours'),
        ({'session': session, 'tracks': [ids2[5], ids2[4]], 'before': ids2[2], 'expect': key2}, 'neighbours given backwards'),
        ({'session': session, 'tracks': [ids2[4]], 'before': 7, 'expect': key2}, 'place as a number'),
        ({'session': session, 'tracks': [ids2[4]], 'before': ids2[2]}, 'no expected order'),
        ({'session': session, 'tracks': [ids2[4]], 'before': ids2[2], 'expect': 5}, 'expected order as a number'),
        ({'session': session, 'before': ids2[2], 'expect': key2}, 'no tracks'),
    ]:
        status, parsed = command('move', body)
        check(parsed['ok'] is False and parsed['reason'] == 'bad', 'bad move refused: ' + label, str(parsed.get('reason')))
    check(listing()[0] == ids2, 'and none of them moved anything')

    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and listing()[0] == ids1 and parsed['status']['orderKey'] == key1, 'undo puts the last moved track back')
    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and listing()[0] == ids0 and parsed['status']['orderKey'] == key0, 'and the one before it, exactly')
    status, parsed = command('undo', {'session': session})
    check(parsed['reason'] == 'nothing', 'then there is nothing left to undo')

    orders, key = [ids0], key0
    for track, before in [(ids0[20], ids0[2]), (ids0[4], ids0[22]), (ids0[2], None)]:
        status, parsed = move(session, track, before, key)
        orders.append(moved(orders[-1], track, before))
        key = parsed['status']['orderKey']
    check(listing()[0] == orders[-1] and parsed['status']['undoCount'] == 3, 'three moves in a row')
    for i in range(3):
        status, parsed = command('undo', {'session': session})
        check(parsed['ok'] and listing()[0] == orders[-2 - i], 'undo %d returns the order before the move' % (i + 1), str(parsed.get('reason')))
    check(parsed['status']['orderKey'] == key0 and nothing_to_undo(parsed), 'three undos return exactly to the start')

    print('guard rules: the Mac decides what may move')
    h.mac('play 3')
    ids, key, j = listing(after_mac=True)
    check([t['status'] for t in j['tracks'][:5]] == [2, 2, 2, 1, 0], 'three played, one playing, the rest queued', str([t['status'] for t in j['tracks'][:5]]))
    check(ids == ids0 and key == key0, 'which is not a change of order')
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = move(session, ids[1], ids[10], key)
    check(parsed['reason'] == 'refused', 'a played track cannot be moved', str(parsed.get('reason')))
    status, parsed = move(session, ids[3], ids[10], key)
    check(parsed['reason'] == 'refused', 'nor the playing one', str(parsed.get('reason')))
    status, parsed = move(session, ids[10], ids[3], key)
    check(parsed['reason'] == 'refused', 'nothing can be put ahead of the playing track', str(parsed.get('reason')))
    status, parsed = move(session, ids[10], ids[1], key)
    check(parsed['reason'] == 'refused' and listing()[0] == ids, 'or among the played ones', str(parsed.get('reason')))
    status, parsed = move(session, ids[10], ids[4], key)
    next_up, key_next, _ = listing()
    check(parsed['ok'] and next_up == moved(ids, ids[10], ids[4]) and next_up[4] == ids[10], 'a track can be made the next to play', str(parsed.get('reason')))

    h.mac('play 4')
    status, parsed = command('undo', {'session': session})
    check(parsed['reason'] == 'changed' and listing()[0] == next_up, 'a move is not undone once its track has started', str(parsed.get('reason')))
    check(parsed['status']['undoCount'] == 0, 'and it leaves the undo list')

    print('guard rules: the Mac wins the list')
    ids, key, _ = listing()
    status, parsed = move(session, ids[12], ids[8], key)
    check(parsed['ok'] and parsed['status']['undoCount'] == 1, 'a move to set up')
    h.mac('macmove 20 15')
    after_mac, key_mac, j = listing(after_mac=True)
    check(j['status']['undoCount'] == 0 and key_mac != parsed['status']['orderKey'], 'a rearrangement on the Mac clears the undo list for moves', str(j['status']['undoCount']))
    status, parsed = move(session, after_mac[18], after_mac[9], parsed['status']['orderKey'])
    check(parsed['reason'] == 'stale' and listing()[0] == after_mac, 'a move made against the old list is refused')
    status, parsed = move(session, after_mac[18], after_mac[9], key_mac)
    check(parsed['ok'], 'and one made against the new list works', str(parsed.get('reason')))
    h.mac('add')
    status, parsed = command('undo', {'session': session})
    check(parsed['reason'] == 'changed' and parsed['status']['undoCount'] == 0, 'a track added on the Mac is noticed even between samples', str(parsed.get('reason')))
    status, parsed = command('undo', {'session': session})
    check(parsed['reason'] == 'nothing', 'and after that there is nothing to undo', str(parsed.get('reason')))
    ids, key, _ = listing()
    check(len(ids) == 26, 'and the list has the new track')
    status, parsed = move(session, ids[-2], ids[-1], key)
    check(parsed['reason'] == 'same' and listing()[0] == ids, 'a track that is in front of the new one already stays where it is', str(parsed.get('reason')))

    status, parsed = move(session, ids[14], ids[10], key)
    held, key_held, _ = listing()
    h.mac('drag 1')
    status, parsed = move(session, held[16], held[11], key_held)
    check(parsed['reason'] == 'busy' and listing()[0] == held, 'no move while a drag is in the air on the Mac', str(parsed.get('reason')))
    status, parsed = command('undo', {'session': session})
    check(parsed['reason'] == 'busy' and parsed['status']['undoCount'] == 1, 'and no undo, but the undo list is kept', str((parsed.get('reason'), parsed['status']['undoCount'])))
    h.mac('drag 0')
    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and listing()[0] == ids, 'undo works again once the drag is over', str(parsed.get('reason')))
    h.mac('context -')

if wanted('list'):
    print('guard rules: a run of tracks')
    fresh()

    ids, key, j = listing(after_mac=True)
    line = statuses(j).index(0)       # the first track that has not been played
    check(statuses(j)[:line] == [2] * line and all(s == 0 for s in statuses(j)[line:]) and line >= 3, 'played tracks first, then queued ones', str(statuses(j)))

    status, parsed = command('unlock'); session = parsed['status']['session']
    run = ids[line + 6:line + 9]
    status, parsed = move(session, run, ids[line + 2], key)
    ids1, key1, _ = listing()
    check(parsed['ok'] and ids1 == moved(ids, run, ids[line + 2]), 'three tracks move up together', str(parsed.get('reason')))
    check(offer(parsed) == {'control': 'order', 'tracks': run} and parsed['status']['undoCount'] == 1, 'as one entry on the undo list', str(parsed['status'].get('undo')))
    check(ids1[line + 2:line + 5] == run, 'and keep their order')

    status, parsed = move(session, run, ids1[line + 5], key1)
    check(parsed['reason'] == 'same', 'a run moved to in front of the track after it stays put', str(parsed.get('reason')))
    status, parsed = move(session, run, run[1], key1)
    check(parsed['reason'] == 'same' and listing()[0] == ids1, 'and so does one moved to in front of one of its own', str(parsed.get('reason')))

    pair = ids1[line:line + 2]
    status, parsed = move(session, pair, None, key1)
    ids2, key2, _ = listing()
    check(parsed['ok'] and ids2 == moved(ids1, pair, None) and ids2[-2:] == pair, 'two tracks move down to the end', str(parsed.get('reason')))

    status, parsed = move(session, [run[1]], ids2[-2], key2)
    ids3, key3, _ = listing()
    check(parsed['ok'] and ids3 == moved(ids2, [run[1]], ids2[-2]), 'one of a run that moved can move again on its own')

    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and listing()[0] == ids2, 'undo puts it back among the others')
    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and listing()[0] == ids1, 'undo puts the pair back')
    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and listing()[0] == ids and parsed['status']['undoCount'] == 0, 'undo puts the run back: the first order exactly')

    status, parsed = move(session, [ids[line - 1], ids[line]], None, key)
    check(parsed['reason'] == 'refused' and listing()[0] == ids, 'a run with a played track in it does not move', str(parsed.get('reason')))

    # There is no track that these two could go back in front of.
    status, parsed = move(session, ids[-2:], ids[line + 3], key)
    check(parsed['ok'] and listing()[0] == moved(ids, ids[-2:], ids[line + 3]), 'the last two tracks move up', str(parsed.get('reason')))
    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and listing()[0] == ids and nothing_to_undo(parsed), 'undo makes them the last two again', str(parsed.get('reason')))
    status, parsed = command('lock', {'session': session})

    print('guard rules: what playing does to moves')
    fresh()
    status, parsed = command('unlock'); session = parsed['status']['session']
    ids, key, j = listing(after_mac=True)
    line = statuses(j).index(0)
    far = ids[line + 12:line + 14]
    status, parsed = move(session, far, ids[line + 8], key)
    after_far, key_far, _ = listing()
    h.mac('play %d' % line)
    j = state()
    j = next_sample()
    check(j['status']['undoCount'] == 1, 'a move further down the list outlives the start of another track', str(j['status']['undoCount']))
    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and listing()[0] == ids, 'and is undone exactly while that track plays', str(parsed.get('reason')))

    # Now a move whose tracks are overtaken: first the track it would go back in front of, then one of its own.
    ids, key, j = listing()
    line = statuses(j).index(0)
    status, parsed = move(session, [ids[line]], ids[line + 4], key)
    check(parsed['ok'] and parsed['status']['undoCount'] == 1, 'the next track is put off')
    h.mac('play %d' % line)      # what was behind it starts instead
    j = next_sample()
    check(j['status']['undoCount'] == 0, 'a move leaves the undo list when the track it sat in front of starts', str(j['status']['undoCount']))
    status, parsed = command('undo', {'session': session})
    check(parsed['reason'] == 'nothing', 'so there is nothing to undo', str(parsed.get('reason')))

    ids, key, j = listing()
    line = statuses(j).index(0)
    status, parsed = move(session, [ids[line + 5]], ids[line + 1], key)
    moved_one, key_one, _ = listing()
    status, parsed = move(session, [ids[line + 9]], None, key_one)
    check(parsed['ok'] and parsed['status']['undoCount'] == 2, 'two moves, the first of a track that is about to play')
    h.mac('play %d' % (line + 1))
    j = next_sample()
    check(j['status']['undoCount'] == 1, 'only the move whose track started leaves the undo list', str(j['status']['undoCount']))
    before_undo = listing()[0]
    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and listing()[0] == moved(before_undo, [ids[line + 9]], ids[line + 10]) and nothing_to_undo(parsed), 'undo takes that one back, and only that', str(parsed.get('reason')))
    h.mac('context -')
    status, parsed = command('lock', {'session': session})

    print('guard rules: marks')
    fresh()
    ids, key, j = listing(after_mac=True)
    line = statuses(j).index(0)
    first = ids[line]
    status, parsed = mark('nope', [first], True, [0])
    check(parsed['reason'] == 'locked', 'no marking without an unlock', str(parsed.get('reason')))
    status, parsed = command('unlock'); session = parsed['status']['session']

    for body, label in [
        ({'session': session, 'tracks': first, 'played': True, 'expect': [0]}, 'tracks not as a list'),
        ({'session': session, 'tracks': [], 'played': True, 'expect': []}, 'no tracks'),
        ({'session': session, 'tracks': [first, first], 'played': True, 'expect': [0, 0]}, 'the same track twice'),
        ({'session': session, 'tracks': [first], 'played': 1, 'expect': [0]}, 'played as a number'),
        ({'session': session, 'tracks': [first], 'played': 'yes', 'expect': [0]}, 'played as a word'),
        ({'session': session, 'tracks': [first], 'expect': [0]}, 'no played'),
        ({'session': session, 'tracks': [first], 'played': True}, 'no expected marks'),
        ({'session': session, 'tracks': [first], 'played': True, 'expect': [0, 0]}, 'too many expected marks'),
        ({'session': session, 'tracks': [first], 'played': True, 'expect': ['0']}, 'expected marks as words'),
        ({'session': session, 'tracks': [str(i) for i in range(501)], 'played': True, 'expect': [0] * 501}, 'more tracks than a list has'),
    ]:
        status, parsed = command('mark', body)
        check(status == 200 and parsed['reason'] == 'bad' and statuses(state()) == statuses(j), 'refused: ' + label, str((status, parsed.get('reason'))))

    status, parsed = mark(session, [first], True, [2])
    check(parsed['reason'] == 'stale', 'a mark that expects another mark is refused', str(parsed.get('reason')))
    status, parsed = mark(session, ['no-such-track'], True, [0])
    check(parsed['reason'] == 'stale', 'and so is one for a track that is not there', str(parsed.get('reason')))
    status, parsed = mark(session, [ids[line + 3]], True, [0])
    check(parsed['reason'] == 'refused' and statuses(state()) == statuses(j), 'a track further down the list cannot be marked as played', str(parsed.get('reason')))
    status, parsed = mark(session, [ids[line - 1]], True, [2])
    check(parsed['reason'] == 'refused', 'a played track cannot be marked as played', str(parsed.get('reason')))
    status, parsed = mark(session, [first], False, [0])
    check(parsed['reason'] == 'refused', 'nor one that has not played as not played', str(parsed.get('reason')))
    status, parsed = mark(session, [ids[0]], False, [2])
    check(parsed['reason'] == 'refused' and statuses(state()) == statuses(j), 'a played track with played ones after it cannot be unmarked', str(parsed.get('reason')))

    status, parsed = mark(session, [first], True, [0])
    j1 = state()
    check(parsed['ok'] and marks_of(j1, [first]) == [2] and statuses(j1).index(0) == line + 1, 'the next track is marked as played', str(parsed.get('reason')))
    check(offer(parsed) == {'control': 'marks', 'tracks': [first], 'played': True}, 'and that is on the undo list', str(parsed['status'].get('undo')))
    check(j1['status']['toStart'] == ids[line + 1], 'so Play would start with the one after it')
    check(j1['status']['orderKey'] == key, 'which is not a change of order')

    last_two = ids[line - 1:line + 1]
    status, parsed = mark(session, last_two, False, [2, 2])
    j2 = state()
    check(parsed['ok'] and marks_of(j2, last_two) == [0, 0] and j2['status']['toStart'] == ids[line - 1], 'the last two played tracks are marked as not played', str(parsed.get('reason')))
    check(parsed['status']['undoCount'] == 2 and parsed['status']['undo']['played'] is False, 'a second entry')

    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and statuses(state()) == statuses(j1), 'undo marks the two as played again', str(parsed.get('reason')))
    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and statuses(state()) == statuses(j) and parsed['status']['undoCount'] == 0, 'undo unmarks the first: the marks as they were', str(parsed.get('reason')))

    # The Mac marks a track: what the phone marked is the Mac's from then on.
    fresh()
    status, parsed = command('unlock'); session = parsed['status']['session']
    ids, key, j = listing()
    line = statuses(j).index(0)
    first = ids[line]
    status, parsed = mark(session, [first], True, [0])
    status, parsed = move(session, [ids[line + 6]], ids[line + 2], key)
    check(parsed['ok'] and parsed['status']['undoCount'] == 2, 'a mark and then a move')
    h.mac('macmark %d 0' % (line - 1))
    j = next_sample()
    check(j['status']['undo']['control'] == 'order' and j['status']['undoCount'] == 1, 'a mark made on the Mac leaves the later move on the undo list', str(j['status'].get('undo')))
    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and listing()[0] == ids, 'and that move is undone')
    status, parsed = command('undo', {'session': session})
    check(parsed['reason'] == 'nothing' and marks_of(state(), [first]) == [2], 'but the mark from before it is not', str(parsed.get('reason')))

    # A mark leaves the order alone, so a move made before it can be undone when it no longer can.
    fresh()
    status, parsed = command('unlock'); session = parsed['status']['session']
    ids, key, j = listing()
    line = statuses(j).index(0)
    status, parsed = move(session, [ids[line + 6]], ids[line + 2], key)
    order_x, key_x, _ = listing()
    status, parsed = mark(session, [order_x[line]], True, [0])
    check(parsed['ok'] and parsed['status']['undoCount'] == 2, 'a move and then a mark', str(parsed.get('reason')))
    h.mac('macmark %d 0' % (line - 1))
    j = next_sample()
    check(j['status']['undoCount'] == 1 and j['status']['undo']['tracks'] == [ids[line + 6]], 'a mark made on the Mac ends the mark, and leaves the move', str(j['status'].get('undo')))
    before = statuses(j)
    status, parsed = command('undo', {'session': session})
    j = next_sample()
    check(parsed['ok'] and listing()[0] == ids and sorted(statuses(j)) == sorted(before) and 'undo' not in j['status'], 'which can still be undone, and is then all there was', str(parsed.get('reason')))

    # As an evening would have it: tracks moved, the music stopped, the stopped track put back in
    # line, and Play.
    fresh()
    status, parsed = command('unlock'); session = parsed['status']['session']
    ids, key, j = listing()
    line = statuses(j).index(0)
    status, parsed = move(session, [ids[line + 6]], ids[line + 2], key)
    order_x, key_x, _ = listing()
    status, parsed = mark(session, [order_x[line - 1]], False, [2])
    h.mac('play %d' % (line - 1))
    j = next_sample()
    check(j['status']['undoCount'] == 1 and j['status']['undo']['control'] == 'order', 'a mark stands once the music plays, and the move before it can still be undone', str(j['status'].get('undo')))
    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and listing()[0] == ids, 'and is', str(parsed.get('reason')))
    h.mac('context -')

    # Playing.
    fresh()
    status, parsed = command('unlock'); session = parsed['status']['session']
    ids, key, j = listing()
    line = statuses(j).index(0)
    status, parsed = mark(session, [ids[line]], True, [0])
    check(parsed['ok'] and parsed['status']['undoCount'] == 1, 'a mark made at a standstill')
    h.mac('play %d' % (line + 1))
    j = next_sample()
    check(j['status']['undoCount'] == 0, 'leaves the undo list once a track plays', str(j['status'].get('undo')))
    status, parsed = mark(session, [ids[line + 2]], True, [0])
    check(parsed['reason'] == 'playing' and marks_of(state(), [ids[line + 2]]) == [0], 'nothing is marked while a track plays', str(parsed.get('reason')))
    h.mac('context -')
    next_sample()
    status, parsed = mark(session, [ids[line + 1]], True, [0])
    check(parsed['ok'] and parsed['status']['undoCount'] == 1, 'another mark, with the track stopped', str(parsed.get('reason')))
    h.mac('context trackA')
    j = next_sample()
    check(nothing_to_undo(j), 'ends as well when the track that plays is none of the list', str(j['status'].get('undo')))
    h.mac('context -')
    status, parsed = command('lock', {'session': session})

    print('guard rules: play and stop')
    fresh()
    h.mac('volume 0.7')
    ids, key, j = listing(after_mac=True)
    line = statuses(j).index(0)
    check(j['status']['toStart'] == ids[line] and j['status']['toStop'] is None, 'the state names the track Play would start', str((j['status'].get('toStart'), j['status'].get('toStop'))))
    check('elapsed' not in j['status'] and 'remaining' not in j['status'], 'and has no clock with nothing playing')
    status, parsed = command('play', {'session': 'nope', 'expect': ids[line]})
    check(parsed['reason'] == 'locked' and state()['status']['toStop'] is None, 'no Play without an unlock')
    status, parsed = command('unlock'); session = parsed['status']['session']

    for name in ('play', 'stop'):
        for body, label in [({'session': session}, 'no expected track'), ({'session': session, 'expect': 4}, 'expected track as a number'), ({'session': session, 'expect': None}, 'expected track as nothing')]:
            status, parsed = command(name, body)
            check(status == 200 and parsed['reason'] == 'bad' and parsed['status']['toStop'] is None, 'refused: %s with %s' % (name, label), str((status, parsed.get('reason'))))

    status, parsed = command('play', {'session': session, 'expect': ids[line + 1]})
    check(parsed['reason'] == 'stale' and parsed['status']['toStop'] is None, 'Play for a track that is not the next one is refused', str(parsed.get('reason')))
    status, parsed = command('stop', {'session': session, 'expect': ids[line]})
    check(parsed['reason'] == 'stale', 'Stop with nothing playing is refused', str(parsed.get('reason')))

    status, parsed = command('play', {'session': session, 'expect': ids[line]})
    j = state()
    check(parsed['ok'] and parsed['status']['toStop'] == ids[line] and parsed['status']['toStart'] is None and marks_of(j, [ids[line]]) == [1], 'Play starts the next track', str(parsed.get('reason')))
    check(parsed['status']['playing'] is True and parsed['status']['rateAvailable'] is True, 'and the state shows it playing')
    length = parsed['status']['remaining']
    check(parsed['status']['elapsed'] == 0 and length > 60, 'from its beginning', str((parsed['status']['elapsed'], length)))
    h.mac('elapsed 40.5')
    s = fresh_status(after_mac=True)
    check(s['elapsed'] == 40.5 and s['remaining'] == length - 40.5, 'with how much of it has been played and is left', str((s.get('elapsed'), s.get('remaining'), length)))
    h.mac('elapsed -3')
    s = fresh_status(after_mac=True)
    check(s['elapsed'] == -3 and s['remaining'] == length, 'all of it, in the gap before it', str((s.get('elapsed'), s.get('remaining'), length)))
    check(nothing_to_undo(parsed), 'which is not something to undo')
    status, parsed = command('play', {'session': session, 'expect': ids[line + 1]})
    check(parsed['reason'] == 'stale' and parsed['status']['toStop'] == ids[line], 'Play while a track plays is refused', str(parsed.get('reason')))

    status, parsed = command('stop', {'session': session, 'expect': ids[line + 1]})
    check(parsed['reason'] == 'stale' and parsed['status']['toStop'] == ids[line], 'Stop for another track than the one playing is refused', str(parsed.get('reason')))
    status, parsed = command('stop', {'session': session, 'expect': ids[line]})
    check(parsed['ok'] and parsed['status']['toStop'] == ids[line], 'Stop begins a fade', str(parsed.get('reason')))
    status, parsed = command('stop', {'session': session, 'expect': ids[line]})
    check(parsed['ok'], 'a second Stop during the fade is harmless', str(parsed.get('reason')))
    status, parsed = step(session, 'volume', 1, 0.7)
    check(parsed['reason'] == 'busy', 'the volume is left to the fade', str(parsed.get('reason')))
    time.sleep(1.0)
    j = state()
    check(j['status']['toStop'] is None and j['status']['playing'] is False and marks_of(j, [ids[line]]) == [2], 'and then the music has stopped', str(j['status'].get('toStop')))
    check(j['status']['toStart'] == ids[line + 1] and near(j['status']['volume'], 0.7), 'with the next track ready and the volume where it was')

    # Stopped by mistake: mark it as not played and start it again.
    status, parsed = mark(session, [ids[line]], False, [2])
    check(parsed['ok'] and parsed['status']['toStart'] == ids[line], 'a stopped track can be marked as not played', str(parsed.get('reason')))
    status, parsed = command('play', {'session': session, 'expect': ids[line]})
    check(parsed['ok'] and parsed['status']['toStop'] == ids[line], 'and started again', str(parsed.get('reason')))
    h.mac('context -')

    h.mac('issue 1')
    j = next_sample()
    check(j['status']['toStart'] is None and j['status']['issue'] == 1, 'with a problem on the output there is nothing to start')
    status, parsed = command('play', {'session': session, 'expect': ids[line]})
    check(parsed['reason'] == 'unavailable' and parsed['status']['toStop'] is None, 'and Play is refused', str(parsed.get('reason')))
    h.mac('issue 0')
    status, parsed = command('lock', {'session': session})

if wanted('equalizer'):
    print('guard rules: the equalizer')
    fresh()

    s = fresh_status(after_mac=True)
    eq = s['eq']
    check(eq['name'] == 'Equalize 2' and [b['n'] for b in eq['bands']] == [4, 2, 3], 'the state carries the equalizer, its bands from the lowest up', str(eq.get('bands')))
    check(set(eq['gains']) == {'gain4', 'gain2', 'master'} and set(eq['frequencies']) == {'frequency4', 'frequency2', 'frequency3'} and set(eq['switches']) == set(BANDS), 'and the settings a phone may change', str((eq['gains'], eq['frequencies'], eq['switches'])))
    check([b.get('gain') for b in eq['bands']] == ['gain4', 'gain2', None] and [b.get('frequency') for b in eq['bands']] == ['frequency4', 'frequency2', 'frequency3'], 'a band that has no gain offers none, and each names its frequency')
    hz = dict(eq['frequencies'])
    check(abs(hz['frequency4'] - 88.6) < 0.01 and abs(hz['frequency2'] - 1069.6) < 0.01 and abs(hz['frequency3'] - 18334.8) < 0.1, 'frequencies are in hertz', str(hz))
    check(all(v is False for v in eq['switches'].values()) and eq['off'] is False, 'switches are true or false')
    check('ranges' not in eq and eq['restore'] == [], 'nothing about spans while locked, and no band to switch back on')
    gains = dict(eq['gains'])
    master = gains['master']
    check(eq_near(master, 0.2) and master != 0.2 and gains['gain4'] == 0, 'a gain is the number the plug-in holds, not the round one', repr(master))
    check(s['limits']['eqStepDecibels'] == 0.5 and s['limits']['eqSpanDecibels'] == 3 and s['limits']['eqLimitDecibels'] == 12, 'the limits are in the state')

    # The harness has its own copy of what RemoteManager.m sets, and the state hands both on.
    app = {}
    for name, number in re.findall(r'static const double s((?:Volume|Rate|Equalizer)\w+)\s*=\s*([0-9./ ]+);', app_source()):
        parts = [float(part) for part in number.split('/')]
        app[(name[0].lower() + name[1:]).replace('equalizer', 'eq')] = parts[0] / parts[1] if len(parts) > 1 else parts[0]
    app['unlockDuration'] = float(re.search(r'static const NSTimeInterval sUnlockDuration = ([0-9.]+);', app_source())[1])
    check(len(app) == 11 and {name: s['limits'].get(name) for name in app} == app, 'and are the ones the app sets', str({name: (app[name], s['limits'].get(name)) for name in app if app[name] != s['limits'].get(name)}))

    status, parsed = eq_step('nope', 'gain4', 1, 0)
    check(parsed['reason'] == 'locked' and parsed['status']['eq'] == eq, 'no step of a gain without an unlock')
    status, parsed = eq_switch('nope', BANDS, True, [False, False, False])
    check(parsed['reason'] == 'locked' and parsed['status']['eq'] == eq, 'and no switching of bands')

    status, parsed = command('unlock'); session = parsed['status']['session']
    eq = parsed['status']['eq']
    ranges = eq['ranges']
    check(set(ranges) == {'gain4', 'gain2', 'master', 'frequency4', 'frequency2', 'frequency3'} and ranges['gain4'] == [-3, 3] and eq_near(ranges['master'][0], master - 3) and eq_near(ranges['master'][1], master + 3), 'an unlock gives each gain a span of its own', str(ranges))
    check(hz_near(ranges['frequency4'][0], hz['frequency4'] / 2) and hz_near(ranges['frequency4'][1], hz['frequency4'] * 2), 'and each frequency an octave either way', str(ranges['frequency4']))
    check(hz_near(ranges['frequency3'][0], hz['frequency3'] / 2) and hz_near(ranges['frequency3'][1], 20000), 'but none past 20 kHz', str(ranges['frequency3']))

    for body, label in [
        ({'control': 'eq', 'direction': 1, 'expect': 0}, 'no setting'),
        ({'control': 'eq', 'setting': 4, 'direction': 1, 'expect': 0}, 'a setting that is a number'),
        ({'control': 'eq', 'setting': '', 'direction': 1, 'expect': 0}, 'an empty setting'),
        ({'control': 'eq', 'setting': 'g' * 65, 'direction': 1, 'expect': 0}, 'an overlong setting'),
        ({'control': 'eq', 'setting': ['gain4'], 'direction': 1, 'expect': 0}, 'a setting that is a list'),
        ({'control': 'eq', 'setting': 'gain4', 'direction': 2, 'expect': 0}, 'a step of two'),
        ({'control': 'eq', 'setting': 'gain4', 'direction': 0.5, 'expect': 0}, 'half a step'),
        ({'control': 'eq', 'setting': 'gain4', 'direction': 1}, 'no expected value'),
        ({'control': 'eq', 'setting': 'gain4', 'direction': 1, 'expect': '0'}, 'an expected value in quotes'),
        ({'control': 'equalizer', 'setting': 'gain4', 'direction': 1, 'expect': 0}, 'an unknown control'),
    ]:
        body['session'] = session
        status, parsed = command('step', body)
        check(status == 200 and parsed['reason'] == 'bad' and parsed['status']['eq'] == eq, 'refused: ' + label, str((status, parsed.get('reason'))))

    for setting, label in [('gain3', 'a band that has no gain'), ('gain1', 'a band that is not in use'), ('frequency1', 'the frequency of a band that is not in use'), ('bypass4', 'a switch'), ('Phase mode', 'a setting of the plug-in a phone is not offered'), ('volume', 'something that is not the equalizer\'s')]:
        status, parsed = eq_step(session, setting, 1, 0)
        check(parsed['reason'] == 'stale' and parsed['status']['eq'] == eq, 'no step of ' + label, str(parsed.get('reason')))

    status, parsed = eq_step(session, 'gain4', 1, 0.5)
    check(parsed['reason'] == 'stale' and parsed['status']['eq'] == eq, 'a step from a value the gain does not have is refused', str(parsed.get('reason')))

    status, parsed = eq_step(session, 'gain4', 1, 0)
    first = parsed['status']['eq']['gains']['gain4']
    check(parsed['ok'] and eq_near(first, 0.5), 'a tap is half a decibel', repr(first))
    check(parsed['status']['eq'] == dict(eq, gains=dict(gains, gain4=first)), 'and moves nothing else, nor the spans', str(parsed['status']['eq']))
    check(nothing_to_undo(parsed), 'and is not something to undo', str(parsed['status'].get('undo')))

    status, parsed = eq_step(session, 'gain4', 1, 0)
    check(parsed['reason'] == 'stale' and parsed['status']['eq']['gains']['gain4'] == first, 'the same tap sent twice is refused the second time', str(parsed.get('reason')))

    value = first
    for i in range(5):
        status, parsed = eq_step(session, 'gain4', 1, value)
        value = parsed['status']['eq']['gains']['gain4']
    check(parsed['ok'] and eq_near(value, 3.0), 'six taps reach the edge of the span', repr(value))
    status, parsed = eq_step(session, 'gain4', 1, value)
    check(parsed['reason'] == 'limit' and parsed['status']['eq']['gains']['gain4'] == value, 'and a seventh goes no further', str(parsed.get('reason')))
    status, parsed = eq_step(session, 'master', 1, master)
    check(parsed['ok'] and eq_near(parsed['status']['eq']['gains']['master'], master + 0.5), 'another gain still has all of its own span', str(parsed.get('reason')))
    status, parsed = eq_step(session, 'master', -1, parsed['status']['eq']['gains']['master'])
    check(parsed['ok'] and eq_near(parsed['status']['eq']['gains']['master'], master), 'a tap the other way takes a tap back', repr(parsed['status']['eq']['gains']['master']))
    for i in range(12):
        status, parsed = eq_step(session, 'gain4', -1, value)
        value = parsed['status']['eq']['gains']['gain4']
    check(parsed['ok'] and eq_near(value, -3.0), 'twelve taps down reach the other edge', repr(value))
    status, parsed = eq_step(session, 'gain4', -1, value)
    check(parsed['reason'] == 'limit' and nothing_to_undo(parsed), 'and all of them leave nothing to undo', str((parsed.get('reason'), parsed['status'].get('undo'))))

    # Nothing adds up over an evening of taps.
    value = 0
    for i in range(40):
        status, parsed = eq_step(session, 'gain2', 1 if (i % 4) < 2 else -1, value)
        value = parsed['status']['eq']['gains']['gain2']
    check(parsed['ok'] and eq_near(value, 0.0) and parsed['status']['eq']['ranges']['gain2'] == [-3, 3], 'forty taps up and down end where they began', repr(value))

    # The Mac wins, one setting at a time.
    status, parsed = eq_step(session, 'gain2', -1, value)
    check(parsed['ok'] and eq_near(parsed['status']['eq']['gains']['gain2'], -0.5), 'a tap down on another band')
    h.mac('eq gain4 6')
    s = fresh_status(after_mac=True)
    check(eq_near(s['eq']['gains']['gain4'], 6.0) and eq_near(s['eq']['ranges']['gain4'][0], 3.0) and eq_near(s['eq']['ranges']['gain4'][1], 9.0), 'a gain set on the Mac is measured from where the Mac put it', str(s['eq']['ranges']['gain4']))
    check(s['eq']['ranges']['gain2'] == [-3, 3], 'and only that one: another keeps the span it had', str(s['eq']['ranges']['gain2']))

    # Changed on the Mac since the page last looked.
    value = s['eq']['gains']['gain4']
    h.mac('eq gain4 -5')
    status, parsed = eq_step(session, 'gain4', 1, value)
    check(parsed['reason'] == 'stale' and eq_near(parsed['status']['eq']['gains']['gain4'], -5.0), 'a tap that the Mac has overtaken changes nothing', str(parsed.get('reason')))
    h.mac('eq gain4 4')
    status, parsed = eq_step(session, 'gain4', 1, 4)
    check(parsed['ok'] and eq_near(parsed['status']['eq']['gains']['gain4'], 4.5) and eq_near(parsed['status']['eq']['ranges']['gain4'][0], 1.0), 'one from where the Mac put it goes through, measured from there, also between two looks', str((parsed.get('reason'), parsed['status']['eq']['ranges']['gain4'])))

    value = parsed['status']['eq']['gains']['gain4']
    h.mac('eq gain4 -6')
    next_sample()
    h.mac('eq gain4 %r' % value)
    s = fresh_status(after_mac=True)
    check(eq_near(s['eq']['ranges']['gain4'][0], value - 3) and eq_near(s['eq']['ranges']['gain4'][1], value + 3), 'one moved away on the Mac and back is measured from where it is', str(s['eq']['ranges']['gain4']))
    h.mac('eq gain4 0')
    h.mac('eq gain2 0')

    # Never further from zero than the limit, wherever the Mac leaves a gain.
    h.mac('eq gain2 11')
    s = fresh_status(after_mac=True)
    check(eq_near(s['eq']['ranges']['gain2'][0], 8.0) and s['eq']['ranges']['gain2'][1] == 12, 'near the limit the span ends at the limit', str(s['eq']['ranges']['gain2']))
    value = s['eq']['gains']['gain2']
    status, parsed = eq_step(session, 'gain2', 1, value)
    status, parsed = eq_step(session, 'gain2', 1, parsed['status']['eq']['gains']['gain2'])
    value = parsed['status']['eq']['gains']['gain2']
    check(parsed['ok'] and eq_near(value, 12.0), 'which can be reached')
    status, parsed = eq_step(session, 'gain2', 1, value)
    check(parsed['reason'] == 'limit' and parsed['status']['eq']['gains']['gain2'] == value, 'and not passed', str(parsed.get('reason')))
    h.mac('eq gain2 -20')
    s = fresh_status(after_mac=True)
    check(eq_near(s['eq']['ranges']['gain2'][0], -20.0) and eq_near(s['eq']['ranges']['gain2'][1], -17.0), 'a gain the Mac has put beyond the limit can only come back towards it', str(s['eq']['ranges']['gain2']))
    status, parsed = eq_step(session, 'gain2', -1, s['eq']['gains']['gain2'])
    check(parsed['reason'] == 'limit', 'so no step further out', str(parsed.get('reason')))
    status, parsed = eq_step(session, 'gain2', 1, s['eq']['gains']['gain2'])
    check(parsed['ok'] and eq_near(parsed['status']['eq']['gains']['gain2'], -19.5), 'and a step back in', str(parsed.get('reason')))
    h.mac('eq gain2 0')
    next_sample()

    # A new unlock measures again.
    status, parsed = eq_step(session, 'gain4', 1, 0)
    status, parsed = eq_step(session, 'gain4', 1, parsed['status']['eq']['gains']['gain4'])
    status, parsed = command('lock', {'session': session})
    status, parsed = eq_step(session, 'gain4', 1, parsed['status']['eq']['gains']['gain4'])
    check(parsed['reason'] == 'locked', 'locked again, no step')
    status, parsed = command('unlock'); session = parsed['status']['session']
    check(eq_near(parsed['status']['eq']['ranges']['gain4'][0], -2.0) and eq_near(parsed['status']['eq']['ranges']['gain4'][1], 4.0), 'a new unlock measures from where it finds the gain', str(parsed['status']['eq']['ranges']['gain4']))
    value = parsed['status']['eq']['gains']['gain4']
    for i in range(6):
        status, parsed = eq_step(session, 'gain4', 1, value)
        value = parsed['status']['eq']['gains']['gain4']
    check(parsed['ok'] and eq_near(value, 4.0), 'so two unlocks reach further than one')
    status, parsed = eq_step(session, 'gain4', 1, value)
    check(parsed['reason'] == 'limit', 'each as far as one can and no further', str(parsed.get('reason')))

    print('guard rules: the equalizer\'s bands')
    fresh()
    status, parsed = command('unlock'); session = parsed['status']['session']
    eq = parsed['status']['eq']
    for body, label in [
        ({'off': True, 'expect': [False]}, 'no bands'),
        ({'bands': [], 'off': True, 'expect': []}, 'an empty list of bands'),
        ({'bands': 'bypass4', 'off': True, 'expect': [False]}, 'bands that are not a list'),
        ({'bands': ['bypass4', 'bypass4'], 'off': True, 'expect': [False, False]}, 'the same band twice'),
        ({'bands': ['bypass4', 4], 'off': True, 'expect': [False, False]}, 'a band that is a number'),
        ({'bands': ['bypass4'], 'expect': [False]}, 'no word on whether off or on'),
        ({'bands': ['bypass4'], 'off': 1, 'expect': [False]}, 'off as a number'),
        ({'bands': ['bypass4'], 'off': 'true', 'expect': [False]}, 'off in quotes'),
        ({'bands': ['bypass4'], 'off': True}, 'no expectations'),
        ({'bands': ['bypass4'], 'off': True, 'expect': False}, 'expectations that are not a list'),
        ({'bands': ['bypass4'], 'off': True, 'expect': [False, False]}, 'too many expectations'),
        ({'bands': ['bypass4', 'bypass2'], 'off': True, 'expect': [False]}, 'too few expectations'),
        ({'bands': ['bypass4'], 'off': True, 'expect': [0]}, 'an expectation as a number'),
    ]:
        body['session'] = session
        status, parsed = command('bypass', body)
        check(status == 200 and parsed['reason'] == 'bad' and parsed['status']['eq'] == eq, 'refused: switching with ' + label, str((status, parsed.get('reason'))))

    for bands, expect, label in [(['bypass1'], [False], 'a band that is not in use'), (['gain4'], [False], 'a gain'), (['bypass4', 'nope'], [False, False], 'a band that does not exist')]:
        status, parsed = eq_switch(session, bands, True, expect)
        check(parsed['reason'] == 'stale' and parsed['status']['eq'] == eq, 'no switching of ' + label, str(parsed.get('reason')))
    status, parsed = eq_switch(session, BANDS, True, [False, True, False])
    check(parsed['reason'] == 'stale' and parsed['status']['eq'] == eq, 'nor of bands the page was showing some other way', str(parsed.get('reason')))
    status, parsed = eq_switch(session, BANDS, False, [False, False, False])
    check(parsed['reason'] == 'same' and parsed['status']['eq'] == eq, 'bands that are on already are left alone', str(parsed.get('reason')))

    status, parsed = eq_switch(session, BANDS, True, [False, False, False])
    check(parsed['ok'] and all(parsed['status']['eq']['switches'][b] is True for b in BANDS), 'every band switched off in one go', str(parsed.get('reason')))
    check(parsed['status']['eq']['restore'] == sorted(BANDS), 'and remembered as the phone\'s to switch back on', str(parsed['status']['eq']['restore']))
    check(nothing_to_undo(parsed), 'but not something to undo', str(parsed['status'].get('undo')))
    check(all(parsed['status']['eq'][lot] == eq[lot] for lot in ('gains', 'frequencies', 'ranges')), 'the gains and the frequencies are untouched')
    status, parsed = eq_switch(session, BANDS, True, [False, False, False])
    check(parsed['reason'] == 'stale' and all(parsed['status']['eq']['switches'].values()), 'the same switch sent twice is refused the second time', str(parsed.get('reason')))
    status, parsed = eq_switch(session, BANDS, False, [True, True, True])
    check(parsed['ok'] and parsed['status']['eq'] == eq, 'and switched back on, all is as it was', str(parsed.get('reason')))

    # What the phone switched off is the phone's to switch back on; what the Mac did is the Mac's.
    h.mac('eq bypass3 1')
    s = fresh_status(after_mac=True)
    check(s['eq']['switches'] == {'bypass4': False, 'bypass2': False, 'bypass3': True} and s['eq']['restore'] == [], 'a band switched off on the Mac is not the phone\'s to restore', str(s['eq']['restore']))
    status, parsed = eq_switch(session, BANDS, True, [False, False, True])
    check(parsed['ok'] and all(parsed['status']['eq']['switches'].values()) and parsed['status']['eq']['restore'] == ['bypass2', 'bypass4'], 'the rest switched off: only those are remembered', str(parsed['status']['eq']['restore']))
    status, parsed = command('lock', {'session': session})
    status, parsed = command('unlock'); session = parsed['status']['session']
    check(parsed['status']['eq']['restore'] == ['bypass2', 'bypass4'], 'what a phone switched off is still its own to restore after a lock', str(parsed['status']['eq']['restore']))
    status, parsed = eq_switch(session, ['bypass3'], False, [True])
    check(parsed['ok'] and parsed['status']['eq']['switches'] == {'bypass4': True, 'bypass2': True, 'bypass3': False} and parsed['status']['eq']['restore'] == ['bypass2', 'bypass4'], 'the Mac\'s band switched on, the phone\'s still off', str((parsed['status']['eq']['switches'], parsed['status']['eq']['restore'])))
    h.mac('eq bypass2 0')
    s = fresh_status(after_mac=True)
    check(s['eq']['switches']['bypass4'] is True and s['eq']['restore'] == ['bypass4'], 'a band the Mac switches back on is forgotten, and the other is not', str(s['eq']['restore']))
    status, parsed = eq_switch(session, ['bypass4'], False, [True])
    check(parsed['ok'] and not any(parsed['status']['eq']['switches'].values()) and parsed['status']['eq']['restore'] == [], 'the one that is left can be switched back on', str(parsed['status']['eq']['restore']))

    for band in BANDS: h.mac('eq %s 1' % band)
    next_sample()
    status, parsed = eq_switch(session, BANDS, False, [True] * 3)
    check(parsed['ok'] and not any(parsed['status']['eq']['switches'].values()), 'bands the Mac switched off can be switched on when asked for', str(parsed.get('reason')))
    status, parsed = eq_switch(session, ['bypass2'], True, [False])
    check(parsed['ok'] and parsed['status']['eq']['restore'] == ['bypass2'], 'and one of them that the phone then switches off is the phone\'s', str(parsed['status']['eq']['restore']))

    # Switched back on by the Mac since the last look, and off again by the phone.
    h.mac('eq bypass2 0')
    status, parsed = eq_switch(session, ['bypass2'], True, [False])
    check(parsed['ok'] and parsed['status']['eq']['switches']['bypass2'] is True and parsed['status']['eq']['restore'] == ['bypass2'], 'what the Mac did between two looks is no reason not to switch', str((parsed.get('reason'), parsed['status']['eq']['switches'])))

    print('guard rules: the equalizer\'s frequencies')

    # A frequency is stepped as a gain is, but in octaves: a sixth of one to a tap.
    fresh()
    status, parsed = command('unlock'); session = parsed['status']['session']
    eq = parsed['status']['eq']
    f0 = hz['frequency4']

    for expect, label in [(0, 'nought'), (-88.6, 'a frequency below nought'), (f0 * 1.001, 'a frequency it does not have'), (math.log2(f0), 'octaves in place of hertz')]:
        status, parsed = eq_step(session, 'frequency4', 1, expect)
        check(parsed['reason'] == 'stale' and parsed['status']['eq'] == eq, 'no step from ' + label, str(parsed.get('reason')))

    status, parsed = eq_step(session, 'frequency4', 1, f0)
    f1 = parsed['status']['eq']['frequencies']['frequency4']
    check(parsed['ok'] and hz_near(f1, f0 * SIXTH), 'a tap up is a sixth of an octave', repr(f1))
    check(parsed['status']['eq'] == dict(eq, frequencies=dict(hz, frequency4=f1)), 'and moves nothing else, nor the spans', str(parsed['status']['eq']))
    check(nothing_to_undo(parsed), 'and is not something to undo either', str(parsed['status'].get('undo')))
    status, parsed = eq_step(session, 'frequency4', 1, f0)
    check(parsed['reason'] == 'stale' and parsed['status']['eq']['frequencies']['frequency4'] == f1, 'the same tap sent twice is refused the second time', str(parsed.get('reason')))

    value = f1
    for i in range(5):
        status, parsed = eq_step(session, 'frequency4', 1, value)
        value = parsed['status']['eq']['frequencies']['frequency4']
    check(parsed['ok'] and hz_near(value, f0 * 2), 'six taps are an octave', repr(value / f0))
    status, parsed = eq_step(session, 'frequency4', 1, value)
    check(parsed['reason'] == 'limit' and parsed['status']['eq']['frequencies']['frequency4'] == value, 'and a seventh goes no further', str(parsed.get('reason')))
    status, parsed = eq_step(session, 'frequency4', -1, value)
    value = parsed['status']['eq']['frequencies']['frequency4']
    check(parsed['ok'] and hz_near(value, f0 * 2 / SIXTH), 'a tap down takes one back', repr(value / f0))
    for i in range(5):
        status, parsed = eq_step(session, 'frequency4', -1, value)
        value = parsed['status']['eq']['frequencies']['frequency4']
    check(parsed['ok'] and hz_near(value, f0), 'and five more take back the rest', repr((value, f0)))

    status, parsed = eq_step(session, 'frequency3', 1, hz['frequency3'])
    check(parsed['ok'] and hz_near(parsed['status']['eq']['frequencies']['frequency3'], 20000), 'the last tap before the top is a short one', str(parsed['status']['eq']['frequencies']['frequency3']))
    status, parsed = eq_step(session, 'frequency3', 1, parsed['status']['eq']['frequencies']['frequency3'])
    check(parsed['reason'] == 'limit', 'and the top is the top', str(parsed.get('reason')))
    h.mac('eq frequency3 15000')
    next_sample()
    h.mac('eq frequency3 20000')
    s = fresh_status(after_mac=True)
    status, parsed = eq_step(session, 'frequency3', -1, s['eq']['frequencies']['frequency3'])
    check(parsed['ok'] and hz_near(parsed['status']['eq']['frequencies']['frequency3'], 20000 / SIXTH), 'where the Mac has put it since, a tap down is a whole one', str(parsed['status']['eq']['frequencies']['frequency3']))

    # One band past another: the state lists them from the lowest up as they then are.
    h.mac('eq frequency4 1000')
    s = fresh_status(after_mac=True)
    v = s['eq']['frequencies']['frequency4']
    check(hz_near(s['eq']['ranges']['frequency4'][0], 500) and hz_near(s['eq']['ranges']['frequency4'][1], 2000), 'a frequency set on the Mac is measured from where the Mac put it', str(s['eq']['ranges']['frequency4']))
    h.mac('eq frequency4 1000.5')
    status, parsed = eq_step(session, 'frequency4', 1, v)
    check(parsed['reason'] == 'stale' and hz_near(parsed['status']['eq']['ranges']['frequency4'][0], 500.25), 'a nudge of half a hertz on the Mac is noticed as any other', str((parsed.get('reason'), parsed['status']['eq']['ranges']['frequency4'])))
    status, parsed = eq_step(session, 'frequency4', 1, parsed['status']['eq']['frequencies']['frequency4'])
    check(parsed['ok'] and [b['n'] for b in parsed['status']['eq']['bands']] == [2, 4, 3], 'a band stepped past another changes places with it in the state', str([b['n'] for b in parsed['status']['eq']['bands']]))

    # Found beyond the ends, it can only be brought back.
    h.mac('eq frequency3 30000')
    s = fresh_status(after_mac=True)
    v = s['eq']['frequencies']['frequency3']
    check(hz_near(s['eq']['ranges']['frequency3'][1], 30000) and hz_near(s['eq']['ranges']['frequency3'][0], 15000), 'a frequency the Mac has put past the top can only come back', str(s['eq']['ranges']['frequency3']))
    status, parsed = eq_step(session, 'frequency3', 1, v)
    check(parsed['reason'] == 'limit', 'not further', str(parsed.get('reason')))
    status, parsed = eq_step(session, 'frequency3', -1, v)
    check(parsed['ok'] and hz_near(parsed['status']['eq']['frequencies']['frequency3'], 30000 / SIXTH), 'but back', str(parsed.get('reason')))

    # The lower ends, a tap at a time.
    h.mac('eq frequency4 25')
    next_sample()
    taps, value = 0, master
    while taps < 10:
        status, parsed = eq_step(session, 'master', -1, value)
        if not parsed['ok']: break
        taps, value = taps + 1, parsed['status']['eq']['gains']['master']
    check(parsed['reason'] == 'limit' and taps == 6 and eq_near(value, master - 3), 'six taps down reach the lower edge of a span', str((parsed.get('reason'), taps, value)))
    for i in range(3):
        status, parsed = eq_step(session, 'frequency4', -1, parsed['status']['eq']['frequencies']['frequency4'])
    check(parsed['reason'] == 'limit' and hz_near(parsed['status']['eq']['frequencies']['frequency4'], 20) and hz_near(parsed['status']['eq']['ranges']['frequency4'][0], 20), 'two taps down from 25 Hz reach 20, and a third goes no further', str((parsed.get('reason'), parsed['status']['eq']['frequencies']['frequency4'])))

    print('guard rules: the equalizer and everything else')
    fresh()
    status, parsed = command('unlock'); session = parsed['status']['session']

    # It has nothing to do with what is playing, nor with a fade.
    h.mac('play 5')
    status, parsed = eq_step(session, 'gain2', 1, 0)
    status, parsed = eq_step(session, 'frequency2', -1, hz['frequency2'])
    status, parsed = eq_switch(session, ['bypass3'], True, [False])
    check(parsed['ok'], 'a gain, a frequency and a band changed while a track plays', str(parsed.get('reason')))
    eq = parsed['status']['eq']
    h.mac('macmark 5 2')
    h.mac('context track-6')
    h.mac('rate 1.02')
    s = fresh_status(after_mac=True)
    check(s['eq'] == eq, 'the next track leaves them, their spans and the band to switch back on as they are', str(s['eq']))
    h.mac('busy 1')
    status, parsed = eq_step(session, 'gain2', 1, eq['gains']['gain2'])
    check(parsed['ok'] and eq_near(parsed['status']['eq']['gains']['gain2'], 1.0), 'a gain is stepped during a fade', str(parsed.get('reason')))
    status, parsed = eq_switch(session, ['bypass4', 'bypass2'], True, [False, False])
    check(parsed['ok'] and all(parsed['status']['eq']['switches'].values()), 'and the bands are switched', str(parsed.get('reason')))
    h.mac('busy 0')
    h.mac('context -')
    check(any(re.search(r'frequency2 1069\.6 Hz -> 95\d\.\d Hz', line) for line in h.log) and any('gain2 +0.0 dB -> +0.5 dB' in line for line in h.log), 'the log gives each in its own unit', str([line for line in h.log if '->' in line][-4:]))

    # The equalizer changes shape or goes away.
    status, parsed = eq_switch(session, ['bypass4'], False, [True])
    h.mac('eqband 2 0')
    status, parsed = eq_step(session, 'gain2', 1, parsed['status']['eq']['gains']['gain2'])
    check(parsed['reason'] == 'stale' and 'gain2' not in parsed['status']['eq']['gains'] and [b['n'] for b in parsed['status']['eq']['bands']] == [4, 3], 'a band switched to no filter on the Mac is gone from the state, and cannot be stepped', str(parsed.get('reason')))
    check(parsed['status']['eq']['restore'] == ['bypass3'], 'nor is it one to switch back on, though the other still is', str(parsed['status']['eq']['restore']))
    status, parsed = eq_switch(session, ['bypass2'], False, [True])
    check(parsed['reason'] == 'stale', 'nor can it be switched', str(parsed.get('reason')))
    h.mac('eqband 2 1')
    s = fresh_status(after_mac=True)
    v = s['eq']['gains']['gain2']
    check(s['eq']['switches']['bypass2'] is True and s['eq']['restore'] == ['bypass3'], 'one that turns up during an unlock is not the phone\'s, whoever switched it off before', str(s['eq']['restore']))
    check(eq_near(s['eq']['ranges']['gain2'][0], v - 3) and eq_near(s['eq']['ranges']['gain2'][1], v + 3), 'and its gain has its span from where it turned up', str(s['eq']['ranges']['gain2']))
    for i in range(6):
        status, parsed = eq_step(session, 'gain2', 1, seen['eq']['gains']['gain2'])
    check(parsed['ok'] and eq_near(parsed['status']['eq']['gains']['gain2'], v + 3), 'six taps of it', str(parsed.get('reason')))
    status, parsed = eq_step(session, 'gain2', 1, seen['eq']['gains']['gain2'])
    check(parsed['reason'] == 'limit', 'and no seventh', str(parsed.get('reason')))

    h.mac('eqoff 1')
    s = fresh_status(after_mac=True)
    check(s['eq']['off'] is True, 'the state says when the app has its effects off for the track')
    status, parsed = eq_step(session, 'gain4', 1, s['eq']['gains']['gain4'])
    check(parsed['ok'], 'which does not stop a change being made', str(parsed.get('reason')))
    h.mac('eqoff 0')

    # Either it will not be written to, or it takes what is written and does nothing with it.
    eq = fresh_status(after_mac=True)['eq']
    value = eq['gains']['gain4']
    for verb, label in (('eqrefuse', 'a write the plug-in will not take'), ('eqstuck', 'a tap that nothing comes of')):
        h.mac(verb + ' 1')
        status, parsed = eq_step(session, 'gain4', 1, value)
        check(parsed['reason'] == 'refused' and parsed['status']['eq'] == eq, label + ' is refused', str((parsed.get('reason'), parsed['status']['eq'])))
        status, parsed = eq_switch(session, ['bypass4'], True, [False])
        check(parsed['reason'] == 'refused' and parsed['status']['eq'] == eq, 'likewise a switch, and the band is not the phone\'s', str((parsed.get('reason'), parsed['status']['eq'])))
        h.mac(verb + ' 0')
    status, parsed = eq_step(session, 'gain4', 1, value)
    check(parsed['ok'] and eq_near(parsed['status']['eq']['gains']['gain4'], value + 0.5), 'and goes through once it takes things again', str(parsed.get('reason')))

    h.mac('eqgone 1')
    status, parsed = eq_step(session, 'gain4', -1, parsed['status']['eq']['gains']['gain4'])
    check(parsed['reason'] == 'unavailable' and 'eq' not in parsed['status'], 'with the equalizer out of the chain there is nothing in the state and nothing to step', str(parsed.get('reason')))
    status, parsed = eq_switch(session, ['bypass4'], True, [False])
    check(parsed['reason'] == 'unavailable', 'or to switch', str(parsed.get('reason')))
    status, parsed = step(session, 'volume', 1, parsed['status']['volume'])
    check(parsed['ok'], 'the volume is stepped as ever', str(parsed.get('reason')))
    h.mac('eqgone 0')
    s = fresh_status(after_mac=True)
    v = s['eq']['gains']['gain4']
    check(eq_near(s['eq']['ranges']['gain4'][0], v - 3) and eq_near(s['eq']['ranges']['gain4'][1], v + 3), 'put back in the chain it is there again, measured afresh', str(s.get('eq', {}).get('ranges')))
    check(s['eq']['switches']['bypass3'] is True and s['eq']['restore'] == [], 'and what is switched off in it is nobody\'s to switch back on', str(s['eq']['restore']))
    status, parsed = command('lock', {'session': session})

if wanted('undo'):
    print('the undo list: moves and marks, and nothing else')

    def one_of_each(direction):
        # Whatever a phone changes that is not the list, each from where it is now. The speed is
        # there only while a track plays.
        yield 'a step of the volume', step(session, 'volume', direction, seen['volume'])
        if seen['rateAvailable']:
            yield 'a step of the speed', step(session, 'rate', direction, seen['rate'])
        yield 'a step of a gain', eq_step(session, 'gain4', direction, seen['eq']['gains']['gain4'])
        yield 'a step of a frequency', eq_step(session, 'frequency2', direction, seen['eq']['frequencies']['frequency2'])
        off = seen['eq']['switches']['bypass3']
        yield 'switching a band', eq_switch(session, ['bypass3'], not off, [off])

    def stepped():
        return seen['volume'], seen['rate'], seen['eq']

    fresh()
    h.mac('context track-4')
    status, parsed = command('unlock'); session = parsed['status']['session']
    for what, (status, parsed) in one_of_each(1):
        check(parsed['ok'] and nothing_to_undo(parsed), what + ' is not something to undo', str((parsed.get('reason'), parsed['status'].get('undo'))))
    before = everything(state())
    status, parsed = command('undo', {'session': session})
    check(parsed['reason'] == 'nothing' and everything(state()) == before, 'so an undo after them finds nothing, and changes nothing', str(parsed.get('reason')))

    ids, key, j = listing()
    status, parsed = move(session, ids[12], ids[8], key)
    offered = parsed['status']['undo']
    check(parsed['ok'] and offer(parsed) == {'control': 'order', 'tracks': [ids[12]]} and parsed['status']['undoCount'] == 1, 'a move is something to undo', str(offered))
    for what, (status, parsed) in one_of_each(1):
        check(parsed['ok'] and parsed['status']['undo'] == offered and parsed['status']['undoCount'] == 1, what + ' leaves it on offer, under the name it had', str((parsed.get('reason'), parsed['status'].get('undo'))))

    # What set the volume in one go, and what put everything back.
    before = everything(state())
    for name, body in (('set', {'control': 'volume', 'value': 0.3, 'expect': seen['volume']}), ('revert', {})):
        answers = [request('POST', '/api/' + name, body=dict(body, session=session))[0], request('GET', '/api/' + name)[0]]
        check(answers == [404, 404] and everything(next_sample()) == before, '"%s" is no longer a command, and changes nothing' % name, str(answers))

    left_at = stepped()
    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and listing()[0] == ids and nothing_to_undo(parsed), 'an undo takes the move back', str(parsed.get('reason')))
    check(stepped() == left_at, 'and leaves every value where it was stepped to, before the move and after it', str((stepped(), left_at)))

    h.mac('context -')
    j = next_sample()
    check(all(parsed['ok'] for what, (status, parsed) in one_of_each(-1)), 'one of each again, at a standstill')
    status, parsed = mark(session, [ids[4]], True, [0])
    offered = parsed['status']['undo']
    check(parsed['ok'] and offer(parsed) == {'control': 'marks', 'tracks': [ids[4]], 'played': True} and offered['played'] is True, 'and so is a mark', str(offered))
    for what, (status, parsed) in one_of_each(-1):
        check(parsed['ok'] and parsed['status']['undo'] == offered and parsed['status']['undoCount'] == 1, what + ' leaves that on offer as well', str((parsed.get('reason'), parsed['status'].get('undo'))))
    left_at = stepped()
    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and order_and_marks(state()) == order_and_marks(j) and nothing_to_undo(parsed), 'an undo takes the mark back', str(parsed.get('reason')))
    check(stepped() == left_at, 'and here too leaves every value where it was stepped to', str((stepped(), left_at)))

    # The volume and the equalizer have no say in it.
    status, parsed = move(session, ids[12], ids[8], key)
    h.mac('busy 1')
    h.mac('eqrefuse 1')
    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and listing()[0] == ids, 'an undo does not wait for a fade, or for an equalizer that takes nothing', str(parsed.get('reason')))
    h.mac('busy 0')
    h.mac('eqrefuse 0')

    print('the undo list: an undo names its change')
    fresh()
    ids0, key0, _ = listing()
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = move(session, ids0[10], ids0[6], key0)
    first_key, key1 = parsed['status']['undo']['key'], parsed['status']['orderKey']
    ids1 = moved(ids0, ids0[10], ids0[6])
    status, parsed = move(session, ids0[20], ids0[15], key1)
    second_key = parsed['status']['undo']['key']
    ids2 = moved(ids1, ids0[20], ids0[15])
    check(isinstance(first_key, str) and isinstance(second_key, str) and first_key != second_key and state()['status']['undo']['key'] == second_key, 'every change has a name of its own, and keeps it', str((first_key, second_key)))

    for body, label in [({}, 'nothing'), ({'expect': None}, 'null'), ({'expect': int(second_key)}, 'the change by a number'), ({'expect': [second_key]}, 'it in a list')]:
        status, parsed, response, raw = request('POST', '/api/undo', body=dict(body, session=session))
        check(status == 200 and parsed.get('reason') == 'bad' and listing()[0] == ids2 and seen['undoCount'] == 2, 'refused: an undo that names ' + label, str((status, parsed.get('reason'))))
    for expect, label in [('', 'no change at all'), ('deadbeefdeadbeef', 'a change there never was'), (first_key, 'the change before the last')]:
        status, parsed = command('undo', {'session': session, 'expect': expect})
        check(parsed['reason'] == 'changed' and listing()[0] == ids2 and parsed['status']['undoCount'] == 2, 'an undo that names %s takes nothing back' % label, str(parsed.get('reason')))
    status, parsed = command('undo', {'session': 'nope', 'expect': second_key})
    check(parsed['reason'] == 'locked' and listing()[0] == ids2, 'an undo without an unlock is refused', str(parsed.get('reason')))

    # The list of changes outlives the unlock they were made in.
    status, parsed = command('lock', {'session': session})
    check(parsed['status']['undoCount'] == 2 and parsed['status']['undo']['key'] == second_key, 'locking leaves both on the list', str(parsed['status'].get('undo')))
    status, parsed = command('undo', {'session': session, 'expect': second_key})
    check(parsed['reason'] == 'locked' and listing()[0] == ids2, 'but one that is locked out cannot undo them', str(parsed.get('reason')))
    status, parsed = command('unlock'); session = parsed['status']['session']
    check(parsed['status']['undoCount'] == 2 and parsed['status']['undo']['key'] == second_key, 'and the next unlock finds them there, under the names they had', str(parsed['status'].get('undo')))

    status, parsed = command('undo', {'session': session, 'expect': second_key})
    check(parsed['ok'] and listing()[0] == ids1 and parsed['status']['undo']['key'] == first_key, 'one that names the last change takes it back, and the one before is on offer', str(parsed.get('reason')))
    status, parsed = command('undo', {'session': session, 'expect': second_key})
    check(parsed['reason'] == 'changed' and listing()[0] == ids1 and parsed['status']['undoCount'] == 1, 'sent twice, it does so once', str(parsed.get('reason')))

    # A name that has been used is not used again.
    status, parsed = move(session, ids0[20], ids0[15], key1)
    third_key = parsed['status']['undo']['key']
    check(parsed['ok'] and third_key not in (first_key, second_key), 'the same move made again is another change', str((first_key, second_key, third_key)))
    status, parsed = command('undo', {'session': session, 'expect': second_key})
    check(parsed['reason'] == 'changed' and listing()[0] == ids2, 'which an undo that still names the first of the two does not touch', str(parsed.get('reason')))
    status, parsed = command('undo', {'session': session, 'expect': third_key})
    status, parsed = command('undo', {'session': session, 'expect': first_key})
    check(parsed['ok'] and listing()[0] == ids0 and nothing_to_undo(parsed), 'both undone, by their names', str(parsed.get('reason')))
    status, parsed = command('undo', {'session': session, 'expect': first_key})
    check(parsed['reason'] == 'changed' and listing()[0] == ids0, 'with nothing on offer, an undo that names a change is told that something has changed', str(parsed.get('reason')))
    status, parsed = command('undo', {'session': session, 'expect': ''})
    check(parsed['reason'] == 'nothing' and listing()[0] == ids0, 'and one that names none, that there is nothing', str(parsed.get('reason')))

    # Every kind of change to the list on top of another, as an evening might leave them.
    changes = [('mark', [ids0[4]], True), ('move', ids0[10:13], ids0[7]), ('mark', ids0[3:5], False), ('move', [ids0[3]], None), ('mark', [ids0[4]], True)]

    def make(change):
        # Asked for as the page would, naming the list as it is.
        j = state()
        kind, tracks, how = change
        return mark(session, tracks, how, marks_of(j, tracks)) if kind == 'mark' else move(session, tracks, how, j['status']['orderKey'])

    print('the undo list: a chain, newest first')
    fresh()
    status, parsed = command('unlock'); session = parsed['status']['session']
    lists, offers = [order_and_marks(state())], [None]
    for change in changes:
        status, parsed = make(change)
        lists.append(order_and_marks(state()))
        offers.append(parsed['status'].get('undo'))
        entry = {'control': 'marks', 'tracks': change[1], 'played': change[2]} if change[0] == 'mark' else {'control': 'order', 'tracks': change[1]}
        check(parsed['ok'] and lists[-1] != lists[-2] and offer(parsed) == entry and parsed['status']['undoCount'] == len(offers) - 1, 'change %d goes on top of the others: %s' % (len(offers) - 1, change[0]), str((parsed.get('reason'), parsed['status']['undoCount'], parsed['status'].get('undo'))))
    while len(lists) > 1:
        lists.pop(); offers.pop()
        status, parsed = command('undo', {'session': session})
        check(parsed['ok'] and order_and_marks(state()) == lists[-1], 'undone, the list is as change %d left it' % (len(lists) - 1) if len(lists) > 1 else 'and at last as it was before the first, its order and its marks', str(parsed.get('reason')))
        check(parsed['status'].get('undo') == offers[-1] and parsed['status']['undoCount'] == len(offers) - 1, 'and what was on offer then is on offer again' if offers[-1] else 'with nothing more on offer', str((parsed['status']['undoCount'], parsed['status'].get('undo'))))

    print('the undo list: when it is full')
    fresh(extra=('--changes', '3'))
    status, parsed = command('unlock'); session = parsed['status']['session']
    lists, counts = [order_and_marks(state())], []
    for change in changes:
        status, parsed = make(change)
        lists.append(order_and_marks(state()))
        status, parsed = step(session, 'volume', 1 if len(lists) % 2 else -1, parsed['status']['volume'])
        counts.append(parsed['status']['undoCount'])
    check(parsed['ok'] and counts == [1, 2, 3, 3, 3], 'it keeps the last of the changes, and a step takes no room in it', str(counts))
    for n in (4, 3, 2):
        status, parsed = command('undo', {'session': session})
        check(parsed['ok'] and order_and_marks(state()) == lists[n] and parsed['status']['undoCount'] == n - 2, 'undo takes back the newest of them: as change %d left it' % n, str((parsed.get('reason'), parsed['status']['undoCount'])))
    status, parsed = command('undo', {'session': session})
    check(parsed['reason'] == 'nothing' and order_and_marks(state()) == lists[2], 'and the oldest two, which gave way to them, stay as they were made', str(parsed.get('reason')))

    # The harness has a copy of this number too, but the state does not hand it on.
    kept_by_app = int(re.search(r'static const NSUInteger sChangesKept\s*=\s*(\d+);', app_source()).group(1))
    fresh()
    status, parsed = command('unlock'); session = parsed['status']['session']
    pair, key = ids0[10:12], parsed['status']['orderKey']
    for i in range(kept_by_app + 2):
        status, parsed = move(session, pair[1], pair[0], key)
        pair, key = pair[::-1], parsed['status']['orderKey']
    check(parsed['ok'] and parsed['status']['undoCount'] == kept_by_app, 'as many are kept as the app keeps', str((parsed['status']['undoCount'], kept_by_app)))

    print('the undo list: the Mac and the phone at once')

    # Whether the app marks a track is a matter of where it is. With the list rearranged on the
    # Mac a mark cannot be taken back, and it goes from the list before anybody tries.
    fresh()
    ids, key, j = listing()
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = mark(session, [ids[3]], False, [2])
    status, parsed = mark(session, [ids[2]], False, [2])
    check(parsed['ok'] and parsed['status']['undoCount'] == 2, 'two marks', str(parsed.get('reason')))
    offered = parsed['status']['undo']['key']
    h.mac('macmove 3 4')
    j = next_sample()
    check(nothing_to_undo(j), 'a drag on the Mac ends the marks on the undo list', str((j['status']['undoCount'], j['status'].get('undo'))))
    status, parsed = command('undo', {'session': session, 'expect': offered})
    check(parsed['reason'] == 'changed' and order_and_marks(state()) == order_and_marks(j), 'and an undo of one that the page still offers changes nothing', str(parsed.get('reason')))

    # A mark, a rearrangement on the Mac, and a move from the phone on top of it.
    fresh()
    ids, key, j = listing()
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = mark(session, [ids[3]], False, [2])
    h.mac('macmove 9 3')
    ids, key, j = listing(after_mac=True)
    status, parsed = move(session, ids[12], ids[8], key)
    check(parsed['ok'] and parsed['status']['undoCount'] == 1, 'only the move is on the undo list', str(parsed['status']['undoCount']))
    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and order_and_marks(state()) == order_and_marks(j) and nothing_to_undo(parsed), 'and is all that an undo takes back', str(parsed.get('reason')))

    # A queued track in front of a played one is nothing the app gets into. If it did, it would
    # not move the track back there, so the move cannot be undone, and is not offered. Nor is what
    # was done before it: there is no way back past it.
    fresh()
    h.mac('macmark 9 2')
    ids, key, j = listing(after_mac=True)
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = move(session, ids[14], ids[12], key)
    offered = parsed['status']['undo']['key']
    status, parsed = move(session, ids[8], None, parsed['status']['orderKey'])
    after = order_and_marks(state())
    check(parsed['ok'] and nothing_to_undo(parsed), 'a move the app would not take back ends what can be undone', str((parsed.get('reason'), parsed['status']['undoCount'], parsed['status'].get('undo'))))
    status, parsed = command('undo', {'session': session, 'expect': offered})
    check(parsed['reason'] == 'changed' and order_and_marks(state()) == after, 'the move before it included', str(parsed.get('reason')))

    # Likewise a mark: of these three the one in the middle was marked already, and the app marks
    # only tracks that are next to each other. The move before it could still be made backwards, but
    # not in its turn.
    fresh()
    h.mac('macmark 5 2')
    ids, key, j = listing(after_mac=True)
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = move(session, ids[14], ids[12], key)
    check(parsed['ok'] and parsed['status']['undoCount'] == 1, 'a move, to be followed by a mark')
    status, parsed = mark(session, ids[4:7], True, [0, 2, 0])
    check(parsed['ok'] and marks_of(state(), ids[4:7]) == [2, 2, 2] and nothing_to_undo(parsed), 'a mark the app would not take back ends it too, and the move with it', str((parsed.get('reason'), parsed['status']['undoCount'], parsed['status'].get('undo'))))

    # A track that was marked so already is no part of the change.
    fresh()
    ids, key, j = listing()
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = mark(session, ids[3:6], True, [2, 0, 0])
    check(parsed['ok'] and offer(parsed) == {'control': 'marks', 'tracks': ids[4:6], 'played': True}, 'of the tracks marked together those that changed are on the undo list', str(parsed['status'].get('undo')))
    status, parsed = command('undo', {'session': session})
    check(parsed['ok'] and order_and_marks(state()) == order_and_marks(j), 'and only those are marked back', str(parsed.get('reason')))
    status, parsed = command('lock', {'session': session})

if wanted('basics'):
    fresh(0)
    h.mac('volume %r' % base)

    print('guard rules: sessions')

    def told():
        # What the settings window was told each time: unlocked or not. The log can be a moment
        # behind the answers.
        time.sleep(0.1)
        return [line.split('unlocked=')[1][0] for line in h.log if 'listening=1' in line]

    status, parsed = command('unlock'); first_session = parsed['status']['session']
    check(told() == ['0', '1'], 'the Mac is told that a phone has unlocked', str(told()))
    status, parsed = command('unlock'); second_session = parsed['status']['session']
    check(first_session != second_session, 'each unlock is a new session')
    value = parsed['status']['volume']
    status, parsed = step(first_session, 'volume', 1, value)
    check(parsed['reason'] == 'locked', 'the earlier session no longer works')
    status, parsed = command('lock', {'session': first_session})
    check(parsed['status']['session'] == second_session, 'locking with an old session does nothing')
    status, parsed = command('lock', {'session': second_session})
    check(parsed['ok'] and parsed['status']['session'] is None, 'lock ends the session')
    status, parsed = step(second_session, 'volume', 1, value)
    check(parsed['reason'] == 'locked' and parsed['status']['volume'] == value, 'and steps are refused after it')
    check(told() == ['0', '1', '0'], 'and the Mac is told that it is locked again, with nothing about the second unlock', str(told()))

    print('a busy main thread')
    status, parsed = command('unlock'); session = parsed['status']['session']
    value = parsed['status']['volume']
    h.mac_async('block 4')
    time.sleep(0.3)
    started = time.time()
    status, parsed = step(session, 'volume', 1, value)
    took = time.time() - started
    check(status == 503 and parsed == {'ok': False, 'reason': 'mac-busy'}, 'a change is given up on while the Mac is busy', str((status, parsed)))
    check(1.0 < took < 2.5, 'and the phone hears about it promptly', '%.2f s' % took)
    during = state()
    check(during is not None and during['age'] > 1.0, 'the state is still served, marked as old', str(during and during['age']))
    h.process.stdout.readline()
    time.sleep(0.5)
    after = fresh_status(after_mac=True)
    check(after['volume'] == value, 'the change that was given up on never lands', repr(after['volume']))
    check(any('dropped' in line for line in h.log), 'and the drop is logged')

    print('unusable state from the app')
    h.mac('bad 1')
    time.sleep(2.5)
    stale = state()
    check(stale is not None and stale['age'] > 1.5 and stale['status']['volume'] == value, 'the last good snapshot keeps being served', str(stale and stale['age']))
    h.mac('bad 0')
    check(state() is not None and fresh_status(after_mac=True) is not None and state()['age'] < 1.5, 'and it recovers')
    check(sum('could not be turned into JSON' in line for line in h.log) == 1, 'with one line about it in the log', str(h.log[-4:]))
    check(h.alive(), 'harness survived unusable state')

    print('turning it off and on')
    ids, key, _ = listing()
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = move(session, ids[10], ids[6], key)
    status, parsed = eq_switch(session, ['bypass4'], True, [False])
    check(parsed['ok'] and parsed['status']['undoCount'] == 1 and parsed['status']['eq']['restore'] == ['bypass4'], 'something to forget', str(parsed['status']['undoCount']))
    last_key = parsed['status']['undo']['key']
    h.mac('stop')
    time.sleep(0.3)
    refused = False
    try:
        request('GET', '/api/state', timeout=1)
    except OSError:
        refused = True
    check(refused, 'nothing is listening once it is off')
    h.mac('restart')
    time.sleep(0.5)
    s = fresh_status(after_mac=True)
    check(s['session'] is None and s['undoCount'] == 0 and 'undo' not in s and s['eq']['restore'] == [], 'it comes back locked, with an empty undo list and no band of its own to restore', str((s['session'], s['undoCount'], s['eq']['restore'])))
    ids, key, _ = listing()
    status, parsed = command('unlock'); session = parsed['status']['session']
    status, parsed = move(session, ids[10], ids[6], key)
    check(parsed['ok'] and parsed['status']['undoCount'] == 1 and parsed['status']['undo']['key'] != last_key, 'and a change made then has a name that none had before', str((last_key, parsed['status'].get('undo'))))
    h.mac('volume 0.44')
    s = next_tick()['status']
    check(s['volume'] == 0.44, 'and it follows the Mac by itself again', str(s['volume']))
    h.mac('volume %r' % base)
    h.mac('eq bypass4 0')
    next_sample()

    print('port already taken')
    other = Harness(port=PORT)
    time.sleep(1.0)
    check(not any('listening=1' in line for line in other.log), 'a second copy does not claim the port', str(other.log))
    check(state() is not None, 'and the first copy keeps working')
    other.quit()

    print('many clients at once')
    errors = []
    def hammer(n):
        try:
            connection = http.client.HTTPConnection('127.0.0.1', PORT, timeout=5)
            for i in range(n):
                status, parsed, response, raw = request('GET', '/api/state', connection=connection)
                if status != 200 or 'status' not in parsed: errors.append((status, raw[:60]))
            connection.close()
        except Exception as e:
            errors.append(repr(e))
    threads = [threading.Thread(target=hammer, args=(150,)) for i in range(8)]
    for t in threads: t.start()
    status, parsed = command('unlock'); session = parsed['status']['session']
    value = parsed['status']['volume']
    applied = 0
    for i in range(30):
        direction = 1 if (i // 3) % 2 == 0 else -1
        status, parsed = step(session, 'volume', direction, value)
        if parsed['ok']: applied += 1
        value = parsed['status']['volume']
    for t in threads: t.join()
    check(not errors, '1200 reads alongside 30 changes', str(errors[:3]))
    check(applied == 30, 'every change was applied once', str(applied))
    check(near(value, base, 1e-9), 'and the volume ends where it began', repr(value))
    check(h.alive(), 'harness survived the load')
    h.quit()

if not QUICK and wanted('timeouts'):
    print('timeouts (slow)')
    h = Harness(unlock=2)
    status, parsed = command('unlock'); session = parsed['status']['session']
    value = parsed['status']['volume']
    time.sleep(3.2)
    status, parsed = step(session, 'volume', 1, value)
    check(parsed['reason'] == 'locked' and parsed['status']['session'] is None and parsed['status']['volume'] == value, 'an unlock runs out by itself', str(parsed.get('reason')))
    check(any('ran out' in line for line in h.log), 'and that is logged')

    status, parsed = command('unlock'); session = parsed['status']['session']
    for i in range(4):
        time.sleep(1.2)
        status, parsed = step(session, 'volume', 1 if i % 2 == 0 else -1, value)
        value = parsed['status']['volume']
    check(parsed['ok'], 'each command keeps the unlock alive', str(parsed.get('reason')))

    slow = socket.create_connection(('127.0.0.1', PORT), timeout=5)
    slow.sendall(b'GET / HTTP/1.1\r\nHost: x\r\n')
    idle = socket.create_connection(('127.0.0.1', PORT), timeout=5)
    drip = socket.create_connection(('127.0.0.1', PORT), timeout=5)
    drip.sendall(b'GET / HT')
    started = time.time()
    drip_closed = None
    while time.time() - started < 17:
        time.sleep(1.5)
        try:
            drip.sendall(b'T')
        except OSError:
            drip_closed = time.time() - started
            break
    def is_closed(s):
        try:
            s.settimeout(0.2)
            return s.recv(1) == b''
        except socket.timeout:
            return False
        except OSError:
            return True
    if drip_closed is None and is_closed(drip): drip_closed = time.time() - started
    check(is_closed(slow), 'a request that is never finished is dropped')
    check(drip_closed is not None, 'even when it keeps sending a byte at a time', str(drip_closed))
    check(not is_closed(idle), 'an idle connection is still open at 17 s')
    time.sleep(10)
    check(is_closed(idle), 'and is dropped after 20 s of silence')
    check(state() is not None and h.alive(), 'server fine after the timeouts')
    h.quit()

if EQ_FILE and wanted('plugin'):
    print('the real equalizer')
    if h: h.quit()
    h = Harness(extra=('--equalizer', EQ_FILE))
    state()
    s = fresh_status(after_mac=True)
    eq = s.get('eq') or {}
    start_gains, start_switches = dict(eq.get('gains', {})), dict(eq.get('switches', {}))
    start_hz = dict(eq.get('frequencies', {}))
    bands = eq.get('bands', [])
    check(h.alive() and eq.get('name') == 'Equalize 2' and len(bands) >= 1 and 'master' in start_gains, 'the plug-in loads and is in the state', str(eq)[:300])
    check(all(set(b) >= {'n', 'type', 'frequency', 'details', 'switch'} and b['details'] and all(isinstance(d, str) and d for d in b['details']) for b in bands) and set(start_switches) == {b['switch'] for b in bands} and set(start_hz) == {b['frequency'] for b in bands}, 'each band in use with its kind, its figures, its frequency and its switch', str(bands)[:300])
    check(all(start_gains.get(b['gain']) is not None for b in bands if 'gain' in b) and len(start_gains) == 1 + sum(1 for b in bands if 'gain' in b), 'and a gain for each band that has one, with the master gain')
    order = [start_hz[b['frequency']] for b in bands]
    check(order == sorted(order), 'bands from the lowest frequency up', str(order))

    # Held against the plug-in itself, under its own names, past the adapter that made all this.
    def held():
        h.mac_async('eqdump')
        parameters = json.loads(h.process.stdout.readline())
        assert h.process.stdout.readline().startswith('ack')
        return parameters

    def own_name(name):
        return 'Master gain' if name == 'master' else '%s %s' % re.fullmatch(r'([a-z]+)(\d+)', name).group(1, 2)

    def of(parameters, name):
        return next(v for k, v in parameters.items() if k.lower() == own_name(name).lower())

    now   = held()
    kinds = {int(k.split()[-1]): v[1] for k, v in now.items() if k.startswith('Filter type')}
    check({b['n']: b['type'] for b in bands} == {n: kind for n, kind in kinds.items() if kind != 'Disabled'}, 'the bands in use and their kinds are the plug-in\'s own', str(({b['n']: b['type'] for b in bands}, kinds)))
    shapes = {'Low shelf': ('gain', 'resonance'), 'Peak': ('gain', 'width'), 'High shelf': ('gain', 'resonance'), 'Low cut': ('resonance',),
              'Notch': ('width',), 'Band pass': ('width',), 'High cut': ('resonance',), 'Tilt': ('gain',)}
    for b in bands:
        n, shape = b['n'], shapes[b['type']]
        figures = [now['Band width %d' % n][1]] if 'width' in shape else []
        figures.append(now['Slope %d' % n][1])
        if 'resonance' in shape and now['Resonance %d' % n][0] > 0.002: figures.append('resonance ' + now['Resonance %d' % n][1])
        if now['Channel mode %d' % n][0] >= 0.5: figures.append(now['Channel mode %d' % n][1])
        check(('gain' in b) == ('gain' in shape) and b['details'] == figures, 'band %d has a gain if its kind has one, and the figures that shape it' % n, str((b, figures)))

    start = {**start_gains, **start_hz, **start_switches}
    def put_back(*names):
        # As a hand on the plug-in's own window would, to the very number each began with.
        for name in names: h.mac('eq %s %r' % (name, float(start[name])))

    # The plug-in keeps a number in units of its own, and one that its window set may come back from
    # there with another last binary digit: 1041.4153 Hz for 1041.4158.
    def alike(a, b):
        return a.keys() == b.keys() and all(abs(a[k] - b[k]) <= (1e-6 * b[k] if k in start_hz else 1e-5) for k in a)
    def as_it_was():
        return {k: (v, now[k]) for k, v in held().items() if v[1] != now[k][1] or abs(v[0] - now[k][0]) > 1.2e-7}

    status, parsed = command('unlock'); session = parsed['status']['session']
    for lot, those in (('gains', start_gains), ('frequencies', start_hz), ('switches', start_switches)):
        for name in those:
            before = held()
            for direction in (-1, 1):
                if lot == 'switches':
                    status, parsed = eq_switch(session, [name], not start[name], [start[name]])
                else:
                    status, parsed = eq_step(session, name, direction, start[name])
                if parsed['ok']: break
            after, value = held(), parsed['status']['eq'][lot][name]
            others = [k for k in after if after[k] != before[k] and after[k] != of(after, name) and not k.startswith('Band width')]
            text = of(after, name)[1]
            shown = text == ('On' if value else 'Off') if lot == 'switches' else abs(float(text.split()[0]) - value) < 0.051
            check(parsed['ok'] and of(after, name) != of(before, name) and shown and not others, '%s: that parameter of the plug-in moves, to what the state says, and no other' % name, str((parsed.get('reason'), text, value, others)))
            put_back(name)
    check(not as_it_was(), 'with each of them put back the plug-in is as it was', str(as_it_was()))

    status, parsed = command('unlock'); session = parsed['status']['session']
    names = [b['gain'] for b in bands if 'gain' in b] + ['master']

    for name in names:
        v0 = start_gains[name]
        low, high = parsed['status']['eq']['ranges'][name]
        value = v0
        taps = 0
        while True:
            status, parsed = eq_step(session, name, 1, value)
            if not parsed['ok']: break
            taps += 1
            check(eq_near(parsed['status']['eq']['gains'][name], min(value + 0.5, high)), '%s: a tap up is half a decibel on the real thing' % name, repr((value, parsed['status']['eq']['gains'][name])))
            value = parsed['status']['eq']['gains'][name]
            if taps > 10: break
        check(parsed['reason'] == 'limit' and eq_near(value, high) and taps in (6, 7), '%s: up to the edge of its span and no further' % name, str((parsed.get('reason'), taps, value, high)))
        others = {k: v for k, v in parsed['status']['eq']['gains'].items() if k != name}
        check(alike(others, {k: v for k, v in start_gains.items() if k != name}) and parsed['status']['eq']['switches'] == start_switches, '%s: nothing else moved' % name)
        status, parsed = eq_step(session, name, -1, value)
        check(parsed['ok'] and eq_near(parsed['status']['eq']['gains'][name], value - 0.5), '%s: a tap down takes half a decibel off again' % name, repr((value, parsed['status']['eq']['gains'][name])))
        put_back(name)
        parsed = next_sample()
        check(alike(parsed['status']['eq']['gains'], start_gains), '%s: put back, it is the number it was' % name, repr((v0, parsed['status']['eq']['gains'][name])))

    for name in [b['frequency'] for b in bands]:
        v0 = start_hz[name]
        status, parsed = command('unlock'); session = parsed['status']['session']
        low, high = parsed['status']['eq']['ranges'][name]
        for direction, edge in ((1, high), (-1, low)):
            value = v0
            taps = 0
            while True:
                status, parsed = eq_step(session, name, direction, value)
                if not parsed['ok']: break
                taps += 1
                aim = min(value * SIXTH, high) if direction > 0 else max(value / SIXTH, low)
                check(hz_near(parsed['status']['eq']['frequencies'][name], aim), '%s: a tap is a sixth of an octave on the real thing' % name, repr((value, parsed['status']['eq']['frequencies'][name])))
                value = parsed['status']['eq']['frequencies'][name]
                if taps > 10: break
            check(parsed['reason'] == 'limit' and hz_near(value, edge) and taps <= 7, '%s: to the edge of its span and no further' % name, str((parsed.get('reason'), taps, value, edge)))
            check(alike(parsed['status']['eq']['gains'], start_gains) and alike({k: v for k, v in parsed['status']['eq']['frequencies'].items() if k != name}, {k: v for k, v in start_hz.items() if k != name}), '%s: nothing else moved' % name)
            put_back(name)
            parsed = next_sample()
            check(alike(parsed['status']['eq']['frequencies'], start_hz), '%s: put back, it is the number it was' % name, repr((v0, parsed['status']['eq']['frequencies'][name])))

    switches = [b['switch'] for b in bands]
    on = [n for n in switches if not start_switches[n]]
    if on:
        status, parsed = eq_switch(session, on, True, [False] * len(on))
        check(parsed['ok'] and all(parsed['status']['eq']['switches'][n] is True for n in on) and parsed['status']['eq']['restore'] == sorted(on), 'every band that was on switched off together', str(parsed.get('reason')))
        check(alike(parsed['status']['eq']['gains'], start_gains) and alike(parsed['status']['eq']['frequencies'], start_hz), 'with every gain and every frequency where it was')
        status, parsed = eq_switch(session, on, False, [True] * len(on))
        check(parsed['ok'] and parsed['status']['eq']['switches'] == start_switches and parsed['status']['eq']['restore'] == [], 'and back on', str(parsed.get('reason')))
        check(not as_it_was(), 'which leaves the plug-in as it was', str(as_it_was()))
    check(nothing_to_undo(parsed), 'and in all of this there was nothing to undo', str(parsed['status'].get('undo')))

    # Changed in the plug-in itself, as its own window would.
    name = names[0]
    status, parsed = eq_step(session, name, -1, start_gains[name])
    h.mac('eq %s %r' % (name, start_gains[name] + 5.0))
    s = fresh_status(after_mac=True)
    check(eq_near(s['eq']['gains'][name], start_gains[name] + 5.0) and eq_near(s['eq']['ranges'][name][0], start_gains[name] + 2.0), 'a change made in the plug-in itself shows, and is measured from', str(s['eq']['ranges'][name]))

    # Changed by the plug-in, which tells the host nothing: the host's copy of it is out of date.
    band = switches[0]
    h.mac('eqplug %s %r' % (own_name(name).capitalize().replace(' ', '_'), 0.5 + (start_gains[name] + 4.0) / 72.0))
    s = fresh_status(after_mac=True)
    check(eq_near(s['eq']['gains'][name], start_gains[name] + 4.0), 'a change the plug-in makes by itself shows', str(s['eq']['gains'][name]))
    status, parsed = eq_switch(session, [band], not start_switches[band], [start_switches[band]])
    h.mac('eqplug %s %d' % (own_name(band).capitalize().replace(' ', '_'), start_switches[band]))
    next_sample()
    status, parsed = eq_switch(session, [band], not start_switches[band], [start_switches[band]])
    check(parsed['ok'], 'and what the host still has is no reason not to write', str(parsed.get('reason')))
    put_back(band)

    # The plug-in takes no notice of a move of less than 0.05 dB or 0.05 Hz. The rules must not
    # come to depend on one it has ignored.
    frequency = bands[0]['frequency']
    for setting, lot, near_by, end, direction in ((name, 'gains', 11.97, 12.0, 1), (name, 'gains', -11.97, -12.0, -1), (frequency, 'frequencies', 20.04, 20.0, -1)):
        same = eq_near if lot == 'gains' else hz_near
        h.mac('eq %s %r' % (setting, near_by))
        next_sample()
        status, parsed = command('unlock'); session = parsed['status']['session']
        found = parsed['status']['eq'][lot][setting]
        status, parsed = eq_step(session, setting, direction, found)
        check(parsed['ok'] and same(parsed['status']['eq'][lot][setting], end), '%s: a last short step from %s reaches the end' % (setting, near_by), str((parsed.get('reason'), parsed['status']['eq'][lot][setting])))
        status, parsed = eq_step(session, setting, direction, parsed['status']['eq'][lot][setting])
        check(parsed['reason'] == 'limit', '%s: and there it stops' % setting, str(parsed.get('reason')))
        status, parsed = eq_step(session, setting, -direction, parsed['status']['eq'][lot][setting])
        check(parsed['ok'] and same(parsed['status']['eq'][lot][setting], near_by), '%s: a step the other way goes back to where the short one began' % setting, str((parsed.get('reason'), parsed['status']['eq'][lot][setting])))
        h.mac('eq %s %r' % (setting, found))
        s = fresh_status(after_mac=True)
        check(s['eq'][lot][setting] == found, '%s: put back as short a way, it is where it was' % setting, repr((s['eq'][lot][setting], found)))
    h.mac('eq %s 11.53' % name)
    next_sample()
    status, parsed = command('unlock'); session = parsed['status']['session']
    found = parsed['status']['eq']['gains'][name]
    status, parsed = eq_step(session, name, 1, found)
    status, parsed = eq_step(session, name, -1, parsed['status']['eq']['gains'][name])
    check(parsed['ok'] and parsed['status']['eq']['gains'][name] == found, 'a short step up is taken back by one down, to the very number', repr((parsed['status']['eq']['gains'][name], found)))
    h.mac('eq %s 11.5' % name)
    next_sample()
    h.mac('eq %s %r' % (name, found))
    s = fresh_status(after_mac=True)
    check(s['eq']['gains'][name] == found and eq_near(s['eq']['ranges'][name][0], found - 3), 'and a move of 0.03 dB gets there too', repr((s['eq']['gains'][name], found)))

    put_back(*start)
    s = fresh_status(after_mac=True)
    check(alike(s['eq']['gains'], start_gains) and s['eq']['switches'] == start_switches and alike(s['eq']['frequencies'], start_hz), 'everything ends as it began', str(s['eq']['gains']))
    status, parsed = command('lock', {'session': session})
    check(h.alive(), 'and the harness is still running')
    h.quit()

# What there was to say about undoing values and about going back to how it was.
gone = {'undoVolume', 'revertVolume', 'undoEq', 'revertEq', 'undoList', 'revertList', 'undo.revert', 'undo.from', 'undo.to', 'undo.settings'}
check(fields and not fields & gone, 'no state had a field of the undo there used to be', str(sorted(fields & gone)))

time.sleep(0.5)
reports = [line for harness in all_harnesses for line in harness.log
           if 'Sanitizer' in line or 'runtime error' in line or 'SUMMARY' in line]
check(not reports, 'no sanitizer reports', str(reports[:6]))
if reports:
    for harness in all_harnesses:
        for line in harness.log:
            if not line.startswith('[Remote]') and not line.startswith('[State]') and not line.startswith('[Harness]'): print('    ' + line)

print()
print('%d checks, %d failed' % (checks, len(failures)))
sys.exit(1 if failures else 0)
