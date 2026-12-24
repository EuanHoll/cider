"""“Hide IP address from trackers” (compat/trackers.m): with the box on, does nothing reach a known tracker, in
any of the ways a page has?
python native/tests/trackers.py
The tracker is 127.0.0.1 and counts every
connection; the page is on localhost. The box is left as it was found.
"""

import atexit
import http.server
import os
import pathlib
import plistlib
import re
import socket
import subprocess
import sys
import threading
import time

here = pathlib.Path(__file__).resolve().parent
LIBRARY = here.parent / 'root/Users' / os.environ['USERNAME'].lower() / 'Library'
SETTINGS = LIBRARY / 'Preferences/com.apple.SafariTechnologyPreview.plist'
ok = []
came = []
pages = []


def check(name, good, more=''):
    ok.append(bool(good))
    print('ok    ' if good else 'FAILED', name, '' if good else more, flush=True)


t = socket.create_server(('127.0.0.1', 0))
T = t.getsockname()[1]


def answer(c):
    with c:
        c.settimeout(3)
        try:
            q = c.recv(9000).decode('latin-1')
        except OSError:
            q = ''
        came.append(q.split(' ')[1] if q.count(' ') > 1 else '(only a connection)')
        try:
            c.sendall(
                b'HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: *\r\nContent-Type: text/html\r\nContent-Length: 28\r\nConnection: close\r\n\r\n<title>the tracker</title>  '
            )
        except OSError:
            pass


def serve():
    while True:
        threading.Thread(target=answer, args=(t.accept()[0],), daemon=True).start()


threading.Thread(target=serve, daemon=True).start()
at = f'http://127.0.0.1:{T}'
page = f'''<link rel=preconnect href={at}/><link rel=stylesheet href={at}/style><script src={at}/script></script><img src={at}/image><iframe src={at}/frame></iframe><video src={at}/film></video><form method=post action={at}/form target=f></form><iframe name=f></iframe>
<script>fetch('{at}/fetch').catch(e=>0);navigator.sendBeacon('{at}/beacon','x');try{{new WebSocket('ws://127.0.0.1:{T}/socket')}}catch(e){{}};document.forms[0].submit();
new Worker(URL.createObjectURL(new Blob(["fetch('{at}/worker').catch(e=>0)"])));new Image().src='/moved';setTimeout(()=>document.title='tried',1500)</script>'''.encode()


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        if self.path == '/moved':
            self.send_response(302)
            self.send_header('Location', at + '/redirect')
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        if self.path == '/':
            pages.append(time.time())
        b = page if self.path == '/' else b''
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Content-Length', str(len(b)))
        self.end_headers()
        self.wfile.write(b)


s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
threading.Thread(target=s.serve_forever, daemon=True).start()
site = f'http://localhost:{s.server_port}/'
every = {
    '/style',
    '/script',
    '/image',
    '/frame',
    '/film',
    '/form',
    '/fetch',
    '/beacon',
    '/socket',
    '/worker',
    '/redirect',
}


def safari(*steps):
    came.clear()
    pages.clear()
    r = subprocess.run(
        [
            sys.executable,
            str(here / 'safari.py'),
            '--instance',
            'trackers',
            '--env',
            'SOW_UI=1',
            '--env',
            'SOW_TRACKERLOG=1',
            '--env',
            'SOW_TRACKERS=127.0.0.1',
            *steps,
        ],
        capture_output=True,
        text=True,
        encoding='utf8',
        errors='replace',
        timeout=100,
    ).stdout
    return r, set(came)


def box():
    r, _ = safari('wait:1', 'ask:default CiderHideIPAddress')
    m = re.search(r'default CiderHideIPAddress\s+(\S+)', r)
    return bool(m and m[1].isdigit() and int(m[1]) & 4)


def developer_menu(on):  # returns what it was
    settings = plistlib.loads(SETTINGS.read_bytes())
    was = settings.pop('IncludeDevelopMenu', None)
    if on is not None:
        settings['IncludeDevelopMenu'] = on
    SETTINGS.write_bytes(plistlib.dumps(settings, fmt=plistlib.FMT_BINARY))
    return was


# With that menu the settings have two more tabs, and the box is elsewhere
atexit.register(developer_menu, developer_menu(False))
tick = ['key:ctrl+comma', 'wait:2', 'window:0', 'click:452,60', 'wait:1.5', 'click:301,149', 'wait:1.5']
found = box()


def turn(on):
    global now
    if now != on:
        safari('wait:1', *tick)
    now = on


now = found
turn(False)
check('the box can be turned off', not box())
r, c = safari(site, 'title:tried', 'wait:1')
check('off: the tracker sees the page’s requests', pages and every <= c, sorted(every - c))
r, c = safari(site, 'title:tried', *tick)
before = len(came)
check('it can be turned on', box())
r, c = safari(site, 'title:tried', 'wait:2')
check('on, from the first page after a start: no connection at all', pages and not c, sorted(c))
r, c = safari(
    site, 'title:tried', 'ask:do View/Reload and Show IP Address', 'wait:1', 'window:0', 'key:enter', 'wait:4'
)
check(
    '“Reload and Show IP Address” lets that page reach them',
    len(pages) > 1 and '/image' in c,
    (len(pages), sorted(c), r[-300:]),
)
r, c = safari(f'{at}/itself', 'title:the tracker', 'wait:1')
check('its own page still opens', '/itself' in c, sorted(c))
now = True
turn(False)
r, c = safari(site, 'title:tried', 'wait:1')
check('off again: they come through', every <= c, sorted(every - c))
turn(found)
print(sum(ok), 'of', len(ok), 'passed')
sys.exit(not all(ok))
