"""Develop > User Agent is kept for each site (compat/useragent.m): against a server of ours that writes down
which browser each request says it is.
python native/tests/agent.py
"""

import os
import socket
import sys
import threading
import http.server
import plistlib
import time
import pathlib
import atexit

here = pathlib.Path(__file__).resolve().parent
R = here.parent / 'root/Users' / os.environ['USERNAME'].lower() / 'Library'
PL = R / 'Preferences/com.apple.SafariTechnologyPreview.plist'


def pref(f):
    q = plistlib.load(open(PL, 'rb'))
    f(q)
    plistlib.dump(q, open(PL, 'wb'), fmt=plistlib.FMT_BINARY)


was = plistlib.load(open(PL, 'rb')).get('IncludeDevelopMenu')


def before(q):
    q['IncludeDevelopMenu'] = True
    q.pop('CiderUserAgents', None)


def after(q):
    q['IncludeDevelopMenu'] = was
    q.pop('CiderUserAgents', None)


log = []


def short(u):
    return 'Edge' if 'Edg/' in u else 'Firefox' if 'Firefox' in u else 'Safari' if 'Version/' in u else u[:30]


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        log.append((self.headers['Host'].split(':')[0] + self.path, short(self.headers['User-Agent'])))
        if self.path.startswith('/to'):
            self.send_response(302)
            self.send_header('Location', f'http://localhost:{port}/arrived')
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        b = (
            b'<!doctype html><title>t</title><script src=/s.js></script><a id=l target=_blank href="http://localhost:%d/tab">x</a>'
            % port
            if self.path != '/s.js'
            else b'window.s=1'
        )
        self.send_response(200)
        self.send_header('Content-Type', 'text/html' if self.path != '/s.js' else 'text/javascript')
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Content-Length', str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def log_message(self, *a):
        pass


s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
port = s.server_port
threading.Thread(target=s.serve_forever, daemon=True).start()


class Six(http.server.ThreadingHTTPServer):
    address_family = socket.AF_INET6


threading.Thread(target=Six(('::1', port), H).serve_forever, daemon=True).start()
A = f'http://127.0.0.1:{port}'
L = f'http://localhost:{port}'
sys.argv = ['stream.py', '--instance', 'ua', '--env', 'SOW_AGENT=1']
f = str(here / 'media/stream.py')
g = {'__file__': f, '__name__': 'stream'}
exec(compile(open(f, encoding='utf8').read(), f, 'exec'), g)
Browser = g['Browser']
ok = []


def check(n, good, more=''):
    ok.append(bool(good))
    print('ok    ' if good else 'FAILED', n, more, flush=True)


def seen(b, url, want, name, go=True):
    log.clear()
    if go:
        b.ask(f'setTimeout(()=>location.href="{url}",50); return 1')
    end = time.time() + 8
    while time.time() < end and not any(p.endswith('/s.js') for p, _ in log):
        time.sleep(0.05)
    time.sleep(0.3)
    r = b.ask('return navigator.userAgent')
    r = short(r) if isinstance(r, str) else r
    pages = [x for x in log if 'favicon' not in x[0] and 'touch' not in x[0]]
    check(name, pages and all(a == want for p, a in pages if 'to' not in p.split('/')[1]) and r == want, (r, pages))


def menu(b, name):
    end = time.time() + 15
    while time.time() < end:  # it comes a little after the window
        l = b.ask('//menu Develop|User Agent|x')
        if any(name in x for x in l):
            break
        time.sleep(0.3)
    t = next(x for x in l if name in x).replace(' (off)', '').replace('* ', '')
    log.clear()
    return l, b.ask('//menu Develop|User Agent|' + t)


def kept():
    return {k: short(v) for k, v in (plistlib.load(open(PL, 'rb')).get('CiderUserAgents') or {}).items()}


pref(before)
atexit.register(lambda: pref(after))
b = Browser(L + '/first')
b.until('return document.readyState=="complete"&&location.hostname=="localhost"')
names, _ = menu(b, 'Edge — Windows')
time.sleep(2)
check('the chosen page', short(b.ask('return navigator.userAgent')) == 'Edge')
seen(b, A + '/other', 'Safari', 'another site in the same tab')
seen(b, L + '/back', 'Edge', 'back to the site')
seen(b, A + '/to', 'Edge', 'a redirect to the site')
ticked = [x for x in b.ask('//menu Develop|User Agent|x') if x.startswith('* ')]
check('the menu has its tick there', ticked == ['* Microsoft Edge — Windows'], ascii(ticked))
check('and names Safari', not any('(null)' in x for x in names))
seen(b, A + '/x', 'Safari', 'away again')
log.clear()
b.ask('document.querySelector("#l").click(); return 1')
time.sleep(2.5)
check(
    'a new tab',
    log and all(a == 'Edge' for w, a in log if not w.startswith('127.0.0.1/') or not w.endswith(('.png', '.ico'))),
    log,
)
b.stop()
b = Browser(L + '/restart')
seen(b, '', 'Edge', 'after a new start', False)
b.ask('//menu File|New Private Window')
time.sleep(3)
user = g['user']
h = b.a.windows()[0]


def key(*c):
    for x in c:
        user.PostMessageW(h, 0x100, x, 1 | user.MapVirtualKeyW(x, 0) << 16)
    for x in reversed(c):
        user.PostMessageW(h, 0x101, x, 0xC0000001 - (1 << 32) | user.MapVirtualKeyW(x, 0) << 16)


def private(url, want, name):
    log.clear()
    key(0x11, ord('L'))
    time.sleep(0.6)
    for c in url:
        user.PostMessageW(h, 0x102, ord(c), 1)
        time.sleep(0.01)
    time.sleep(0.5)
    key(13)
    time.sleep(2.5)
    pages = [x for x in log if x[0].endswith(('/s.js', '/p', '/q'))]
    check(name, pages and all(a == want for _, a in pages), pages)


private(A + '/p', 'Safari', 'a private window')
menu(b, 'Firefox — Windows')
time.sleep(2)
check('private: chosen', log and all(a == 'Firefox' for _, a in log), log)
time.sleep(1)
check('private: not kept', kept() == {'localhost': 'Edge'}, kept())
private(L + '/q', 'Edge', 'private: what was kept before counts')
b.stop()
b = Browser(L + '/again')
b.until('return document.readyState=="complete"&&location.hostname=="localhost"')
menu(b, 'Default')
time.sleep(2)
seen(b, A + '/y', 'Safari', 'after Default: away')
seen(b, L + '/z', 'Safari', 'after Default: the site is Safari again')
time.sleep(1)
check('nothing is kept', kept() == {}, kept())
b.stop()
print(sum(ok), 'of', len(ok), 'passed')
sys.exit(not all(ok))
