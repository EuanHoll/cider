"""Makes cider.ico from cider.svg and small.svg (up to 32 points). Needs Edge, which
draws them unseen, and Pillow.
python native/logo/make.py
The logo is Cider's own. Safari.exe gets Safari's icon on the user's PC, from
the user's copy of Safari (`dress` in setup/install.cpp): that one is Apple's and in no package.
"""

import concurrent.futures
import io
import os
import pathlib
import struct
import subprocess
import tempfile
from PIL import Image

here = pathlib.Path(__file__).resolve().parent
edge = next(
    p
    for p in (
        pathlib.Path(os.environ[v]) / 'Microsoft/Edge/Application/msedge.exe'
        for v in ('ProgramFiles(x86)', 'ProgramFiles')
    )
    if p.exists()
)


def draw(svg, n):  # four times as large, then made smaller
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as t:
        t = pathlib.Path(t)
        m = 4 if n < 256 else 2
        page = t / 'p.html'
        page.write_text(
            f'<body style="margin:0;overflow:hidden"><img src="{(here / svg).as_uri()}" style="width:{n * m}px;height:{n * m}px;display:block">',
            encoding='utf8',
        )
        subprocess.run(
            [
                str(edge),
                '--headless=new',
                '--disable-gpu',
                '--hide-scrollbars',
                '--allow-file-access-from-files',
                '--default-background-color=00000000',
                f'--user-data-dir={t / "profile"}',
                f'--window-size={max(n * m, 600)},{max(n * m, 600)}',
                f'--screenshot={t / "p.png"}',
                page.as_uri(),
            ],
            check=True,
            capture_output=True,
            timeout=60,
        )
        return Image.open(t / 'p.png').convert('RGBA').crop((0, 0, n * m, n * m)).resize((n, n), Image.LANCZOS)


SIZES = 16, 20, 24, 32, 40, 48, 64, 128, 256
body = []
with concurrent.futures.ThreadPoolExecutor(4) as some:
    pictures = list(some.map(lambda n: draw('small.svg' if n <= 32 else 'cider.svg', n), SIZES))
for p in pictures:
    n = p.width
    if n == 256:
        o = io.BytesIO()
        p.save(o, 'PNG', optimize=True)
        body.append(o.getvalue())
        continue
    body.append(
        struct.pack('<IiiHHIIiiII', 40, n, 2 * n, 1, 32, 0, 0, 0, 0, 0, 0)
        + p.transpose(Image.FLIP_TOP_BOTTOM).tobytes('raw', 'BGRA')
        + bytes((n + 31) // 32 * 4 * n)
    )
at = 6 + 16 * len(SIZES)
head = struct.pack('<HHH', 0, 1, len(SIZES))
for n, b in zip(SIZES, body):
    head += struct.pack('<BBBBHHII', n & 255, n & 255, 0, 0, 1, 32, len(b), at)
    at += len(b)
(here / 'cider.ico').write_bytes(head + b''.join(body))
print('cider.ico', at)
if os.environ.get('SHEET'):  # all sizes side by side, on light and dark
    s = Image.new('RGBA', (sum(SIZES) + 12 * 10, 560), (243, 243, 243, 255))
    s.paste((32, 32, 32, 255), (0, 280, s.width, 560))
    x = 12
    for p in pictures:
        s.alpha_composite(p, (x, 12))
        s.alpha_composite(p, (x, 292))
        x += p.width + 12
    s.save(os.environ['SHEET'])
