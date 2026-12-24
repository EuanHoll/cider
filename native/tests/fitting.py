"""Things that have to fit: a long address in its field while the window changes, and the question for a user
name.
python native/tests/fitting.py
"""

import ctypes
import ctypes.wintypes
import pathlib
import re
import sys
import tempfile
import time
from PIL import Image

here = pathlib.Path(__file__).resolve().parent
sys.argv = ['stream.py', '--instance', 'fitting', '--env', 'SOW_UI=1']
f = here / 'media/stream.py'
g = {'__file__': str(f), '__name__': 'stream'}
exec(compile(f.read_text(encoding='utf8'), str(f), 'exec'), g)
Browser, user, client, capture = g['Browser'], g['user'], g['client'], g['capture']
ok = []
tmp = here.parent / 'root/private/tmp'
shot = pathlib.Path(tempfile.gettempdir()) / 'cider-fitting.png'


def check(name, good, more=''):
    ok.append(bool(good))
    print('ok    ' if good else 'FAILED', name, '' if good else more, flush=True)


box = '<input name=password type=password autocomplete=current-password style="display:block;width:300px;height:22px;margin:6px">'
page = g['ours'](
    f'<form action=/done>{box}<button style="display:block;width:100px;height:26px;margin:6px">Sign in</button></form>',
    {'/done?': ('text/html', '<title>in</title>signed in')},
)
b = Browser(
    page.rstrip('/')
    + '/?max_auth_age=0&return_to=https%3A%2F%2Fwww.example.com%2Fregion%2Feu%2Fauth%2Freturn&'
    + '&'.join(f'part{i}=something{i}' for i in range(20))
)
b.until('return document.readyState == "complete" && document.querySelector("button") && 1')
time.sleep(1)
h = b.a.windows()[0]
z = user.GetDpiForWindow(h) / 96


def tree():
    n = len(b.a.lines)
    (tmp / 'sow-ask.new').write_text('tree\n')
    (tmp / 'sow-ask.new').replace(tmp / 'sow-ask')
    end = time.time() + 4
    while time.time() < end and not any('Tree' in x or 'NSStandardWindowButton' in x for x in b.a.lines[n:]):
        time.sleep(0.1)
    time.sleep(0.3)
    return b.a.lines[n:]


def ink(W):  # where the address is written: its first and last column, and the ends of its place, in points
    user.SetWindowPos(h, None, 0, 0, round(W * z), round(700 * z), 0x16)
    time.sleep(1.2)
    l = tree()
    i = next(i for i, x in enumerate(l) if ' UnifiedField ' in x)

    def num(x):
        return [float(v) for v in re.findall(r'-?[\d.]+', x[x.index('{{') : x.index('}}')])]

    bar = next(num(x) for x in reversed(l[:i]) if 'NSToolbarItemView' in x)
    text = next(num(l[k - 2]) for k in range(i, i + 12) if 'InteriorUnifiedField' in l[k])
    left = bar[0] + text[0]
    right = left + text[2]
    capture(h, str(shot))
    m = Image.open(shot).convert('L')
    edge = 8 * z
    y0, y1 = round(edge + 10 * z), round(edge + 27 * z)
    dark = [
        x
        for x in range(round(edge + left * z), round(edge + (right + 8) * z))
        if min(m.getpixel((x, y)) for y in range(y0, y1)) < 215
    ]
    return [(x - edge) / z for x in (dark[0], dark[-1])] + [left, right]


for W in (1000, 1500, 800, 1300):
    a, e, left, right = ink(W)
    check(
        f'the address fills its field in a window of {W}',
        right - 32 < e <= right + 1,
        f'written from {a:.0f} to {e:.0f}, its place is {left:.0f} to {right:.0f}',
    )
shot.unlink(missing_ok=True)


def click(sel):
    r = b.ask(
        f'const r = document.querySelector("{sel}").getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2, innerHeight]'
    )
    p = int(client(h)[3] - (r[2] - r[1]) * z) << 16 | int(r[0] * z)
    for m, w in ((0x200, 0), (0x201, 1), (0x202, 0)):
        user.PostMessageW(h, m, w, p)
        time.sleep(0.05)
    time.sleep(0.4)


click('input')
for c in 'SECRETWORD':
    user.PostMessageW(h, 0x100, ord(c), 1 | user.MapVirtualKeyW(ord(c), 0) << 16)
    user.PostMessageW(h, 0x101, ord(c), 0xC0000001 - (1 << 32) | user.MapVirtualKeyW(ord(c), 0) << 16)
    time.sleep(0.05)
had = set(b.a.windows())
click('button')
end = time.time() + 10
new = []
while time.time() < end and not new:
    time.sleep(0.2)
    new = [x for x in b.a.windows() if x not in had]
check('signing in without a user name asks for one', new)
if new:
    time.sleep(1)
    r = ctypes.wintypes.RECT()
    user.GetWindowRect(new[0], ctypes.byref(r))
    w, t = (r.right - r.left) / z, (r.bottom - r.top) / z
    check('the question has the size of a dialog', 200 < w < 500 and 200 < t < 600, f'{w:.0f} x {t:.0f}')
    user.PostMessageW(new[0], 0x100, 27, 1 | 1 << 16)
    user.PostMessageW(new[0], 0x101, 27, 0xC0010001 - (1 << 32))
    time.sleep(1.5)
    check('Escape closes it', new[0] not in b.a.windows())
b.stop()
print(sum(ok), 'of', len(ok), 'passed')
sys.exit(not all(ok))
