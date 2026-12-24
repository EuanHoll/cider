"""Uses Safari as a person does, for half a minute.

Suggestions while typing an address, tabs, menus, find, zoom, start page, overview of the tabs, settings, a
private window. After each part Safari and its helpers must still run and the windows must be there. In the
background, like safari.py.
python tests/smoke.py [folder for pictures]
"""

import http.server
import pathlib
import re
import subprocess
import sys
import threading

here = pathlib.Path(__file__).resolve().parent
args = sys.argv[1:]
shots = pathlib.Path(args[0] if args else here.parent / 'build' / 'smoke')
shots.mkdir(parents=True, exist_ok=True)
for p in shots.glob('smoke-*.png'):
    p.unlink()
# a film from a canvas and pictures painted smaller and larger, once each ended the graphics process; the title
# tells when both went well
live = b'''<!doctype html><meta charset=utf-8><title>Not yet</title><video id=v muted autoplay playsinline width=320></video><canvas id=d width=1000 height=420></canvas><script>
const c = document.createElement('canvas'), x = c.getContext('2d'), g = d.getContext('2d'); c.width = 320; c.height = 180; let n = 0;
setInterval(() => { x.fillStyle = `hsl(${n * 9} 60% 50%)`; x.fillRect(0, 0, 320, 180); g.drawImage(c, 0, 0, 200 + n % 97, 100 + n % 53); g.save(); g.translate(700, 200); g.rotate(n / 9); g.drawImage(c, -99, -50, 190, 111); g.restore(); n++;
  if (n > 40 && v.currentTime > .5) document.title = 'Live ok' }, 30); v.srcObject = c.captureStream(30)</script>'''


class Page(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        b = (
            live
            if self.path == '/live'
            else b'<!doctype html><meta charset=utf-8><title>Smoke '
            + self.path[1:].encode()
            + b'</title><style>body{font:20px sans-serif;text-shadow:0 2px 6px #06c}</style><h1>Hello</h1><select style="position:fixed;left:500px;top:20px;width:120px"><option>one<option>two</select>'
            + b'<p>Some words to find, <a href="/two">a link</a> and <input value="a field">.</p>' * 40
        )
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.end_headers()
        self.wfile.write(b)

    def log_message(self, *a):
        pass


web = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Page)
threading.Thread(target=web.serve_forever, daemon=True).start()
at = f'127.0.0.1:{web.server_port}'
# name, steps, how many windows (menus and lists count) are to be there afterwards
parts = [
    ('the start page', 'wait:2.5 size:1200,800 wait:.6', '1'),
    ('suggestions while typing', 'key:ctrl+l wait:.3 type:net wait:1.2 type:flix wait:1', '2'),
    ('and gone again', 'key:escape key:escape wait:.5', '1'),
    ('an address', f'key:ctrl+l wait:.3 type:{at}/one wait:.3 key:tab wait:.2 key:enter title:Smoke_one wait:.8', '1'),
    ('a new tab', f'key:ctrl+t wait:1 type:{at}/two wait:.3 key:enter title:Smoke_two wait:.8', '1'),
    ("the page's menu", 'right:300,300 until:2 wait:.3', '2+'),
    ('gone', 'key:escape wait:.4', '1'),
    ("a drop-down list of the page's", 'click:560,110 until:2 wait:.3', '2'),
    ('its second item', 'key:down key:enter wait:.4', '1'),
    ('find', 'key:ctrl+f wait:.5 type:words wait:.8', '1+'),
    ('and its end', 'key:escape wait:.3 wheel:300,400,-10 wait:.4 wheel:300,400,10 wait:.3', '1'),
    ('zoom and reload', 'key:ctrl+r wait:.8', '1'),
    (
        'a live film and scaled pictures',
        f'key:ctrl+l wait:.3 type:{at}/live wait:.3 key:enter title:Live_ok wait:.2',
        '1',
    ),
    ('all tabs at once', 'click:1160,24 wait:1.5', '1'),
    ('and back', 'key:escape wait:1', '1'),
    ('settings', 'key:ctrl+comma wait:1.8', '2'),
    ('closed', 'window:0 key:escape key:ctrl+w wait:.6 window:0', '1'),
    ('a private window', 'key:ctrl+shift+n wait:2', '2'),
    ('closed again', 'window:0 key:ctrl+w wait:.8 window:0', '1'),
]
log = here.parent / 'root' / 'private' / 'var' / 'log' / 'cider.log'
before = log.stat().st_size if log.exists() else 0
steps = [
    s for i, (_, x, _) in enumerate(parts) for s in (*x.split(), f'shot:{shots}/smoke-{i:02}.png', 'windows', 'wait:0')
]
r = subprocess.run(
    [sys.executable, here / 'safari.py', '--instance', 'smoke', *steps],
    capture_output=True,
    text=True,
    encoding='utf8',
    errors='replace',
    timeout=150,
)
out = r.stdout
blocks = re.split(r'\n +[\d.]+ +windows\n', out)[1:]
ok = []
for i, (name, _, wanted) in enumerate(parts):
    n = len(re.findall(r'^ +0x', blocks[i].split('wait:0')[0], re.M)) if i < len(blocks) else 0
    good = n >= int(wanted[0]) if '+' in wanted else n == int(wanted)
    ok.append(good)
    print('ok     ' if good else 'FAILED ', name, '' if good else f': {n} windows, not {wanted}')
late = re.findall('title never came: .*', out)
ok.append(not late)
print(f'FAILED  {late}' if late else 'ok      each page came')
ended = re.search('Safari ended: .*', out)
ok.append(not ended)
print('FAILED  ' + ended[0] if ended else 'ok      Safari ran to the end')
try:  # the overview has to show the tabs, not only be there
    from PIL import Image

    n = next(i for i, p in enumerate(parts) if p[0] == 'all tabs at once')
    tiles = len(
        Image.open(shots / f'smoke-{n:02}.png').convert('RGB').crop((60, 140, 700, 420)).getcolors(1 << 20) or []
    )
    ok.append(tiles > 60)
    print('ok      the overview shows its tabs' if ok[-1] else f'FAILED  the overview is empty ({tiles} colours)')
except ImportError:
    pass
with open(log, 'rb') as f:
    f.seek(before)
    fell = re.findall(r'.*(?:Windows ended process|ended by signal (?!15\b)).*', f.read().decode('utf8', 'replace'))
ok.append(not fell)
print('ok      no program of its own crashed' if not fell else f'FAILED  {fell}')
print(f'{sum(ok)} of {len(ok)} passed; pictures in {shots}')
if r.stderr:
    print(r.stderr[-600:])
sys.exit(not all(ok))
