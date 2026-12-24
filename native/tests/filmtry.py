"""A film that is refused to Safari: Cider shows that site Edge on Windows and begins the page again, once
(compat/useragent.m, filmtry.js). Pages of ours, each site an address of its own.
python native/tests/filmtry.py
"""

import atexit
import http.server
import os
import pathlib
import plistlib
import sys
import threading
import time

here = pathlib.Path(__file__).resolve().parent
PL = (
    here.parent
    / 'root/Users'
    / os.environ['USERNAME'].lower()
    / 'Library/Preferences/com.apple.SafariTechnologyPreview.plist'
)
names = 'CiderUserAgents', 'CiderFilmSites', 'IncludeDevelopMenu'
was = {k: v for k, v in plistlib.load(open(PL, 'rb')).items() if k in names}


def prefs(new):
    q = {k: v for k, v in plistlib.load(open(PL, 'rb')).items() if k not in names}
    PL.write_bytes(plistlib.dumps({**q, **new}, fmt=plistlib.FMT_BINARY))


def state():
    q = plistlib.load(open(PL, 'rb'))
    return {
        k: (v, 'Edge' if 'Edg/' in q.get(names[0], {}).get(k, '') else 'Safari') for k, v in q.get(names[1], {}).items()
    }


seen = []


def short(u):
    return 'Edge' if 'Edg/' in u else 'Safari'


PAGE = b'''<!doctype html><title>film</title><style>body{margin:0}</style><input id=i><div style="height:400px;background:#ccc" onclick="ask()">play</div><script>
const video = [{ initDataTypes: ["cenc"], videoCapabilities: [{ contentType: 'video/mp4;codecs="avc1.640028"', robustness: "" }] }], kind = new URLSearchParams(location.search), edge = navigator.userAgent.includes("Edg/"); window.said = [];
async function ask() { for (const k of edge ? kind.get("edge").split(",") : ["com.apple.fps.3_0"]) try { await navigator.requestMediaKeySystemAccess(k, video); said.push("yes " + k); return } catch (e) { said.push("no " + k) } }
if (kind.has("now")) ask()</script>'''


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        page = 'favicon' not in self.path and 'touch' not in self.path
        if page:
            seen.append(
                (self.headers['Host'].split(':')[0], self.path.split('?')[0], short(self.headers['User-Agent']))
            )
        self.send_response(200 if page else 404)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Cache-Control', 'no-store')
        b = PAGE if page else b''
        self.send_header('Content-Length', str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def log_message(self, *a):
        pass


servers = [http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)]
port = servers[0].server_port
servers += [http.server.ThreadingHTTPServer((f'127.0.0.{n}', port), H) for n in range(2, 9)]
for s in servers:
    threading.Thread(target=s.serve_forever, daemon=True).start()
sys.argv = ['stream.py', '--instance', 'filmtry', '--env', 'SOW_AGENT=1']
f = here / 'media/stream.py'
g = {'__file__': str(f), '__name__': 'stream'}
exec(compile(f.read_text(encoding='utf8'), str(f), 'exec'), g)
Browser, user, client = g['Browser'], g['user'], g['client']
ok = []


def check(name, good, more=''):
    ok.append(bool(good))
    print('ok    ' if good else 'FAILED', name, more, flush=True)


def go(n, path, wait):
    seen.clear()
    b.ask(f'setTimeout(() => location.href = "http://127.0.0.{n}:{port}/{path}", 30); return 1')
    end = time.time() + wait
    while time.time() < end:
        time.sleep(0.1)
    return [x[2] for x in seen if x[0] == f'127.0.0.{n}']


def click():
    h = b.a.windows()[0]
    _, _, W, H = client(h)
    p = H // 2 << 16 | W // 2
    for m, k in ((0x200, 0), (0x201, 1), (0x202, 0)):
        user.PostMessageW(h, m, k, p)
        time.sleep(0.08)


PR = 'com.microsoft.playready.recommendation'
prefs({'IncludeDevelopMenu': True})
atexit.register(lambda: prefs(was))
b = Browser(f'http://127.0.0.1:{port}/start')
b.until('return document.readyState == "complete" && location.port')
h = b.a.windows()[0]
r = go(2, f'watch/1?now&edge={PR}', 6)
check('a film page that is refused begins again as Edge, once', r == ['Safari', 'Edge'], r)
r = b.ask('return said')
check('and gets PlayReady there', r == ['yes ' + PR], r)
r = go(3, f'home?now&edge={PR}', 5)
check('a page that only asks what there is stays', r == ['Safari'], r)
seen.clear()
click()
time.sleep(5)
r = [x[2] for x in seen]
check('after a click on play it begins again as Edge', r == ['Edge'], r)
r = go(4, 'watch/1?now&edge=com.widevine.alpha', 13)
check('a site that has no film for Edge either: tried once', r == ['Safari', 'Edge'], r)
r = go(4, 'watch/2?now&edge=com.widevine.alpha', 5)
check('and sees Safari from then on', r == ['Safari'], r)
r = go(5, f'home?edge={PR}', 1.5)
b.ask('document.querySelector("#i").value = "half a sentence"; return 1')
click()
time.sleep(5)
r = [x[2] for x in seen]
check(
    'a page with something typed is left alone',
    r == ['Safari'] and b.ask('return document.querySelector("#i").value') == 'half a sentence',
    r,
)
go(6, 'home', 1.5)
end = time.time() + 10
while time.time() < end and not any('Default' in x for x in (b.ask('//menu Develop|User Agent|x') or [])):
    time.sleep(0.3)
b.ask('//menu Develop|User Agent|Default (Automatically Chosen)')
time.sleep(1)
r = go(6, f'watch/1?now&edge={PR}', 5)
check("where the user has chosen Default, nothing is tried", r == ['Safari'], r)
time.sleep(0.5)
r = state()
check(
    'what is kept',
    r
    == {
        '127.0.0.2': ('tried', 'Edge'),
        '127.0.0.3': ('tried', 'Edge'),
        '127.0.0.4': ('no', 'Safari'),
        '127.0.0.6': ('user', 'Safari'),
    },
    r,
)
b.stop()
print(sum(ok), 'of', len(ok), 'passed')
sys.exit(not all(ok))
