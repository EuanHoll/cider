"""What a page does with files and devices, with its processes shut in (docs/sandbox.md): downloads, uploads,
printing, web fonts, WebGL, sound, storage. CIDER_SANDBOX=0 python tests/files.py: the same without. In the
background, silent. Downloads go to a folder of the test's own, the file dialog answers by itself (CIDER_FILES),
a printed page is not shown. Needs build-media-tests.sh (the probe) and Windows' fonts.
"""

import http.server
import os
import pathlib
import shutil
import sys
import tempfile
import threading
import time

here = pathlib.Path(__file__).resolve().parent
mine = pathlib.Path(tempfile.mkdtemp(prefix='cider-files-'))
down = mine / 'Downloads'
down.mkdir()
up = [mine / 'first file.txt', mine / 'zweite – Datei.bin']
up[0].write_text('Hello from a file')
up[1].write_bytes(os.urandom(3_000_000))
big = os.urandom(12_000_000)
got = {}
page = '''<!doctype html><meta charset=utf-8><title>Files</title><style>@font-face{font-family:Own;src:url(/font.ttf)}p{font:40px Own,monospace}</style><p id=p>Words in a font of the web</p>
<input type=file id=i multiple><a id=d href=/big.bin download>get</a> <a id=e href=/asked.txt>get</a> <a id=l download="made here.txt">get</a><canvas id=c width=64 height=64></canvas>'''.encode()


class Web(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        p = self.path.split('?')[0]
        b, t, more = {
            '/': (page, 'text/html', {}),
            '/font.ttf': (pathlib.Path('C:/Windows/Fonts/impact.ttf').read_bytes(), 'font/ttf', {}),
            '/big.bin': (big, 'application/octet-stream', {}),
            '/asked.txt': (b'asked for', 'text/plain', {'Content-Disposition': 'attachment; filename="as ked.txt"'}),
        }.get(p, (b'', 'text/plain', {}))
        self.send_response(200)
        self.send_header('Content-Type', t)
        self.send_header('Content-Length', str(len(b)))
        for x in more.items():
            self.send_header(*x)
        self.end_headers()
        try:
            self.wfile.write(b)
        except OSError:
            pass

    def do_POST(self):
        n = self.headers['Content-Length']
        b = self.rfile.read(int(n)) if n else b''
        while not n:  # in pieces
            k = int(self.rfile.readline(), 16)
            b += self.rfile.read(k)
            self.rfile.readline()
            if not k:
                break
        got[self.path] = b
        self.send_response(200)
        self.send_header('Content-Length', '2')
        self.end_headers()
        self.wfile.write(b'ok')

    def log_message(self, *a):
        pass


web = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Web)
threading.Thread(target=web.serve_forever, daemon=True).start()
at = f'http://127.0.0.1:{web.server_port}/'
os.environ.update(CIDER_DOWNLOADS=str(down), CIDER_FILES='|'.join(map(str, up)))
sys.path[:0] = [str(here / 'media'), str(here)]
sys.argv = sys.argv[:1] + ['--instance', 'files']
from stream import Browser

ok = []


def check(name, good, more=''):
    ok.append(bool(good))
    print('ok    ' if good else 'FAILED', name, '' if good else more, flush=True)


def ask(script):
    r = b.ask(script)
    return r if isinstance(r, list) else [r, 0, 0]


def wait(what, seconds=20):
    end = time.time() + seconds
    while time.time() < end:
        if what():
            return True
        time.sleep(0.3)


try:
    b = Browser(at)
    b.until("return document.title=='Files'&&document.readyState=='complete'")
    r = ask(
        'await document.fonts.load("40px Own");await document.fonts.ready;const w=p=>{const c=document.createElement("canvas").getContext("2d");c.font=p;return c.measureText("Words in a font of the web").width};return[[...document.fonts].map(f=>f.status),w("40px Own"),w("40px monospace")]'
    )
    check('a font from the web', r[0] == ['loaded'] and abs(r[1] - r[2]) > 20, r)
    r = ask(
        'const g=c.getContext("webgl2",{preserveDrawingBuffer:true});if(!g)return 0;g.clearColor(0,1,0,1);g.clear(g.COLOR_BUFFER_BIT);const x=new Uint8Array(4);g.readPixels(5,5,1,1,g.RGBA,g.UNSIGNED_BYTE,x);return[...x]'
    )
    check('WebGL draws', r == [0, 255, 0, 255], r)
    r = ask(
        'const a=new AudioContext();a.resume();const o=a.createOscillator();o.connect(a.destination);o.start();const t=a.currentTime;await new Promise(y=>setTimeout(y,1200));return[a.state,a.currentTime-t]'
    )
    check('sound runs', r[0] == 'running' and r[1] > 0.5, r)
    b.ask(
        'window.n=0;i.onchange=async()=>{for(const f of i.files){await fetch("/up/"+n+"?"+encodeURIComponent(f.name),{method:"POST",body:f})}window.n=i.files.length};i.click();return 1'
    )
    wait(lambda: len(got) == 2)
    check(
        'two files from the dialog arrive at the site',
        sorted(got.values(), key=len) == [f.read_bytes() for f in up],
        {k: len(v) for k, v in got.items()},
    )
    r = ask(
        'const f=i.files[0];const t=await f.text();const g=new FormData();g.append("a",i.files[1]);await fetch("/form",{method:"POST",body:g});return[f.name,t]'
    )
    check('the page reads a chosen file', r == ['first file.txt', 'Hello from a file'], r)
    check('and sends one in a form', up[1].read_bytes() in got.get('/form', b''), len(got.get('/form', b'')))
    b.ask('d.click();return 1')
    f = down / 'big.bin'
    check(
        'a download of 12 MB',
        wait(lambda: f.exists() and f.stat().st_size == len(big)) and f.read_bytes() == big,
        os.listdir(down),
    )
    time.sleep(1)
    try:
        zone = open(str(f) + ':Zone.Identifier').read()
    except OSError as x:
        zone = str(x)
    check('it has the mark "from the internet"', 'ZoneId=3' in zone, zone)
    b.ask('e.click();return 1')
    f = down / 'as ked.txt'
    check(
        'a download that the site asks for',
        wait(lambda: f.exists() and f.read_bytes() == b'asked for'),
        os.listdir(down),
    )
    b.ask('l.href=URL.createObjectURL(new Blob(["made by the page"]));l.click();return 1')
    f = down / 'made here.txt'
    check(
        'a download that the page makes',
        wait(lambda: f.exists() and f.read_bytes() == b'made by the page'),
        os.listdir(down),
    )
    r = ask(
        'const c=await caches.open("a");await c.put("/x",new Response("kept"));localStorage.a="b";const q=await new Promise((y,n)=>{const o=indexedDB.open("t",1);o.onupgradeneeded=()=>o.result.createObjectStore("s");o.onsuccess=()=>{const t=o.result.transaction("s","readwrite");t.objectStore("s").put(new Blob(["blob"]),1);t.oncomplete=()=>y("ok");t.onerror=()=>n(t.error)}});document.cookie="a=b;max-age=9999";const d=await navigator.storage.getDirectory();const h=await d.getFileHandle("f",{create:true});return[q,await(await caches.match("/x")).text(),h.name]'
    )
    check('storage: cache, IndexedDB with a file, private files', r == ['ok', 'kept', 'f'], r)
    time.sleep(6)
    b.ask('setTimeout(()=>print(),50);return 1')

    def made():
        return [pathlib.Path(l.split('would open ')[1].strip()) for l in b.a.lines if 'would open' in l and '.pdf' in l]

    wait(made)
    r = made()
    check('printing makes a PDF', r and r[0].read_bytes()[:4] == b'%PDF' and r[0].stat().st_size > 1000, r)
    b.stop()
    b = Browser(at)
    b.until("return document.title=='Files'&&document.readyState=='complete'")
    r = ask(
        'const q=await new Promise(y=>{const o=indexedDB.open("t",1);o.onsuccess=()=>{const g=o.result.transaction("s").objectStore("s").get(1);g.onsuccess=async()=>y(g.result?await g.result.text():0)}});return[localStorage.a,document.cookie,await caches.match("/x").then(r=>r&&r.text()),q]'
    )
    check('all is there after a new start', r == ['b', 'a=b', 'kept', 'blob'], r)
finally:
    if Browser.now:
        Browser.now.stop()
    web.shutdown()
    shutil.rmtree(mine, True)
print(sum(ok), 'of', len(ok), 'passed')
sys.exit(not all(ok))
