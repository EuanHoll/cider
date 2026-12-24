"""Live Text: draws pictures with text, lets Safari select it with the mouse and compares it with what was drawn.

Windows may misread a letter, but not the line breaks.
python tests/livetext.py [FOLDER]   (needs Pillow)
"""

import difflib
import http.server
import json
import math
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import threading
from PIL import Image, ImageDraw, ImageFont

here = pathlib.Path(__file__).resolve().parent
out = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else tempfile.gettempdir() + '/cider-livetext')
out.mkdir(parents=True, exist_ok=True)
F = 'C:/Windows/Fonts/'
para = 'Live Text finds the words in a picture so that\nthey can be selected and copied. This paragraph\nis long enough to be wrapped over several lines\nby the program that made it.\n\nA second paragraph starts here, after a gap.'
flowing = (
    para.replace('paragraph\nis', 'paragraph is')
    .replace('that\nthey', 'that they')
    .replace('lines\nby', 'lines by')
    .replace('\n\n', '\n')
)
two = (
    'The left column has\nthree short lines of\nits own text.',
    'The right column is\nseparate and should\nnot be mixed in.',
)
# name, size, background, texts (x, y, text, font, size, colour), turned by, where on the page and how wide there,
# what is to be copied
all = [
    ('plain', (900, 420), 'white', [(40, 40, para, 'segoeui.ttf', 32, 'black')], 0, (0, 0, 450), flowing),
    (
        'dark',
        (800, 260),
        '#123',
        [(40, 40, 'White on dark blue\nOrder No. 48213-B', 'georgia.ttf', 48, 'white')],
        0,
        (460, 0, 400),
        None,
    ),
    ('small', (380, 170), 'white', [(10, 10, para, 'arial.ttf', 13, '#222')], 0, (870, 0, 380), flowing),
    (
        'slant',
        (900, 500),
        'white',
        [(150, 180, 'This line leans to one side\nand this one follows it', 'segoeui.ttf', 40, 'black')],
        12,
        (0, 220, 450),
        'This line leans to one side and this one follows it',
    ),
    (
        'list',
        (700, 420),
        'white',
        [(40, 40, 'Milk 1.20\nBread 2.35\nEggs 3.10\nTotal 6.65', 'consola.ttf', 44, 'black')],
        0,
        (460, 220, 350),
        None,
    ),
    (
        'columns',
        (1100, 380),
        'white',
        [(40, 40, two[0], 'segoeui.ttf', 32, 'black'), (600, 40, two[1], 'segoeui.ttf', 32, 'black')],
        0,
        (820, 220, 430),
        two[0].replace('\n', ' ') + '\n' + two[1].replace('\n', ' '),
    ),
    ('clear', (600, 120), None, [(20, 20, 'Black on nothing', 'arialbd.ttf', 50, 'black')], 0, (820, 390, 300), None),
    (
        'wide',
        (3000, 300),
        '#fed',
        [(60, 90, 'One very wide banner that goes from the left edge to the right', 'arialbd.ttf', 80, '#300')],
        0,
        (0, 480, 1240),
        None,
    ),
    ('huge', (9000, 6000), 'white', [(400, 400, para, 'segoeui.ttf', 300, 'black')], 0, (0, 610, 300), flowing),
    (
        'turned',
        (900, 400),
        '#efe',
        [(60, 60, 'Straßenbahn, café, naïve\nPrice: £12.50 (20% off!)', 'times.ttf', 60, '#040')],
        -5,
        (320, 610, 400),
        None,
    ),
]
steps, page, truth = [], [], {}
for name, size, back, texts, turn, (X, Y, wide), want in all:
    i = Image.new('RGBA', size, back or (0, 0, 0, 0))
    d = ImageDraw.Draw(i)
    zoom = wide / size[0]

    def spot(x, y):
        u, v, a = x - size[0] / 2, y - size[1] / 2, math.radians(turn)
        return round((u * math.cos(a) - v * math.sin(a) + size[0] / 2) * zoom + X, 1), round(
            (u * math.sin(a) + v * math.cos(a) + size[1] / 2) * zoom + Y + 90, 1
        )

    for n, (x, y, t, f, s, c) in enumerate(texts):
        font = ImageFont.truetype(F + f, s)
        d.multiline_text((x, y), t, font=font, fill=c, spacing=s * 0.4)
        lines = t.split('\n')
        high = (
            d.multiline_textbbox((0, 0), 'x\nx', font=font, spacing=s * 0.4)[3] - d.textbbox((0, 0), 'x', font=font)[3]
        )
        if n == 0:
            first = spot(x + 1, y + s * 0.7)
        last = spot(x + d.textlength(lines[-1], font=font) - 1, y + high * (len(lines) - 1) + s * 0.7)
    if turn:
        i = i.rotate(-turn, resample=Image.BICUBIC, fillcolor=back)
    if not (out / f'{name}.png').exists():
        i.save(out / f'{name}.png')
    page.append(f'<img src={name}.png style="left:{X}px;top:{Y}px;width:{wide}px">')
    truth[name] = want or '\n'.join(t[2] for t in texts)
    mid = X + wide / 2, Y + 90 + size[1] * zoom / 2
    steps += [
        'move:%g,%g' % mid,
        'wait:.1',
        'move:%g,%g' % (mid[0] + 3, mid[1]),
        'wait:' + ('4' if name == 'huge' else '1.2'),
        f'move:{first[0]},{first[1]}',
        f'select:{first[0]},{first[1]},{last[0]},{last[1]}',
        'wait:.3',
        f'shot:{out / name}-selected.png',
    ]
(out / 'index.html').write_text(
    '<!doctype html><meta charset=utf8><title>Live Text</title><style>body{margin:0;height:900px}img{position:absolute}</style>'
    + ''.join(page)
    + '''
<script>function say(v){fetch('/said',{method:'POST',body:JSON.stringify(v)})}let on='';addEventListener('mousedown',e=>on=e.target.src);
document.addEventListener('selectionchange',()=>say([on.split('/').pop().split('.')[0],String(getSelection())]))</script>''',
    encoding='utf8',
)
said = {}


class Pages(http.server.SimpleHTTPRequestHandler):
    def __init__(s, *a):
        super().__init__(*a, directory=str(out))

    def do_POST(s):
        k, v = json.loads(s.rfile.read(int(s.headers['content-length'])))
        said[k] = v or said.get(k, '')
        s.send_response(204)
        s.end_headers()

    def log_message(s, *a):
        pass


server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Pages)
threading.Thread(target=server.serve_forever, daemon=True).start()
r = subprocess.run(
    [
        sys.executable,
        here / 'safari.py',
        '--instance',
        os.environ.get('NAME', 'livetext'),
        '--env',
        'SOW_READING=1',
        f'http://127.0.0.1:{server.server_port}/',
        'wait:6',
        *steps,
    ],
    capture_output=True,
    text=True,
    encoding='utf8',
)
print(*(l for l in r.stdout.splitlines() if not re.match(r' *[\d.]+ +(wait|move|select|shot):', l)), r.stderr, sep='\n')
good = 0
for name, want in truth.items():
    has = said.get(name, '')
    alike = difflib.SequenceMatcher(None, has, want).ratio()
    ok = alike > 0.95 and has.count('\n') == want.count('\n')
    good += ok
    print(
        'ok    ' if ok else 'FAILED',
        name,
        f'{alike:.1%} of the letters',
        '' if has == want else f'\n   has   {said.get(name)!r}\n   wants {want!r}',
    )
log = here.parent / 'build' / (os.environ.get('NAME', 'livetext') + '.log')
print(*(l for l in log.read_text('utf8', 'replace').splitlines() if re.match(r'\[reading\] [\d.]+ \d+x', l)), sep='\n')
print(good, 'of', len(truth))
sys.exit(good != len(truth))
