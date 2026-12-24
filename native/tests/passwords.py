"""Saved passwords (compat/keychain.m, menutable.m, passwordlist.m): saved, there after a restart, changed,
filled in by mouse and from the list, deleted. A page of ours says what it was sent. The list that is there is
set aside for so long.
python native/tests/passwords.py
"""

import atexit
import http.server
import os
import pathlib
import subprocess
import sys
import threading
import urllib.parse

here = pathlib.Path(__file__).resolve().parent
kept = here.parent / 'root/Users' / os.environ['USERNAME'].lower() / 'Library/Keychains/Passwords.cider'
aside = kept.with_suffix('.aside')
sent = []
ok = []
if kept.exists() and not aside.exists():
    kept.replace(aside)


def back():
    kept.unlink(missing_ok=True)
    if aside.exists():
        aside.replace(kept)


atexit.register(back)
page = '<title>in</title><style>body{margin:0}input,button{display:block;width:300px;height:30px;margin:10px;box-sizing:border-box}</style><form method=post action=/done><input name=email type=email autocomplete=username><input name=password type=password autocomplete=current-password><button>Log in</button></form>'


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        q = urllib.parse.parse_qs(self.rfile.read(int(self.headers['Content-Length'])).decode())
        sent.append((q.get('email', [''])[0], q.get('password', [''])[0]))
        self.do_GET()

    def do_GET(self):
        b = (page if self.path == '/' else '<title>done</title>signed in').encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Content-Length', str(len(b)))
        self.end_headers()
        self.wfile.write(b)


s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
threading.Thread(target=s.serve_forever, daemon=True).start()
site = f'http://127.0.0.1:{s.server_port}/'


def safari(*steps):
    n = len(sent)
    r = subprocess.run(
        [
            sys.executable,
            str(here / 'safari.py'),
            '--instance',
            'passwords',
            '--env',
            'SOW_UI=1',
            site,
            'title:in',
            'wait:3',
            *steps,
        ],
        capture_output=True,
        text=True,
        encoding='utf8',
        errors='replace',
        timeout=120,
    )
    print(r.stdout[-300:] if r.returncode else '', end='')
    return sent[n:]


def check(name, good, more=''):
    ok.append(bool(good))
    print('ok    ' if good else 'FAILED', name, '' if good else more, flush=True)


name, word = 'click:100,115 wait:.5 key:ctrl+a wait:.2'.split(), 'click:100,155 wait:.5 key:ctrl+a wait:.2'.split()
go = ['key:enter', 'wait:2.5']
send = ['window:0', 'click:100,195', 'wait:2']
r = safari(*name, 'type:ann@example.org', 'wait:.3', *word, 'type:first1', 'wait:.3', *go, *go)
check('the page gets what was typed', r == [('ann@example.org', 'first1')], r)
check(
    'there is a list, and nothing in it can be read',
    kept.exists() and not any(w in kept.read_bytes() for w in (b'ann@', b'first1', b'a\0n\0n\0')),
)
r = safari('window:0', 'click:80,30', 'wait:1.5', *send)
check('after a restart it is offered, and a click fills it in', r == [('ann@example.org', 'first1')], r)
r = safari(*name, 'type:ann@example.org', 'wait:.3', *word, 'type:second2', 'wait:.3', *go, *go)
r = safari('key:down', 'wait:.3', 'key:enter', 'wait:1.5', *send)
check('a new password takes the place of the old one', r == [('ann@example.org', 'second2')], r)
r = safari('window:0', 'click:80,72', 'wait:2', 'window:0', 'key:enter', 'wait:1.5', 'window:0', 'key:enter', 'wait:2')
check('“Other Passwords…” has it in its list and fills it in', ('ann@example.org', 'second2') in r, r)
safari(
    'key:ctrl+comma',
    'wait:2.5',
    'window:0',
    'click:300,60',
    'wait:1.5',
    'click:320,448',
    'wait:1.5',
    'window:0',
    'key:enter',
    'wait:1.5',
)
r = safari('key:down', 'wait:.3', 'key:enter', 'wait:1.5', *send)
check('deleted in the settings, it is not offered any more', not any(w for _, w in r), r)
print(sum(ok), 'of', len(ok), 'passed')
sys.exit(not all(ok))
