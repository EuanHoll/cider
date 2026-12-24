"""Light and dark: pages and Safari's own parts go with Windows' setting, also when it changes, and a page's
pictures are all there in both.
python native/tests/look.py
"""

import ctypes
import os
import pathlib
import sys
import tempfile
import time
from ctypes import wintypes

here = pathlib.Path(__file__).resolve().parent
night = pathlib.Path(tempfile.gettempdir()) / f'cider-dark-{os.getpid()}'
night.write_text('dark while this file is there')
os.environ['CIDER_LOOK'] = str(night)
sys.argv = ['stream.py', '--instance', 'look', '--env', 'SOW_AGENT=1']
f = here / 'media/stream.py'
g = {'__file__': str(f), '__name__': 'stream'}
exec(compile(f.read_text(encoding='utf8'), str(f), 'exec'), g)
Browser, user, client, capture = g['Browser'], g['user'], g['client'], g['capture']
ok = []
shot = str(pathlib.Path(tempfile.gettempdir()) / 'cider-look.png')


def check(name, good, more=''):
    ok.append(bool(good))
    print('ok    ' if good else 'FAILED', name, '' if good else more, flush=True)


svg = '<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40"><rect width="40" height="40" fill="#fc3"/></svg>'
page = g['ours'](
    '<style>div{width:300px;height:200px;background:url(/p.svg)}p{position:fixed;left:400px;top:0;width:200px;height:200px;margin:0;background:light-dark(#0f0,#00f);color-scheme:light dark}</style><div></div><p></p>',
    {'/p.svg': ('image/svg+xml', svg)},
)


def tell(b):  # as Windows does, but only to our program
    pid = wintypes.DWORD()
    user.GetWindowThreadProcessId(b.a.windows()[0], ctypes.byref(pid))
    found = []

    def each(h, _):
        p = wintypes.DWORD()
        user.GetWindowThreadProcessId(h, ctypes.byref(p))
        if p.value == pid.value:
            found.append(h)
        return True

    user.EnumWindows(ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)(each), 0)
    text = ctypes.create_unicode_buffer('ImmersiveColorSet')
    for h in found:
        user.SendMessageW(h, 0x1A, 0, ctypes.addressof(text))


def bright(c):
    return sum(c) / 3


def all_of(b, dark, when):
    asked = b.until(f'return matchMedia("(prefers-color-scheme: dark)").matches === {str(dark).lower()} && 1', 5)
    check(f'{when}: the page hears it is {"dark" if dark else "light"}', asked)
    time.sleep(1)
    h = b.a.windows()[0]
    z = user.GetDpiForWindow(h) / 96
    p = capture(h, shot)

    def at(x, y):
        return p(round((8 + x) * z), round(y * z))

    top = client(h)[3] / z - b.ask('return innerHeight')
    check(f'{when}: its picture is there', at(20, top + 20)[0] > 200 and at(20, top + 20)[2] < 100, at(20, top + 20))
    c = at(450, top + 50)
    check(f'{when}: its colours are the right ones', c[2 if dark else 1] > 200 and c[1 if dark else 2] < 60, c)
    c = at(270, 12), at(330, 18)
    check(f"{when}: Safari's bar too", all(bright(x) < 90 if dark else bright(x) > 220 for x in c), c)


for turn in range(3):  # the first picture of a page, right after the start, was the one that stayed
    b = Browser(page)
    b.until('return document.readyState == "complete" && document.querySelector("p") && 1')
    all_of(b, True, f'start {turn + 1}')
b.ask('window.told = 0; matchMedia("(prefers-color-scheme: dark)").addEventListener("change", () => told++); return 1')
night.unlink()
tell(b)
all_of(b, False, 'Windows goes light')
night.write_text('x')
tell(b)
all_of(b, True, 'and dark again')
check('the page is told each time', b.ask('return told') == 2, b.ask('return told'))
b.ask('//menu History|Show All History')
time.sleep(2.5)
h = b.a.windows()[0]
z = user.GetDpiForWindow(h) / 96
p = capture(h, shot)
w, t = client(h)[2] / z, client(h)[3] / z
light = [
    (x, y)
    for x in range(12, int(w), 8)
    for y in range(95, int(t) - 4, 3)
    if bright(p(round((8 + x) * z), round(y * z))) > 235
]
check('the history page has no white parts in the dark', len(light) < 60, len(light))
b.stop()
night.unlink(missing_ok=True)
pathlib.Path(shot).unlink(missing_ok=True)
print(sum(ok), 'of', len(ok), 'passed')
sys.exit(not all(ok))
