"""Whether what keeps its picture (compat/redraws.m) had it right.

Goes through Safari's interface twice, once with everything drawn anew each time (SOW_REDRAW_ALL=1), and
compares the pictures, which are in build/redraws/{all,kept}. In the background.
python tests/redraws.py [--only kept|compare] [step name...]     CIDER_LOOK=dark for the dark look
"""

import http.server
import os
import pathlib
import subprocess
import sys
import threading
from PIL import Image, ImageChops

here = pathlib.Path(__file__).resolve().parent
out = here.parent / 'build/redraws'
args = sys.argv[1:]
only = args[1] if args[:1] == ['--only'] else ''
args = args[2:] if only else args
page = (
    '<title>Redraws</title><meta name=viewport content="width=device-width"><style>body{font:16px sans-serif;margin:40px}</style><h1>A page of text</h1><article>'
    + ''.join(
        f'<p>Paragraph {i}: the quick brown fox jumps over the lazy dog, and <a href="#{i}">a link</a> follows it.</p>'
        for i in range(60)
    )
    + '<input value=field><button>Button</button></article>'
).encode()


class Page(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Content-Length', str(len(page)))
        self.end_headers()
        self.wfile.write(page)

    def log_message(self, *_):
        pass


server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Page)
threading.Thread(target=server.serve_forever, daemon=True).start()
steps = [
    ('page', 'title:Redraws wait:6'),
    ('hover', 'move:125,25 wait:.6'),
    ('hover2', 'move:1030,25 wait:.6'),
    ('unhover', 'move:500,400 wait:.6'),
    ('scrolled', 'wheel:500,400,-5 wait:1'),
    ('selected', 'select:60,200,400,260 wait:.6'),
    ('find', 'key:ctrl+f wait:.6 type:fox wait:1'),
    ('nofind', 'key:escape wait:.8'),
    ('sidebar', 'ask:do_View/Show_Sidebar wait:1.2'),
    ('sidebarrow', 'click:100,150 wait:1.2'),
    ('nosidebar', 'ask:do_View/Hide_Sidebar wait:1.2'),
    ('favorites', 'ask:do_View/Show_Favorites_Bar wait:1'),
    ('nofavorites', 'ask:do_View/Hide_Favorites_Bar wait:1'),
    ('downloads', 'ask:do_View/Show_Downloads wait:1.2'),
    ('nodownloads', 'key:escape wait:.8'),
    ('address', 'key:ctrl+l wait:.8'),
    ('typed', 'type:q wait:.8 key:back wait:.8'),
    ('noaddress', 'key:escape wait:.4 key:escape wait:1'),
    ('newtab', 'key:ctrl+t wait:1.5'),
    ('tabhover', 'move:300,68 wait:.8'),
    ('starthover', 'move:270,440 wait:.8'),
    ('startscroll', 'wheel:500,400,-4 wait:1'),
    ('thirdtab', 'key:ctrl+t wait:1.5'),
    ('back', 'ask:do_Window/Show_Next_Tab wait:1.2'),
    ('closed', 'key:ctrl+w wait:1.2'),
    ('overview', 'ask:do_View/Show_Tab_Overview wait:1.5'),
    ('nooverview', 'ask:do_View/Hide_Tab_Overview wait:1.5'),
    ('bookmarks', 'ask:do_Bookmarks/Show_Bookmarks wait:1.5'),
    ('bookmarkrow', 'click:300,150 wait:.8'),
    ('nobookmarks', 'ask:do_Bookmarks/Hide_Bookmarks wait:1.2'),
    ('smaller', 'size:900,600 wait:1.2'),
    ('larger', 'size:1150,760 wait:1.2'),
]
steps = [s for s in steps if not args or s[0] in args]
for kind in {'': ('all', 'kept'), 'kept': ('kept',), 'compare': ()}[only]:
    folder = out / kind
    folder.mkdir(parents=True, exist_ok=True)
    if not args:
        for p in folder.glob('*.png'):
            p.unlink()
    do = ['size:1150,760', 'wait:1']
    for name, what in steps:
        do += [x.replace('_', ' ') if x.startswith('ask:') else x for x in what.split()] + [f'shot:{folder / name}.png']
    r = subprocess.run(
        [
            sys.executable,
            here / 'safari.py',
            '--instance',
            'redraws',
            '--env',
            'SOW_UI=1',
            *(['--env', 'SOW_REDRAW_ALL=1'] if kind == 'all' else []),
            f'http://127.0.0.1:{server.server_port}/',
            *do,
        ],
        capture_output=True,
        text=True,
        encoding='utf8',
        env={**os.environ, 'PYTHONUTF8': '1'},
    )
    for l in (r.stdout + r.stderr).splitlines():
        if any(x in l for x in ('ended', 'never', 'Error', 'no ')) and 'ask:' not in l:
            print(kind, l)
bad = 0
for name, _ in steps:
    for a in sorted((out / 'all').glob(f'{name}.png')) + sorted((out / 'all').glob(f'{name}-?.png')):
        b = out / 'kept' / a.name
        if not b.exists():
            print(f'{a.stem:14} is not there')
            bad += 1
            continue
        x, y = Image.open(a).convert('RGB'), Image.open(b).convert('RGB')
        d = ImageChops.difference(x, y).convert('L').point(lambda v: 255 * (v > 12)) if x.size == y.size else None
        box = d.getbbox() if d else (0, 0, *x.size)
        if not d or box and (n := d.histogram()[255]) > 12:
            print(f'{a.stem:14} differs: {x.size} {y.size} at {box}, {n if d else "all"} points')
            bad += 1
print('the pictures are the same' if not bad else f'{bad} pictures differ')
sys.exit(bad > 0)
