"""Passkeys (compat/passkeys.m, native/src/passkeys.cpp) against a small site of ours.

It checks each one as a real site would: what is signed, for whom, by which key. No dialog of Windows opens:
build/cidertest.exe, which this builds, has standin.cpp in its place. At the end the real cider.exe says what
this Windows can do, which shows nothing.
python native/tests/passkeys.py [part of a name]

Needs build-media-tests.sh (the probe) and Python's cryptography.
"""

import base64
import ctypes
import hashlib
import http.server
import json
import os
import pathlib
import secrets
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import atexit
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec

only = sys.argv[1] if len(sys.argv) > 1 else ''
here = pathlib.Path(__file__).resolve().parent
build = here.parent / 'build'
with tempfile.TemporaryFile() as out:  # not a pipe: Visual Studio's vctip.exe stays for minutes and keeps it open
    r = subprocess.run(
        ['cmd', '/c', str(here.parent / 'build.cmd'), 'cidertest'], stdout=out, stderr=out, stdin=subprocess.DEVNULL
    )
    out.seek(0)
    said = out.read().decode('utf8', 'replace')
if r.returncode:
    sys.exit(said[-3000:] + '\nFAILED cidertest.exe does not build')
user = pathlib.Path(tempfile.mkdtemp())
atexit.register(shutil.rmtree, user, True)
os.environ['CIDER_STANDIN'] = str(user)
sys.argv = ['stream.py', '--instance', 'passkeys']
f = here / 'media/stream.py'
g = {'__file__': str(f), '__name__': 'stream'}
exec(compile(f.read_text(encoding='utf8'), str(f), 'exec'), g)
Browser, App = g['Browser'], g['App']
App.program = 'cidertest.exe'
ok = []


def check(name, good, more=''):
    ok.append(bool(good))
    print('ok    ' if good else 'FAILED', name, '' if good else more, flush=True)


# ---- the page ----
PAGE = b'''<!doctype html><title>Passkeys</title><body>x<script>
const un = s => Uint8Array.from(atob(s.replace(/-/g, '+').replace(/_/g, '/')), c => c.charCodeAt(0)), hex = b => b && [...new Uint8Array(b.buffer || b)].map(x => x.toString(16).padStart(2, '0')).join('');
const plain = x => x instanceof ArrayBuffer || ArrayBuffer.isView(x) ? hex(x) : Array.isArray(x) ? x.map(plain) : x && typeof x == 'object' ? Object.fromEntries(Object.entries(x).map(([k, v]) => [k, plain(v)])) : x;
const real = x => typeof x == 'string' && x.startsWith('b:') ? un(x.slice(2)) : Array.isArray(x) ? x.map(real) : x && typeof x == 'object' ? Object.fromEntries(Object.entries(x).map(([k, v]) => [k, real(v)])) : x;
async function passkey(op, publicKey, more) {
  try { const c = await navigator.credentials[op]({ publicKey: real(publicKey), ...more }), r = c.response;
    return { id: c.id, rawId: hex(c.rawId), type: c.type, attachment: c.authenticatorAttachment, client: hex(r.clientDataJSON), object: hex(r.attestationObject), data: hex(r.authenticatorData || r.getAuthenticatorData()), signature: hex(r.signature), user: hex(r.userHandle), transports: r.getTransports && r.getTransports(), algorithm: r.getPublicKeyAlgorithm && r.getPublicKeyAlgorithm(), extensions: plain(c.getClientExtensionResults()) }
  } catch (e) { return { failed: e.name, why: e.message } } }
onmessage = async e => { if (e.data.op) window.focus(), e.source.postMessage({ result: await passkey(e.data.op, e.data.options) }, '*'); else if (e.data.result) window.fromFrame = e.data.result };
</script>'''


class Site(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Content-Length', str(len(PAGE)))
        self.end_headers()
        self.wfile.write(PAGE)

    def log_message(self, *a):
        pass


server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Site)
threading.Thread(target=server.serve_forever, daemon=True).start()
HOME, OTHER = f'http://localhost:{server.server_port}', f'http://127.0.0.1:{server.server_port}'


# ---- the site's side ----
def cbor(b, at=0):
    kind, n = b[at] >> 5, b[at] & 31
    at += 1
    if n > 23:
        size = 1 << n - 24
        n = int.from_bytes(b[at : at + size], 'big')
        at += size
    if kind < 2:
        return (n if not kind else -1 - n), at
    if kind < 4:
        return (b[at : at + n] if kind == 2 else b[at : at + n].decode()), at + n
    if kind == 4:
        v = []
        for _ in range(n):
            x, at = cbor(b, at)
            v.append(x)
        return v, at
    v = {}
    for _ in range(n):
        k, at = cbor(b, at)
        v[k], at = cbor(b, at)
    return v, at


# Credential id: (public key, user)
def b64(b):
    return base64.urlsafe_b64encode(b).decode().rstrip('=')


def raw(b):
    return 'b:' + b64(b)


known = {}


def client(answer, op, challenge, origin, top=None):
    c = json.loads(bytes.fromhex(answer['client']))
    return (
        c['type'] == 'webauthn.' + op
        and c['challenge'] == b64(challenge)
        and c['origin'] == origin
        and c['crossOrigin'] is bool(top)
        and c.get('topOrigin') == top
    )


# Raises when it is wrong
def verify(key, answer, data):
    key.verify(bytes.fromhex(answer), data, ec.ECDSA(hashes.SHA256()))


def register(answer, challenge, who, proof='none', verified=True):  # -> the credential's id, or a reason why not
    try:
        if 'failed' in answer:
            return None, answer
        if not client(answer, 'create', challenge, HOME):
            return None, 'client data ' + bytes.fromhex(answer['client']).decode()
        o, end = cbor(bytes.fromhex(answer['object']))
        d = o['authData']
        n = int.from_bytes(d[53:55], 'big')
        i = d[55 : 55 + n]
        k, kend = cbor(d, 55 + n)
        if end != len(answer['object']) // 2 or kend != len(d) or d.hex() != answer['data']:
            return None, 'lengths'
        if d[:32] != hashlib.sha256(b'localhost').digest() or d[32] & 0x45 != (0x45 if verified else 0x41):
            return None, ('site or flags', d[:33].hex())
        if (
            i.hex() != answer['rawId']
            or b64(i) != answer['id']
            or answer['type'] != 'public-key'
            or k[1] != 2
            or k[3] != -7
            or answer['algorithm'] != -7
        ):
            return None, 'credential'
        key = ec.EllipticCurvePublicNumbers(
            int.from_bytes(k[-2], 'big'), int.from_bytes(k[-3], 'big'), ec.SECP256R1()
        ).public_key()
        if o['fmt'] != proof or (o['attStmt'] != {} if proof == 'none' else False):
            return None, ('proof', o['fmt'])
        if proof == 'packed':
            verify(key, o['attStmt']['sig'].hex(), d + hashlib.sha256(bytes.fromhex(answer['client'])).digest())
        known[i] = key, who
        return i, ''
    except Exception as e:
        return None, (repr(e), answer)


def signed_in(answer, challenge, ids=None, verified=True, origin=None, top=None):  # -> whose passkey it is
    try:
        if 'failed' in answer:
            return None, answer
        if not client(answer, 'get', challenge, origin or HOME, top):
            return None, 'client data ' + bytes.fromhex(answer['client']).decode()
        i, d = bytes.fromhex(answer['rawId']), bytes.fromhex(answer['data'])
        key, who = known[i]
        if (
            ids
            and i not in ids
            or d[:32] != hashlib.sha256(b'localhost').digest()
            or d[32] & 5 != (5 if verified else 1)
        ):
            return None, 'site, flags or id'
        verify(key, answer['signature'], d + hashlib.sha256(bytes.fromhex(answer['client'])).digest())
        return (who if not answer['user'] or bytes.fromhex(answer['user']) == who else None), answer
    except Exception as e:
        return None, (repr(e), answer)


b = None
at = 0


def does(what):
    (user / 'mode').write_text(what)


def asked():  # what Windows would have been asked since the last time
    global at
    time.sleep(0.05)
    f = user / 'asked'
    all = [json.loads(l) for l in f.read_text(encoding='utf8').splitlines()] if f.exists() else []
    new = all[at:]
    at = len(all)
    return new


def options(op, **more):
    challenge, who = secrets.token_bytes(32), secrets.token_bytes(16)
    if op == 'get':
        return dict(dict(challenge=raw(challenge), rpId='localhost'), **more), challenge, who
    return (
        dict(
            dict(
                challenge=raw(challenge),
                rp=dict(id='localhost', name='Site'),
                user=dict(id=raw(who), name='jo@example.com', displayName='Jo Smïth'),
                pubKeyCredParams=[dict(type='public-key', alg=a) for a in (-8, -7, -257)],
            ),
            **more,
        ),
        challenge,
        who,
    )


def go(op, more=None, seconds=20, **o):
    o, c, who = options(op, **o)
    return b.ask(f'return await passkey({json.dumps(op)}, {json.dumps(o)}, {more or "undefined"})', seconds), c, who


def new(name=None, proof='none', **o):
    a, c, who = go('create', **o)
    i, why = register(a, c, who, proof)
    q = asked()
    if name or not i:
        check(name or 'a passkey is made', i and len(q) == 1, (why, q))
    return i, who, a, q[0] if q else {}


def some(*ids):
    return [dict(type='public-key', id=raw(i)) for i in ids]


def open_page(url=None):
    global b, at
    does('ok')
    (user / 'asked').unlink(True)
    at = 0
    b = Browser((url or HOME) + '/')
    return b.until('return document.readyState == "complete" && typeof passkey == "function"', 40)


def capabilities():
    return b.ask(
        'return { able: await PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable(), hints: await PublicKeyCredential.isConditionalMediationAvailable(), all: await PublicKeyCredential.getClientCapabilities() }'
    )


tests = []


def test(f):
    tests.append(f)
    return f


@test
def making():
    i, who, a, q = new('a passkey is made and the site can check it')
    check(
        'its answer says where it lies', a.get('attachment') == 'platform' and 'internal' in a.get('transports', []), a
    )
    check(
        'Windows hears the names, the algorithms in order and no more than was asked',
        q.get('site') == 'localhost'
        and q.get('name') == 'jo@example.com'
        and q.get('display') == 'Jo Smïth'
        and q.get('user') == who.hex()
        and q.get('algorithms') == [-8, -7, -257]
        and (
            q['attachment'],
            q['resident'],
            q['prefers'],
            q['verification'],
            q['attestation'],
            q['enterprise'],
            q['blob'],
            q['prf'],
            q['private'],
        )
        == (0, 0, 1, 2, 1, 0, 0, 0, 0)
        and q['timeout'] > 60000,
        q,
    )
    check('the dialog belongs to a window of Safari', q.get('own') == 1 and q.get('window') == 'cider', q)
    # This WebKit does not pass on the site's algorithms then
    x = new(
        authenticatorSelection=dict(
            authenticatorAttachment='platform', residentKey='required', userVerification='required'
        )
    )[3]
    check(
        'this computer only, found without its id, with a check of the user',
        (x['attachment'], x['resident'], x['verification'], x['algorithms']) == (1, 1, 1, [-7, -257]),
        x,
    )
    _, _, a, x = new(
        authenticatorSelection=dict(authenticatorAttachment='cross-platform', residentKey='preferred'),
        excludeCredentials=[dict(type='public-key', id=raw(b'1' * 20), transports=['usb', 'ble'])],
    )
    check(
        'a security key only, rather found without its id',
        (x['attachment'], x['resident'], x['prefers'], x['ids']) == (2, 0, 1, [[(b'1' * 20).hex(), 5]]),
        x,
    )
    check('its answer says so', a['attachment'] == 'cross-platform' and sorted(a['transports']) == ['nfc', 'usb'], a)
    a, c, who = go('create', authenticatorSelection=dict(userVerification='discouraged'))
    i, why = register(a, c, who, verified=False)
    q = asked()
    check('without a check of the user', i and q[0]['verification'] == 3, (why, q))
    new('with a proof of what made it', 'packed', attestation='direct')
    i = new()[0]
    a, *_ = go('create', excludeCredentials=some(i))
    check('not twice on the same device: InvalidStateError', a.get('failed') == 'InvalidStateError', a)
    asked()


@test
def using():
    i, who, *_ = new(authenticatorSelection=dict(residentKey='required'))
    j, whoj, *_ = new(authenticatorSelection=dict(residentKey='discouraged'))
    a, c, _ = go('get', allowCredentials=some(j))
    q = asked()
    check('signing in with a list', signed_in(a, c, [j])[0] == whoj, a)
    check('Windows gets the list, without limits', q[0]['ids'] == [[j.hex(), 0]] and q[0]['verification'] == 2, q)
    a, c, _ = go('get')
    check(
        'signing in without a list: Windows finds the passkey, the site learns whose',
        signed_in(a, c)[0] == who and a.get('user') == who.hex() and a.get('attachment') == 'platform',
        a,
    )
    asked()
    a, c, _ = go('get', allowCredentials=some(j), userVerification='discouraged')
    check('again at once, without a check of the user', signed_in(a, c, [j], False)[0] == whoj, a)
    asked()

    def one(t):
        return dict(type='public-key', id=raw(j), transports=t)

    r = []
    for t in ['internal'], ['internal', 'hybrid'], ['usb', 'nfc'], ['hybrid', 'usb']:
        go('get', allowCredentials=[one(t)])
        r += [asked()[0]['ids'][0][1]]
    check('the ways to a passkey are passed on', r[:3] == [0x10, 0x30, 3] and (r[3] == 0 or r[3] & 0x21 == 0x21), r)
    a, *_ = go('get', allowCredentials=some(b'2' * 32))
    check('a passkey that is not here: NotAllowedError', a.get('failed') == 'NotAllowedError', a)
    asked()


@test
def ending():
    i, who, *_ = new()
    for op in 'create', 'get':
        does('cancel')
        a, *_ = go(op)
        does('ok')
        check(f'{op}: the user says no: NotAllowedError', a.get('failed') == 'NotAllowedError', a)
    a, c, _ = go('get', allowCredentials=some(i))
    check('then the second try works', signed_in(a, c)[0] == who, a)
    asked()
    for hr, name in ('80090029', 'ConstraintError'), ('80090027', 'NotSupportedError'), ('80004005', 'UnknownError'):
        does(hr)
        a, *_ = go('get')
        check(f'Windows fails: {name}', a.get('failed') == name, a)
    asked()
    does('wait')
    t = time.time()
    a, *_ = go(
        'get',
        '{ signal: (() => { const a = new AbortController; setTimeout(() => a.abort(), 400); return a.signal })() }',
    )
    t = time.time() - t
    end = time.time() + 5
    q = asked()
    while not any(x['op'] == 'ended' for x in q) and time.time() < end:
        q += asked()
    check(
        'the page takes it back: AbortError, and the dialog goes',
        a.get('failed') == 'AbortError' and t < 4 and [x['op'] for x in q] == ['get', 'ended'],
        (a, t, q),
    )
    does('ok')
    a, c, _ = go('get', allowCredentials=some(i))
    check('then the next one works', signed_in(a, c)[0] == who, a)
    asked()
    o, c, _ = options('get', allowCredentials=some(i))
    does('late')
    n = b.ask(
        f'let n = 0, t = 0, p = 0, on = true; const w = performance.now(), f = x => {{ n++; if (on) requestAnimationFrame(f) }}, v = setInterval(() => t++, 10); requestAnimationFrame(f); const r = await passkey("get", {json.dumps(o)}); on = false; clearInterval(v); return {{ n, t, ms: performance.now() - w, r }}'
    )
    does('ok')
    check(
        'the page goes on while the dialog is open',
        signed_in(n.get('r', {}), c)[0] == who and n['ms'] > 1200 and n['t'] > 50 and n['n'] > 20,
        n,
    )
    asked()
    does('wait')
    o, *_ = options('get')
    b.ask(f'passkey("get", {json.dumps(o)}); setTimeout(() => location.href = "/next", 500); return 1')
    q, end = [], time.time() + 8
    while not any(x['op'] == 'ended' for x in q) and time.time() < end:
        q += asked()
    does('ok')
    check('the dialog goes with its page', [x['op'] for x in q] == ['get', 'ended'], q)
    b.until('return location.pathname == "/next" && typeof passkey == "function"')
    a, c, _ = go('get', allowCredentials=some(i))
    check('and the next page can sign in', signed_in(a, c)[0] == who, a)
    asked()
    b.ask('window.open("/tab"); return 1')
    b.until('return location.pathname == "/tab" && typeof passkey == "function"')
    does('wait')
    b.ask(f'passkey("get", {json.dumps(o)}); return 1')
    time.sleep(0.5)
    b.ask('//menu File|Close Tab')
    q, end = [], time.time() + 8
    while not any(x['op'] == 'ended' for x in q) and time.time() < end:
        q += asked()
    does('ok')
    check('and with its tab', [x['op'] for x in q] == ['get', 'ended'], q)
    b.until('return location.pathname == "/next"')


@test
def strangers():
    for op in 'create', 'get':
        a, *_ = go(
            op, **({'rp': dict(id='nobody.invalid', name='x')} if op == 'create' else dict(rpId='nobody.invalid'))
        )
        q = asked()
        check(f'{op} for another site: SecurityError, no dialog', a.get('failed') == 'SecurityError' and not q, (a, q))
    a, *_ = go('get', '{ mediation: "conditional" }')
    b_, *_ = go('create', '{ mediation: "conditional" }')
    q = asked()
    check(
        'a hint in a text field: no dialog by itself',
        a.get('failed') == 'NotSupportedError' and b_.get('failed') == 'NotAllowedError' and not q,
        (a, b_, q),
    )
    i, who, *_ = new()
    a, c, _ = go('get', allowCredentials=some(i))
    check('after that an ordinary one works', signed_in(a, c)[0] == who, a)
    asked()
    b.ask(f'location.href = "{OTHER}/"')
    b.until(f'return location.origin == "{OTHER}" && typeof passkey == "function"')
    a, *_ = go('get', rpId='127.0.0.1')
    check('an address is no site', a.get('failed') == 'SecurityError' and not asked(), a)

    def frame(op, allow):
        o, c, w = options(op, **(dict(allowCredentials=some(i)) if op == 'get' else {}))
        return b.ask(
            f'window.fromFrame = 0; const f = document.createElement("iframe"); f.allow = {json.dumps(allow)}; f.src = "{HOME}/"; document.body.append(f); await new Promise(r => f.onload = r); f.focus(); f.contentWindow.postMessage({json.dumps(dict(op=op, options=o))}, "*"); for (let i = 0; i < 300 && !window.fromFrame; i++) await new Promise(r => setTimeout(r, 20)); f.remove(); return window.fromFrame',
            15,
        ), c

    a, _ = frame('get', '')
    q = asked()
    check(
        "in another site's frame without leave: NotAllowedError",
        a and a.get('failed') == 'NotAllowedError' and not q,
        (a, q),
    )
    a, c = frame('get', 'publickey-credentials-get *')
    check('with leave it works and says so', a and signed_in(a, c, top=OTHER)[0] == who, a)
    asked()
    a, _ = frame('create', '')
    q = asked()
    check(
        'making one there without leave: NotAllowedError', a and a.get('failed') == 'NotAllowedError' and not q, (a, q)
    )
    b.ask(f'location.href = "{HOME}/"')
    b.until(f'return location.origin == "{HOME}" && typeof passkey == "function"')


@test
def extras():
    need = dict(authenticatorSelection=dict(residentKey='required'))
    i, who, a, q = new(extensions=dict(prf={}), **need)
    check('prf: can it', a['extensions'].get('prf') == dict(enabled=True) and q['prf'] == 1, a['extensions'])

    def s(x):
        return dict(first=raw(x))

    def P(a):
        return a.get('extensions', {}).get('prf', {}).get('results', {})

    a, c, _ = go('get', extensions=dict(prf=dict(eval=s(b'one'))))
    a2, *_ = go('get', extensions=dict(prf=dict(eval=dict(first=raw(b'two'), second=raw(b'one')))))
    a3, *_ = go(
        'get', allowCredentials=some(i), extensions=dict(prf=dict(eval=s(b'two'), evalByCredential={b64(i): s(b'one')}))
    )
    check(
        'prf: the same secret for the same words',
        signed_in(a, c)[0] == who
        and len(P(a).get('first', '')) == 64
        and P(a)['first'] == P(a2).get('second') == P(a3).get('first') != P(a2).get('first'),
        (a, a2, a3),
    )
    asked()
    i, who, a, q = new(extensions=dict(largeBlob=dict(support='required')), **need)
    check(
        'largeBlob: can it',
        a['extensions'].get('largeBlob', {}).get('supported') is True and q['blob'] == 1 and q['resident'] == 1,
        (a['extensions'], q),
    )
    w, *_ = go('get', allowCredentials=some(i), extensions=dict(largeBlob=dict(write=raw(b'hello'))))
    r, c, _ = go('get', allowCredentials=some(i), extensions=dict(largeBlob=dict(read=True)))
    check(
        'largeBlob: written and read',
        w.get('extensions', {}).get('largeBlob', {}).get('written') is True
        and r.get('extensions', {}).get('largeBlob', {}).get('blob') == b'hello'.hex()
        and signed_in(r, c)[0] == who,
        (w, r),
    )
    asked()
    a = capabilities()
    x = a['all']
    check(
        'what a site may know before',
        a['able'] is True
        and a['hints'] is False
        and not x['conditionalGet']
        and not x['conditionalCreate']
        and x['hybridTransport']
        and x['userVerifyingPlatformAuthenticator']
        and x['passkeyPlatformAuthenticator']
        and x['extension:prf']
        and x['extension:largeBlob'],
        a,
    )
    does('nohello')
    a = capabilities()
    check(
        'no Windows Hello: no authenticator of its own, but a phone',
        a['able'] is False
        and not a['all']['userVerifyingPlatformAuthenticator']
        and a['all']['passkeyPlatformAuthenticator'],
        a,
    )
    does('ok')


print('starting Safari', flush=True)
if open_page():
    for f in tests:
        if only in f.__name__:
            f()
    text = '\n'.join(b.a.lines)
    check(
        'the log has nobody\'s names, keys or challenges',
        'example.com' not in text and not any(i.hex() in text or b64(i) in text for i in known),
        '',
    )
else:
    check('the page opens', False)
# Windows 10 of 2019 to 2021: no phones, no large blobs, prf only as an older extension
if not only or only == 'old':
    os.environ['CIDER_STANDIN_API'] = '3'
    known.clear()
    open_page()
    i, who, a, q = new('an older Windows: a passkey is made', extensions=dict(prf={}))
    check(
        'and only what it knows is asked',
        q['version'] == 4 and a['extensions'].get('prf') == dict(enabled=True),
        (q, a),
    )
    a, c, _ = go('get', allowCredentials=some(i))
    check('and used', signed_in(a, c)[0] == who, a)
    a = capabilities()
    check('and no phone is promised', not a['all']['hybridTransport'], a)
    del os.environ['CIDER_STANDIN_API']
# Windows' own library, which is only asked what it can do. In the background cider.exe never opens the dialog
if not only or only == 'real':
    App.program = 'cider.exe'
    open_page()
    d = ctypes.WinDLL('webauthn.dll')
    v = d.WebAuthNGetApiVersionNumber()
    able = ctypes.c_int()
    d.WebAuthNIsUserVerifyingPlatformAuthenticatorAvailable(ctypes.byref(able))
    a = capabilities()
    check(
        f'this Windows itself: version {v}, Windows Hello {"is" if able.value else "is not"} set up',
        a['able'] == bool(able.value) and a['all']['hybridTransport'] == (v >= 6),
        a,
    )
    a, *_ = go('get')
    check(
        'cider.exe has no way to the stand-in and shows nothing in a test',
        a.get('failed') == 'NotAllowedError' and not asked() and any('would show' in l for l in b.a.lines),
        (a, b.a.lines[-5:]),
    )
b.stop()
print(f'{sum(ok)} of {len(ok)} passed')
sys.exit(sum(ok) != len(ok))
