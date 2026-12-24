"""Dragging between Safari and Windows' programs, on a page of its own, without the real mouse: files, text and
links come in, a link and a picture go out. Also files and text that were copied.
python tests/drag.py
"""

import base64
import http.server
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import threading

here = pathlib.Path(__file__).resolve().parent
said = []
page = '''<title>drag</title><style>body{margin:20px}div,input,a,img{display:block;height:80px;width:400px;box-sizing:border-box;margin:0 0 20px;border:1px solid}</style><div id=z></div><input id=f type=file multiple><div id=e contenteditable>words</div><a href="https://example.org/one">a link</a><img src="/pic.png">
<script>onpaste=async e=>{let d=e.clipboardData,s='pasted '+d.getData('text/plain')+'|';e.preventDefault();for(let f of [...d.files])s+=f.name+'='+await f.text()+';';say(s)};say=s=>fetch('/say',{method:'POST',body:s});z.ondragover=e=>e.preventDefault();z.ondrop=async e=>{e.preventDefault();let d=e.dataTransfer,s='zone '+d.getData('text/plain')+'|';for(let f of [...d.files])s+=f.name+'='+await f.text()+';';say(s)};
f.onchange=async()=>say('input '+(await Promise.all([...f.files].map(async f=>f.name+'='+await f.text()))).join(';'));e.oninput=()=>say('editor '+e.textContent)</script>'''


class Site(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        picture = self.path == '/pic.png'
        b = (
            base64.b64decode(
                'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=='
            )
            if picture
            else (page if self.path == '/' else '<title>other</title>').encode()
        )
        if self.path == '/other':
            said.append('opened /other')
        self.send_response(200)
        self.send_header('Content-Type', 'image/png' if picture else 'text/html')
        self.send_header('Content-Length', str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_POST(self):
        said.append(self.rfile.read(int(self.headers['Content-Length'])).decode())
        self.send_response(204)
        self.end_headers()

    def log_message(self, *a):
        pass


s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Site)
threading.Thread(target=s.serve_forever, daemon=True).start()
site = f'http://127.0.0.1:{s.server_port}/'
with tempfile.TemporaryDirectory() as t:
    one, two = pathlib.Path(t) / 'one.txt', pathlib.Path(t) / 'zwei ä.txt'
    one.write_text('first', encoding='utf8')
    two.write_text('second', encoding='utf8')
    steps = [
        'title:drag',
        'wait:1.5',
        'click:200,330',
        f'copy:f{one}|f{two}',
        'wait:.5',
        'key:ctrl+v',
        'wait:1',
        'copy:tcopied',
        'wait:.5',
        'key:ctrl+v',
        'wait:1',
        f'drop:200,130|f{one}|f{two}',
        'wait:1',
        'drop:200,130|pmade.txt',
        'wait:1',
        'drop:200,130|tsome text',
        'wait:1',
        f'drop:200,230|f{one}',
        'wait:1',
        'drop:200,330|t and more',
        'wait:1',
        'pull:60,424,1700,300',
        'wait:1',
        'pull:200,540,1700,300',
        'wait:1',
        f'drop:700,300|u{site}other',
        'wait:2',
    ]
    subprocess.run(
        [sys.executable, here / 'safari.py', '--instance', 'drag-test', site, *steps],
        env={**os.environ, 'HOLD': '12'},
        timeout=170,
    )
log = (here.parent / 'build/drag-test.log').read_text(encoding='utf8')
out = re.findall('dragged out: (.*)', log)
ok = []


def check(what, good):
    ok.append(bool(good))
    print('ok    ' if good else 'FAILED', what, '' if good else (said, out), flush=True)


check('files that were copied', 'pasted |one.txt=first;zwei ä.txt=second;' in said)
check('text that was copied', 'pasted copied|' in said)
check('two files on a page', 'zone |one.txt=first;zwei ä.txt=second;' in said)
check('a file that is only made when it is dropped', 'zone |made.txt=a promised file;' in said)
check('text on a page', 'zone some text|' in said)
check('a file in a field for files', 'input one.txt=first' in said)
check('text into what is being written', any(i.startswith('editor ') and 'and more' in i for i in said))
check('a link goes out', 'address: https://example.org/one' in out and 'name: a link.url' in out)
check('a picture goes out as a file', any(i.startswith('files: ') and '.png' in i for i in out))
check('a link on the page opens it', 'opened /other' in said)
print(sum(ok), 'of', len(ok), 'passed')
sys.exit(sum(ok) != len(ok))
