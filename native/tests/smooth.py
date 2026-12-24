"""How evenly Safari moves.

python tests/smooth.py [--instance name] [--env NAME=VALUE] [--size 1280x900] [--shots folder] [--seconds 4]
                       [--gaps N] [--profile 1] scene...

Every picture that reaches the window is kept with its time (src/profile.cpp, profile_film), and each is put to
the screen's refresh that shows it. --gaps N: also what the main threads did in the N longest pauses of each
scene, and with --profile 1 what took the processor's time. Scenes:

moving            CSS and script animations (tests/smooth/moving.html): pictures a second, how many refreshes
                  each stays, how far each thing is from where it should be
notches           a mouse wheel turned at an even pace (scroll.html): the same for the page's position
pad               the same with a touchpad's small steps
film[:NAME[-mse]] a film from before its start (film.html): what shows in place of it, order and spacing of its
                  pictures. NAME: film60, film30, film1080
start:ADDRESS     a film on a site: its pauses on the screen from its first picture on
resize[:ADDRESS]  the window's edges pulled at an even pace, on the start page or that page: how far the window
                  and its picture are behind. --edges right,corner: only these; --tree 1: what Safari's main
                  thread did meanwhile, ms for each size
cards             rows of pictures as film sites have them (cards.html): a card grows under the pointer, the
                  details open and close; best with --size 1920x1040. --seconds: so many rounds
stream[:QUERY]    a live channel (stream.html): a film, a chat with moving pictures and cards, all in boxes that
                  scroll. Left alone, then with the wheel turning (QUERY short: only that): pictures a second,
                  frames the film lost, the page's stops, the processor's time of each program; then how long a
                  wheel's notch, a letter, a click and the pointer on a card take to show
wall[:QUERY]      a front page that is a wall of films (wall.html): left alone, while the wheel turns, how long
                  a notch takes to show; pictures a second, the page's stops, films' pictures lost, processor
                  time of each program and how often its threads began to run, in all and for each picture (this
                  hardly depends on what else the PC does). QUERY films=6: so many in a row, none: pictures
                  instead of films
drawing[:QUERY]   a drawing program in one large WebGL picture (drawing.html), as Figma's files are: until its
                  shaders are made and the first picture is there, for new and for known ones; the sheet moved
                  by the wheel; and whether shapes come out right. QUERY shaders=80, shapes=400
tabs              Ctrl+Tab between open pages: how long until the other page is there, and what shows in between
sidebar           Safari's own animation

In the background, like safari.py. Films: tests/smooth/make-film.sh build/smooth/films (in WSL).
"""

import ctypes
import functools
import http.server
import io
import json
import os
import re
import pathlib
import struct
import subprocess
import sys
import threading
import time
from ctypes import wintypes
import collections
import numpy as np
from PIL import Image, ImageDraw, ImageFont

here = pathlib.Path(__file__).resolve().parent
repo = here.parent.parent
args = sys.argv[1:]
sys.argv[1:] = []
os.environ.setdefault('CIDER_PROFILE', str(here.parent / 'build' / 'profile'))
os.environ.setdefault('CIDER_SOUND', 'silent')
sys.path.insert(0, str(here))
from window import App, at, build, client, outer, user, gdi
import profile

C = '/Applications/Safari Technology Preview.app/Contents'
F = C + '/Frameworks'
opt = {
    '--instance': 'smooth',
    '--size': '1280x900',
    '--shots': '',
    '--seconds': '4',
    '--insert': '',
    '--gaps': '0',
    '--profile': '',
    '--edges': '',
    '--tree': '',
}
env = []
while args and args[0].startswith('--'):
    if args[0] == '--env':
        env += args[:2]
    else:
        opt[args[0]] = args[1]
    args = args[2:]
seconds = float(opt['--seconds'])
shots = pathlib.Path(opt['--shots']) if opt['--shots'] else None
if shots:
    shots.mkdir(parents=True, exist_ok=True)
k = ctypes.WinDLL('kernel32')
k.OpenFileMappingW.restype = k.MapViewOfFile.restype = ctypes.c_void_p
k.MapViewOfFile.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_size_t]
hz = ctypes.c_int64()
k.QueryPerformanceFrequency(ctypes.byref(hz))
hz = hz.value
ctypes.windll.winmm.timeBeginPeriod(1)


def clock():
    q = ctypes.c_int64()
    k.QueryPerformanceCounter(ctypes.byref(q))
    return q.value / hz


def refresh():  # the time of one, and how long it lasts
    b = ctypes.create_string_buffer(400)
    struct.pack_into('<I', b, 0, 292)
    ctypes.windll.dwmapi.DwmGetCompositionTimingInfo(None, b)
    (period,) = struct.unpack_from('<Q', b, 12)
    (at_,) = struct.unpack_from('<Q', b, 28)
    return at_ / hz, period / hz


@functools.cache
# picture-NUMBER-WIDTHxHEIGHT.jpg: something like a photo; name-NUMBER.png: large letters on nothing
def painted(name):
    n, *size = map(int, re.findall(r'\d+', name))
    r = np.random.default_rng(n)
    b = io.BytesIO()
    if name.startswith('name'):
        q = Image.new('RGBA', (625, 250))
        d = ImageDraw.Draw(q)
        d.text((20, 60), 'Two Friends', 'white', ImageFont.truetype('arialbd.ttf', 96))
        q.save(b, 'PNG')
        return b.getvalue()
    w, h = size
    q = Image.fromarray(r.integers(0, 255, (5, 8, 3), np.uint8)).resize((w, h), 3)
    fine = Image.fromarray(r.integers(0, 255, (h // 4, w // 4, 3), np.uint8)).resize((w, h), 3)
    q = Image.blend(q, fine, 0.25)
    d = ImageDraw.Draw(q)
    d.ellipse((w * 0.55, h * 0.15, w * 0.85, h * 0.9), tuple(map(int, r.integers(60, 255, 3))))
    d.text((w * 0.06, h * 0.7), f'TITLE {n}', 'white', ImageFont.truetype('arialbd.ttf', h // 6))
    q.save(b, 'JPEG', quality=85)
    return b.getvalue()


@functools.cache
def moving(name):  # emote-NUMBER.gif or .webp: small, on nothing, 20 pictures of 40 ms
    n = int(re.findall(r'\d+', name)[0])
    b = io.BytesIO()
    q = []
    c = [int(v) for v in np.random.default_rng(n).integers(90, 255, 3)]
    for i in range(20):
        p = Image.new('RGBA', (56, 56))
        d = ImageDraw.Draw(p)
        a = i * 18 + n * 40
        x = 6 * np.sin(np.radians(a))
        d.ellipse((8 + x, 6, 48 + x, 50), (*c, 255))
        d.pieslice((14 + x, 14, 42 + x, 44), a, a + 120, (20, 20, 30, 255))
        q.append(p)
    q[0].save(
        b,
        name.rsplit('.')[-1].upper(),
        save_all=True,
        append_images=q[1:],
        duration=40,
        loop=0,
        disposal=2,
        **({'lossless': True} if name.endswith('webp') else {}),
    )
    return b.getvalue()


drawing = threading.Lock()


def drawn(name):
    with drawing:
        return moving(name) if name.startswith('emote') else painted(name)


class Page(http.server.SimpleHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *a):
        pass

    def do_GET(self):
        p = self.path.split('?')[0].lstrip('/')
        f = next((q for q in (repo / 'tests/smooth' / p, repo / 'build/smooth/films' / p) if p and q.is_file()), None)
        b = (
            drawn(p)
            if re.match(r'(picture|name|emote)-\d', p)
            else f.read_bytes()
            if f
            else b'<!doctype html><title>start</title>start'
        )
        r = self.headers.get('Range')
        n = len(b)
        first, last = 0, n - 1
        if r:
            x, y = r[6:].split(',')[0].split('-')
            first = int(x) if x else n - int(y)
            last = min(int(y) if x and y else n - 1, n - 1)
        self.send_response(206 if r else 200)
        self.send_header(
            'Content-Type',
            'video/mp4'
            if p.endswith('.mp4')
            else 'image/' + p.rsplit('.')[-1]
            if p[-4:] in ('.jpg', '.png', '.gif', 'webp')
            else 'text/html',
        )
        self.send_header('Cache-Control', 'max-age=600')
        self.send_header('Content-Length', str(last + 1 - first))
        self.send_header('Accept-Ranges', 'bytes')
        if r:
            self.send_header('Content-Range', f'bytes {first}-{last}/{n}')
        # As from far away: 16 KB at a time, 1.2 MB/s
        self.end_headers()
        slow = 'slow' in self.path
        try:
            for i in range(first, last + 1, 16384 if slow else 1 << 30):
                self.wfile.write(b[i : min(last + 1, i + (16384 if slow else 1 << 30))])
                if slow:
                    time.sleep(0.013)
        except OSError:
            pass

    # What a page tells
    def do_POST(self):
        web.said = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        self.send_response(204)
        self.send_header('Content-Length', '0')
        self.end_headers()


class Web(http.server.ThreadingHTTPServer):
    # A page that goes drops its connections
    def handle_error(self, *a):
        pass


web = Web(('127.0.0.1', 0), Page)
web.daemon_threads = True
threading.Thread(target=web.serve_forever, daemon=True).start()
base = f'http://127.0.0.1:{web.server_port}/'
HEAD = struct.Struct('<QiiiiiiQQ')


class Film:  # with Film(...) as f: ...; then f.t (times) and f.p (pictures: n, h, w, 4)
    def __init__(self, x, y, w, h, step=1):
        self.box = x, y, w, h, step

    def __enter__(self):
        x, y, w, h, s = self.box
        ctypes.memmove(film, HEAD.pack(main, x, y, w, h, s, 0, 0, 0), HEAD.size)
        ctypes.c_int.from_address(film + 28).value = 1
        return self

    def __exit__(self, *a):
        ctypes.c_int.from_address(film + 28).value = 0
        time.sleep(0.02)
        n = ctypes.c_uint64.from_address(film + 32).value
        x, y, w, h, s = self.box
        size = 32 + w * h * 4
        raw = np.frombuffer(ctypes.string_at(film + 64, n * size), np.uint8).reshape(n, size)
        self.t = raw[:, :8].copy().view(np.int64)[:, 0] / hz
        self.sizes = raw[:, 8:32].copy().view(np.int32)
        self.p = raw[:, 32:].reshape(n, h, w, 4)[..., 2::-1]


class Watch:  # what the processes do meanwhile (profile.py), and in the pauses between pictures
    def __enter__(self):
        self.on = int(opt['--gaps']) or opt['--profile'] or opt['--tree']
        self.go = threading.Event()
        self.f = {}
        if self.on:
            self.pids = [p[0] for p in profile.processes(opt['--instance'])]
            for p in self.pids:
                (profile.folder / f'{p}.txt').unlink(missing_ok=True)
            profile.signal(self.pids)
        return self

    def __exit__(self, *a):
        if not self.on:
            return
        profile.signal(self.pids)
        end = time.time() + 12
        files = {p: profile.folder / f'{p}.txt' for p in self.pids}
        while time.time() < end and any(not f.exists() for f in files.values()):
            time.sleep(0.1)
        self.f = {p: f.read_text(encoding='utf8', errors='replace') for p, f in files.items() if f.exists()}

    def show(self, times):
        if not self.on:
            return
        if opt['--tree']:
            self.tree(float(opt['--tree']))
        if opt['--profile']:
            profile.show(self.f, of=opt['--profile'] if opt['--profile'] != '1' else '', top=22)
        W = {}
        for f in self.f.values():
            l = [x.split('\t') for x in f.splitlines()]
            W[l[0][2].rsplit('/', 1)[-1]] = [(int(x[1]) / hz, x[2:]) for x in l if x[0] == 'W']
        for a, b in sorted(sorted(zip(times, times[1:]), key=lambda p: p[0] - p[1])[: int(opt['--gaps'])]):
            print(f'\n#### {(b - a) * 1000:.0f} ms without a picture, {a - times[0]:.2f} s after the start')
            for program, w in W.items():
                w = [f for t, f in w if a <= t < b]
                c = collections.Counter()
                if not w or program not in (
                    'Safari Technology Preview',
                    'com.apple.WebKit.WebContent',
                    'com.apple.WebKit.GPU',
                ):
                    continue
                for f in w:
                    c.update(set(profile.name(x) for x in f))
                n = profile.plain([x for x, _ in c.most_common(60)])
                print('  ', program, len(w), 'looks')
                for x, v in c.most_common(60):
                    if v * 100 >= len(w) * 12:
                        print(f'     {v * 100 // len(w):3}%  {n[x][:150]}')


# What Safari's main thread did while the edges were pulled, in ms for each size; down to so many
def tree(self, least):
    for f in self.f.values():
        l = [x.split('\t') for x in f.splitlines()]
        w = [x[2:] for x in l if x[0] == 'W' and any(a <= int(x[1]) / hz <= b for a, b, _ in pulls)]
        ms = sum(b - a for a, b, _ in pulls) * 1000 / max(1, len(w)) / max(1, sum(n for *_, n in pulls))
        root = {}
        names = []
        if not l[0][2].endswith('Safari Technology Preview') or not w:
            continue
        for y in w:
            at_ = root
            last = None
            for z in reversed(y):
                n = profile.name(z)
                if n == last:
                    continue
                last = n
                c = at_.setdefault(n, [0, {}])
                c[0] += 1
                at_ = c[1]

        def gather(t):
            for n, c in t.items():
                if c[0] * ms >= least:
                    names.append(n)
                    gather(c[1])

        def draw(t, depth):  # a function that does nothing but call another one is left out
            for n, c in sorted(t.items(), key=lambda x: -x[1][0]):
                if c[0] * ms < least:
                    continue
                plain_ = depth and any(d[0] > 0.96 * c[0] for d in c[1].values())
                if not plain_:
                    print(f'  {c[0] * ms:6.1f} {" " * depth}{q[n][:150]}')
                draw(c[1], depth + (not plain_))

        gather(root)
        q = profile.plain(names)
        draw(root, 0)


Watch.tree = tree
pulls = []


def press(*codes):
    for c in codes:
        user.PostMessageW(main, 0x100, c, 1 | user.MapVirtualKeyW(c, 0) << 16)
    for c in reversed(codes):
        user.PostMessageW(main, 0x101, c, 0xC0000001 - (1 << 32) | user.MapVirtualKeyW(c, 0) << 16)


def go(url, wait=2.5):
    press(0x11, ord('L'))
    time.sleep(0.25)
    for c in url:
        v = user.VkKeyScanW(ord(c))
        press(*([0x10] if v >> 8 & 1 else []), v & 255)
        time.sleep(0.004)
    time.sleep(0.3)
    press(13)
    time.sleep(wait)


def whole():  # the window as it is: a picture is asked for by painting it again
    x, y, W, H = client(main)
    with Film(0, 0, W, H) as f:
        user.InvalidateRect(ctypes.c_void_p(main), None, False)
        time.sleep(0.15)
    return f.p[-1]


def corner():  # of the page: the magenta square
    for _ in range(40):
        p = whole().astype(int)
        y, x = np.nonzero((p[..., 0] > 200) & (p[..., 1] < 60) & (p[..., 2] > 200))
        if len(x) >= 12:
            return int(x.min()), int(y.min())
        time.sleep(0.1)
    raise SystemExit('the page did not come')


def picture(name, p):
    if shots:
        Image.fromarray(np.ascontiguousarray(p)).save(shots / f'{name}.png')


def shown(t):  # the refresh each is first seen at; of several in one only the last is seen
    v, d = refresh()
    n = np.ceil((np.asarray(t) - v) / d).astype(int)
    keep = np.append(n[1:] != n[:-1], True)
    return n, keep, d


def spacing(name, t, more=''):
    if len(t) < 3:
        print(f'{name:22} only {len(t)} pictures', more, flush=True)
        return
    n, keep, d = shown(t)
    g = np.diff(t) * 1000
    s = np.diff(n[keep])
    c = np.bincount(np.minimum(s, 9), minlength=10)
    print(
        f'{name:22} {(len(t) - 1) / (t[-1] - t[0]):5.1f}/s  spacing ms: middle {np.median(g):.1f}, 95% {np.percentile(g, 95):.1f}, 99% {np.percentile(g, 99):.1f}, worst {g.max():.1f}  refreshes each stays: {" ".join(f"{i}{chr(43) if i == 9 else str()}:{x}" for i, x in enumerate(c) if x)} {more}',
        flush=True,
    )


def error(t, x, speed):  # ms between where a thing is and where an even movement would have it, when it is seen
    n, keep, d = shown(t)
    s = n * d
    ok = keep & np.isfinite(x)
    s, x = s[ok], x[ok]
    r = []
    way = np.sign(np.diff(x))
    a = 0
    for i in range(1, len(x)):  # each stretch in one direction
        if i == len(x) - 1 or way[i] * way[i - 1] < 0:
            if i - a > 12:
                q = slice(a + 1, i - 1)
                f = np.polyfit(s[q] - s[a], x[q], 1)
                r.append(np.abs(x[q] - np.polyval(f, s[q] - s[a])) / speed * 1000)
            a = i
    r = np.concatenate(r) if r else np.array([np.nan])
    return f'middle {np.median(r):.1f} 95% {np.percentile(r, 95):.1f} worst {r.max():.1f}'


def scene_moving(_):
    go(base + 'moving.html')
    x, y = corner()
    with Watch() as look, Film(x, y, 640, 72) as f:
        time.sleep(seconds)
    look.show(list(f.t))
    spacing('moving', f.t)
    g = 255 - f.p.mean(3)
    w = np.arange(640)
    for i, name in enumerate(('css transform', 'css opacity', 'script left', 'script transform', 'element.animate')):
        row = g[:, 4 + 4 + 12 * i + 3]  # the middle of its 8 lines
        if i == 1:
            print(
                f'    {name:18} ms from an even change: {error(f.t, row[:, 300], 255 / 2)}   different pictures {len(np.unique(row[:, 300]))}'
            )
            continue
        m = row.sum(1)
        at_ = np.where(m > 0, (row * w).sum(1) / np.maximum(m, 1), np.nan)
        same = np.mean(np.abs(np.diff(at_)) < 0.01) * 100
        print(
            f'    {name:18} ms from an even movement: {error(f.t, at_, 300)}   the same place as before in {same:.0f}% of the pictures',
            flush=True,
        )
    picture('moving', f.p[len(f.p) // 2])
    if shots:
        np.savez_compressed(shots / 'moving.npz', t=f.t, p=f.p[:, 11::12])


def scrolled(name, turn):
    go(base + 'scroll.html', 4)
    X, Y, W, H = client(main)
    p = whole()
    cy = H * 2 // 3
    row = p[cy].astype(int)
    v = (row[:, 0] << 16 | row[:, 1] << 8 | row[:, 2]) - 0x400000
    near = [
        x
        for x in range(2, 600)
        if 0 < v[x] < 40000 and v[x] == v[x + 1] and p[cy + 1, x].astype(int) @ [65536, 256, 1] - 0x400000 == v[x] + 1
    ]
    if not near:
        picture(name + '-lost', p)
        print(name, 'the ruler was not found')
        return
    with Watch() as look, Film(near[1], cy - 100, 1, 200) as f:
        turn(X + W // 2, Y + H // 2)
        time.sleep(0.5)
    q = f.p[:, 100, 0].astype(int) @ [65536, 256, 1] - 0x400000
    bad = (q < 0) | (q > 200000)
    y = np.where(bad, np.nan, q)
    moved = np.append(True, np.diff(np.where(bad, -1, q)) != 0)
    t = f.t[moved]
    y = y[moved]
    steps = np.abs(np.diff(y))
    steps = steps[np.isfinite(steps)]
    spacing(
        name,
        t,
        f' step in points: middle {np.median(steps):.0f}, 95% {np.percentile(steps, 95):.0f}, worst {steps.max():.0f}; {bad.sum()} pictures with nothing there',
    )
    look.show(list(t))
    if shots:
        np.savetxt(shots / f'{name}.txt', np.c_[(t - t[0]) * 1000, y], fmt='%.1f')


def scene_notches(_):  # 8 notches a second, as a hand turns it
    def turn(x, y):
        for i in range(int(seconds * 8)):
            user.PostMessageW(main, 0x20A, ctypes.c_size_t(-120 << 16 & 0xFFFF0000), at(x, y))
            time.sleep(0.125)

    scrolled('notches', turn)


def scene_pad(_):
    def turn(x, y):
        end = clock() + seconds
        n = 0
        b = clock()
        while clock() < end:
            user.PostMessageW(main, 0x20A, ctypes.c_size_t(-20 << 16 & 0xFFFF0000), at(x, y))
            n += 1
            time.sleep(max(0, b + n / 125 - clock()))

    scrolled('pad', turn)


def scene_film(which):
    which = which or 'film60'
    name, _, mse = which.partition('-')
    go(base + 'moving.html', 1)
    go(base + 'film.html?f=' + name + ('&mse=1' if mse else ''), 0.3)
    x, y = corner()

    def kind(p):
        return (
            'green'
            if (p[..., 1] > 130).all() and (p[..., [0, 2]] < 60).all()
            else 'black'
            if p.max() < 12
            else 'white'
            if p.min() > 243
            else 'film'
        )

    # every 20th point, on the middle of the squares that carry the number: 48 x 27
    with Film(x + 10, y + 4 + 10, 48, 27, 20) as f:
        time.sleep(seconds + 2)
    a = f.p
    what = np.array([kind(p[:, 24:]) for p in a])
    b = a[:, 26, :32:2].mean(2) > 128
    number = (b * (1 << np.arange(16))).sum(1)
    first = next((i for i, w in enumerate(what) if w == 'film'), None)
    runs = []
    for i, w in enumerate(what):
        if not runs or runs[-1][0] != w:
            runs.append([w, f.t[i], 0])
        runs[-1][2] += 1
    print(
        f'{which}: shown one after the other:',
        ', '.join(f'{w} x{n} ({(t - f.t[0]) * 1000:.0f} ms)' for w, t, n in runs[:12]),
    )
    if first is None:
        picture(which, a[-1])
        return
    i = np.nonzero(what == 'film')[0]
    n = number[i]
    new = np.append(True, np.diff(n) != 0)
    t, n = f.t[i][new], n[new]
    early = t < t[0] + 1
    back = int((np.diff(n) < 0).sum())
    rate = 30 if '30' in name else 60
    spacing(which + ', 1st second', t[early])
    spacing(which + ', later', t[~early])
    d = np.diff(n)
    print(
        f'    first numbers {" ".join(map(str, n[:24]))}\n    backwards {back}, left out in the first second {int(np.maximum(d[: early.sum() - 1] - 1, 0).sum())}, later {int(np.maximum(d[early.sum() - 1 :] - 1, 0).sum())} of {n[-1] - n[early.sum() - 1]}; ms from its time, after the first second: {error(t[~early], n[~early].astype(float), rate)}',
        flush=True,
    )
    if shots:  # its first pictures, small, from left to right and down
        q = [np.pad(p, ((0, 1), (0, 1), (0, 0)), constant_values=255) for p in a[max(0, first - 2) : first + 34]]
        q += [np.zeros_like(q[0])] * (-len(q) % 9)
        picture(
            which + '-start',
            np.repeat(
                np.repeat(np.concatenate([np.concatenate(q[i : i + 9], 1) for i in range(0, len(q), 9)]), 4, 0), 4, 1
            ),
        )


# A film on a site: its pauses on the screen from its first picture on. Every 10th point of where YouTube has its
# player
def scene_start(url):
    # Its process is there then, and can be watched
    W, H = 90, 60
    go('/'.join(url.split('/')[:3]) + '/', 7)
    with Film(10, 100, W, H, 10) as f, Watch() as look:
        go(url, 9)
    # Not a cursor or a bar
    t = f.t
    far = np.array([0] + [int((np.abs(a.astype(int) - b.astype(int)).max(2) > 3).sum()) for a, b in zip(f.p, f.p[1:])])
    new = np.nonzero(far > 40)[0]
    t = t[new]
    begin = next((i for i in range(len(t) - 24) if t[i + 24] - t[i] < 1.6), None)
    if begin is None:
        print('start: no film', len(t))
        picture('start', whole())
        return
    t = t[begin:]
    g = np.diff(t)
    print(
        f'start: film {t[0] - f.t[0]:.1f} s after the address; pauses over 60 ms: '
        + (', '.join(f'{q * 1000:.0f} ms at {x - t[0]:.2f} s' for x, q in zip(t, g) if q > 0.06) or 'none')
    )
    spacing('start, first 3 s', t[t < t[0] + 3])
    spacing('start, later', t[t >= t[0] + 3])
    look.show(t)
    if shots:  # what was on the screen, every 60 ms from half a second before the film
        k = np.searchsorted(f.t, t[0] - 0.5 + np.arange(60) * 0.06, 'right') - 1
        q = [np.pad(f.p[max(0, x)], ((0, 2), (0, 2), (0, 0)), constant_values=(255 if x % 2 else 128)) for x in k]
        picture(
            'start',
            np.repeat(
                np.repeat(np.concatenate([np.concatenate(q[x : x + 10], 1) for x in range(0, 60, 10)]), 2, 0), 2, 1
            ),
        )


def scene_stream(query):
    from processes import processes

    web.said = {}
    go(base + 'stream.html' + (query and '?' + query), 3)
    x, y = corner()
    z = user.GetDpiForWindow(main) / 96
    end = clock() + 20
    while clock() < end and web.said.get('t', 0) < 3 and 'none' not in query:
        time.sleep(0.1)
    X, Y, W, H = client(main)

    def told():
        return (time.sleep(0.6), web.said)[1]

    def cpu():
        return sum(
            (
                collections.Counter({re.sub(r'\W.*', '', p[1].replace('com.apple.', '').replace('WebKit.', '')): p[6]})
                for p in processes(opt['--instance'])
            ),
            collections.Counter(),
        )

    def notch(d, px, py):
        return user.PostMessageW(main, 0x20A, ctypes.c_size_t(d << 16 & 0xFFFF0000), at(X + int(px), Y + int(py)))

    def lp(r, f=0.5):
        return at(round(x + (r[0] + r[2] * f) * z), round(y + (r[1] + r[3] * f) * z))

    q = told()
    hx, hy = x + 300 * z, y + 300 * z

    def part(name, act):
        a, c, t = told(), cpu(), clock()
        with Watch() as look, Film(0, 0, 1, 1) as f:
            act()
        s = clock() - t
        e, b = cpu(), told()
        n = b['stops'][len(a['stops']) :]
        spacing('stream, ' + name, f.t)
        used = {k_: (v - c.get(k_, 0)) / s * 100 for k_, v in e.items()}
        print(
            f"    film: {b['lost'] - a['lost']} of {b['all'] - a['all']} pictures lost | the page stopped {len(n)} times for over 50 ms, worst {max(n, default=0)} | processor {sum(used.values()):.0f}%: "
            + ', '.join(f'{k_} {v:.0f}' for k_, v in sorted(used.items(), key=lambda i: -i[1]) if v >= 1),
            flush=True,
        )
        look.show(list(f.t))

    def turn():  # down and up again by three notches, so that the film stays in sight
        for i in range(int(seconds * 8)):
            notch(-120 if i // 3 % 2 == 0 else 120, hx, hy)
            time.sleep(0.125)

    part('left alone', lambda: time.sleep(seconds))
    part('wheel turning', turn)
    time.sleep(1)
    q = told()
    if 'short' in query:
        return

    def answer(name, r, acts):  # ms from an input to the first change in that part of the window
        got = []
        s = 4
        box = (
            int(x + r[0] * z) + 2,
            int(y + r[1] * z) + 2,
            max(1, int(r[2] * z - 4) // s),
            max(1, int(min(r[3] * z, H - y - r[1] * z) - 4) // s),
            s,
        )
        for act in acts:
            with Film(*box) as f:
                user.InvalidateRect(ctypes.c_void_p(main), None, False)
                time.sleep(0.15)
                t = clock()
                act()
                time.sleep(0.45)
            i = max(1, np.searchsorted(f.t, t))
            first = next((f.t[j] - t for j in range(i, len(f.t)) if (f.p[j] != f.p[i - 1]).any()), None)
            got.append(1000 * first if first else np.nan)
        got = np.array(got)
        no = np.isnan(got).sum()
        print(
            f'    {name:16} '
            + (
                f'shows after {np.nanmedian(got):4.0f} ms, worst {np.nanmax(got):4.0f}'
                if no < len(got)
                else 'does not show'
            )
            + (f'; {no} of {len(got)} did not show' if no else ''),
            flush=True,
        )

    def mouse(m, w_, p):
        return user.PostMessageW(main, m, w_, p)

    def click(r):
        p = lp(r)
        mouse(0x200, 0, p)
        mouse(0x201, 1, p)
        mouse(0x202, 0, p)

    answer('a notch', q['cards'], [lambda d=d: notch(d, hx, hy) for d in (-120, 120) * 5])
    click(q['say'])
    time.sleep(0.4)
    answer('a letter', q['say'], [lambda c=c: press(ord(c)) for c in 'ABCDEFGHIJ'])
    answer('a click', q['hit'], [lambda: click(q['hit'])] * 10)
    answer(
        'pointer on a card',
        q['card'],
        [lambda f=f: mouse(0x200, 0, lp(q['card'] if f else q['hit'])) for f in (1, 0) * 5],
    )
    picture('stream', whole())


def used():  # processor time of each program so far; how often threads began to run, and the PC's own times
    from processes import processes, switches

    l = processes(opt['--instance'])
    r = collections.Counter()
    for p in l:
        r[re.sub(r'\W.*', '', p[1].replace('com.apple.', '').replace('WebKit.', ''))] += p[6]
    return r, switches({p[0] for p in l})


def scene_wall(query):
    web.said = {}
    go(base + 'wall.html' + (query and '?' + query), 3)
    x, y = corner()
    X, Y, W, H = client(main)
    hx, hy = X + W // 2, Y + H * 2 // 3

    def notch(d):
        return user.PostMessageW(main, 0x20A, ctypes.c_size_t(d << 16 & 0xFFFF0000), at(hx, hy))

    def told():
        return (time.sleep(0.6), web.said)[1]

    def part(name, act):
        a, (c, w), t = told(), used(), clock()
        with Watch() as look, Film(0, 0, 1, 1) as f:
            act()
        s = clock() - t
        (e, z), b = used(), told()
        n = b['stops'][len(a['stops']) :]
        spacing('wall, ' + name, f.t)
        u = {k_: (v - c.get(k_, 0)) / s * 100 for k_, v in e.items()}
        busy = z[1] - w[1]
        print(
            f"    {b['films']} films, {b['moving']} of them move | the page: {(b['turns'] - a['turns']) / (b['t'] - a['t']) * 1000:.0f} pictures/s, stopped {len(n)} times for over 50 ms, worst {max(n, default=0)} | processor {sum(u.values()):.0f}%: "
            + ', '.join(f'{k_} {v:.0f}' for k_, v in sorted(u.items(), key=lambda i: -i[1]) if v >= 1)
            + f' | threads began to run {(z[0] - w[0]) / s:.0f} times a second, {(z[0] - w[0]) / max(1, len(f.t)):.0f} for each picture; {sum(u.values()) / 100 * s / max(1, len(f.t)) * 1000:.0f} ms of processor for each | the PC {100 * busy / max(0.01, busy + z[2] - w[2]):.0f}% busy',
            flush=True,
        )
        look.show(list(f.t))

    def turn(d, n):
        for _ in range(n):
            notch(d)
            time.sleep(0.0625)

    part('left alone', lambda: time.sleep(seconds))
    n = int(seconds * 16)
    part('wheel turning', lambda: turn(-120, n))
    part('the same way back', lambda: turn(120, n))
    time.sleep(1)
    picture('wall', whole())
    got = []
    for i in range(12):
        # The headline and what is below it: nothing there moves by itself
        with Film((x + 400) & ~3, y + 300, 40, 40, 8) as f:
            time.sleep(0.1)
            t = clock()
            notch(-120 if i % 2 == 0 else 120)
            time.sleep(0.4)
        i0 = max(1, np.searchsorted(f.t, t))
        got.append(next((1000 * (f.t[j] - t) for j in range(i0, len(f.t)) if (f.p[j] != f.p[i0 - 1]).any()), np.nan))
    print(
        f'    a notch shows after {np.nanmedian(got):.0f} ms, worst {np.nanmax(got):.0f}'
        + (f'; {np.isnan(got).sum()} did not show' if np.isnan(got).any() else ''),
        flush=True,
    )


def scene_drawing(query):
    web.said = {}
    X, Y, W, H = client(main)

    def wheel(d):
        return user.PostMessageW(main, 0x20A, ctypes.c_size_t(d << 16 & 0xFFFF0000), at(X + W // 2, Y + H // 2))

    opened = []
    for name, more in ('new shaders', 'fresh'), ('known shaders', 'again=1'), ('known shaders', 'again=2'):
        page = '?' + '&'.join(filter(None, (query, more)))
        go(base + 'drawing.html' + page, 0)
        end = clock() + 60
        while not (web.said.get('page') == page and web.said.get('first')) and clock() < end:
            time.sleep(0.2)
        time.sleep(1)
        s = web.said
        opened.append(s)
        print(
            f"drawing, {name}: made after {s.get('compiled', -1):.0f} ms, first picture after {s.get('first', -1):.0f} ms"
            + ''.join('; WRONG: ' + x for x in s.get('wrong', ['no picture'])),
            flush=True,
        )
    picture('drawing', whole())
    a, (c, w), t = web.said, used(), clock()
    n = int(seconds * 60)
    with Watch() as look, Film(0, 0, 1, 1) as f:
        for i in range(n):
            wheel(40 if i < n / 4 or i >= n * 3 / 4 else -40)
            time.sleep(0.0155)
    s = clock() - t
    (e, z), b = used(), (time.sleep(0.6), web.said)[1]
    spacing('drawing, the sheet moved', f.t)
    u = {k_: (v - c.get(k_, 0)) / s * 100 for k_, v in e.items()}
    busy = z[1] - w[1]
    pictures = max(1, len(f.t))
    print(
        f"    the page: {(b['turns'] - a['turns']) / s:.0f} pictures/s | processor {sum(u.values()):.0f}%: "
        + ', '.join(f'{k_} {v:.0f}' for k_, v in sorted(u.items(), key=lambda i: -i[1]) if v >= 1)
        + f'; {sum(u.values()) / 100 * s / pictures * 1000:.0f} ms for each picture | the PC {100 * busy / max(0.01, busy + z[2] - w[2]):.0f}% busy',
        flush=True,
    )
    look.show(list(f.t))
    got = []
    for i in range(12):
        with Film((W // 2 - 300) & ~3, H // 2 - 200, 75, 50, 8) as f:
            time.sleep(0.1)
            t = clock()
            wheel(-120 if i % 2 == 0 else 120)
            time.sleep(0.4)
        i0 = max(1, np.searchsorted(f.t, t))
        got.append(next((1000 * (f.t[j] - t) for j in range(i0, len(f.t)) if (f.p[j] != f.p[i0 - 1]).any()), np.nan))
    print(
        f'    a notch shows after {np.nanmedian(got):.0f} ms, worst {np.nanmax(got):.0f}'
        + (f'; {np.isnan(got).sum()} did not show' if np.isnan(got).any() else ''),
        flush=True,
    )


def scene_cards(_):
    go(base + 'cards.html', 4)
    x, y = corner()
    W, H = client(main)[2:]
    s = 8
    z = user.GetDpiForWindow(main) / 96
    w, h = (W - x - 6) // s, (H - y - 1) // s
    got = collections.defaultdict(list)

    def lp(px, py):
        return at(x + round(px * z), y + round(py * z))

    def point(px, py):
        return user.PostMessageW(main, 0x200, 0, lp(px, py))

    # The first of the picked points is the page's own mark: green while something moves, blue once it is there
    def part(name, act, most=6):
        with Film(x + 6, y + 1, w, h, s) as f:
            t0 = clock()
            act()
            end = t0 + most
            while clock() < end:
                time.sleep(0.02)
                n = ctypes.c_uint64.from_address(film + 32).value
                if n and end == t0 + most:
                    b = ctypes.string_at(film + 64 + (n - 1) * (32 + w * h * 4) + 32, 4)
                    green = locals().get('green') or (b[1] > 100 and b[0] < 60)
                    end = clock() + 0.35 if green and b[0] > 200 and b[1] < 60 else end
        m = f.p[:, 0, 0].astype(int)
        on = (m[:, 1] > 100) & (m[:, 2] < 60)
        there = np.nonzero((m[:, 2] > 200) & (m[:, 1] < 60) & (f.t > t0))[0]
        first = np.nonzero(on)[0]
        if not len(first) or not len(there := there[there > first[0]]):
            print(f'    {name}: nothing moved')
            picture(name + '-stuck', whole())
            return
        i, j = first[0], there[0]
        new = np.array([k for k in range(i, j + 1) if k == i or (f.p[k] != f.p[k - 1]).any()])
        t = f.t[new]
        last = f.t[max([k for k in range(1, len(f.t)) if (f.p[k] != f.p[k - 1]).any()], default=j)]
        got[name].append(
            (
                len(t) / (t[-1] - t[0]) if len(t) > 1 else 0,
                len(t),
                (t[0] - t0) * 1000,
                (t[-1] - t0) * 1000,
                np.diff(t).max() * 1000 if len(t) > 1 else 0,
                (last - t0) * 1000,
            )
        )
        if shots and len(got[name]) == 1:
            picture(name, whole())

    point(20, 20)
    with Watch() as look:
        for i in range(int(seconds)):
            cx, cy = 60 + 296 * (1 + i % 4) + 144, 90 + 74 + 81 + 236 * (1 + i % 2)
            part('card in', lambda: point(cx, cy))
            time.sleep(0.2)
            point(cx + 187, cy + 89)
            time.sleep(0.1)

            def click():
                user.PostMessageW(main, 0x201, 1, lp(cx + 187, cy + 89))
                time.sleep(0.03)
                user.PostMessageW(main, 0x202, 0, lp(cx + 187, cy + 89))

            part('details open', click)
            time.sleep(0.3)
            point(20, 20)
            part('details close', lambda: press(27))
            time.sleep(0.4)
    look.show([])
    for name, r in got.items():
        m = np.median(np.array(r), 0)
        print(
            f'{name:14} {m[0]:5.1f} pictures/s ({m[1]:.0f}), first after {m[2]:.0f} ms, there after {m[3]:.0f} ms, last change {m[5]:.0f} ms, longest wait {m[4]:.0f} ms  [{", ".join(f"{q[0]:.0f}" for q in r)}]',
            flush=True,
        )


def scene_tabs(_):
    go(base + 'moving.html', 1.5)
    for page in ('scroll.html', 'film.html?f=film30'):
        press(0x11, ord('T'))
        time.sleep(1.5)
        go(base + page, 3)
    x, y, W, H = client(main)
    s = 8
    w, h = W // s, H // s
    times = []
    look = Watch()
    look.__enter__()
    for i in range(9):
        with Film(0, 0, w, h, s) as f:
            t0 = clock()
            press(0x11, 9)
            time.sleep(0.9)
        a = f.p[:, 16:].astype(int)
        if not len(a):
            print('    nothing changed')
            continue
        end = np.array([np.mean(np.abs(q - a[-1]).max(2) > 24) for q in a])
        there = int(np.argmax(end < 0.12))
        times.append((f.t[there] - t0) * 1000)
        print(
            f'    switch {i}: first change after {(f.t[0] - t0) * 1000:.0f} ms, the page after {times[-1]:.0f} ms; different from the end: {" ".join(f"{(f.t[j] - t0) * 1000:.0f}:{e * 100:.0f}%" for j, e in enumerate(end[:14]))}',
            flush=True,
        )
        if shots and i in (3, 4, 5):
            picture(f'tabs-{i}', np.concatenate([np.concatenate([p, np.zeros_like(p[:, :2])], 1) for p in f.p[:8]], 1))
    print(
        f'tabs: the other page is there after {np.median(times):.0f} ms in the middle, {max(times):.0f} at worst',
        flush=True,
    )
    look.__exit__()
    look.show([])


def scene_sidebar(_):
    go(base + 'scroll.html', 3)
    x, y, W, H = client(main)
    look = Watch()
    look.__enter__()
    for i in range(4):
        with Film(0, H // 2, W, 1) as f:
            t0 = clock()
            press(0x11, 0x10, ord('L'))
            time.sleep(1.3)
        m = np.append(True, np.any(np.diff(f.p.reshape(len(f.p), -1).astype(int), axis=0), 1)) if len(f.p) else []
        spacing(
            f'sidebar {i}', f.t[m] if len(f.p) else [], f'first after {(f.t[0] - t0) * 1000:.0f} ms' if len(f.p) else ''
        )
    look.__exit__()
    look.show([])
    picture('sidebar', whole())
    if shots:  # what one opening and one closing look like
        s = 4
        q = []
        for i in range(2):
            with Film(0, 0, W // s, H // s, s) as f:
                press(0x11, 0x10, ord('L'))
                time.sleep(1.3)
            k = np.linspace(0, len(f.p) - 1, 8).astype(int) if len(f.p) else []
            q.append(np.concatenate([np.pad(f.p[j], ((0, 2), (0, 2), (0, 0)), constant_values=128) for j in k], 1))
            print('    pictures at ms:', [round((f.t[j] - f.t[0]) * 1000) for j in k])
        picture('sidebar-moves', np.concatenate(q, 0))


def grab(h):  # the window as Windows shows it
    l, t, r, b = outer(h)
    W, H = r - l, b - t
    dc = gdi.CreateCompatibleDC(None)
    bits = ctypes.c_void_p()
    bitmap = gdi.CreateDIBSection(
        dc, struct.pack('<IiiHHIIiiII', 40, W, -H, 1, 32, 0, 0, 0, 0, 0, 0), 0, ctypes.byref(bits), None, 0
    )
    gdi.SelectObject(dc, bitmap)
    user.PrintWindow(h, dc, 2)
    gdi.GdiFlush()
    q = Image.frombuffer('RGB', (W, H), ctypes.string_at(bits.value, W * H * 4), 'raw', 'BGRX', 0, 1)
    gdi.DeleteDC(dc)
    gdi.DeleteObject(bitmap)
    return q


# An edge pulled at an even pace: where it should be, where the window's is and how large its picture is, at each
# refresh
def scene_resize(url):
    if url:
        go(url, 9)
    else:
        press(0x11, ord('T'))
        time.sleep(3)  # Safari's start page

    def sw(x, y, W, H):
        return user.SetWindowPos(main, None, x, y, W, H, 0x14)

    l, t, r, b = outer(main)
    speed = 700
    look_ = Watch()
    look_.__enter__()
    for edge, code, dx, dy in (
        ('right', 2, 1, 0),
        ('left', 1, -1, 0),
        ('bottom', 6, 0, 1),
        ('top', 3, 0, -1),
        ('corner', 8, 1, 1),
    ):
        if opt['--edges'] and edge not in opt['--edges']:
            continue
        l, t, r, b = 60, 60, 60 + 1100, 60 + 760
        sw(l, t, r - l, b - t)
        time.sleep(1.2)
        at_, period = refresh()

        def path(s):
            return speed * (s if s < 0.5 else 1 - s if s < 1 else 0)

        seen = []
        stop = threading.Event()
        steps = []

        def look():
            n = np.ceil((clock() - at_) / period) + 0.6
            while not stop.is_set():
                time.sleep(max(0, at_ + n * period - clock()))
                q = outer(main)
                seen.append((clock(), q))
                n = max(n + 1, np.ceil((clock() - at_) / period - 0.6) + 0.6)

        watch = threading.Thread(target=look)
        user.PostMessageW(main, 0x231, 0, 0)
        user.SendMessageW(main, 0x214, code, ctypes.addressof(wintypes.RECT(l, t, r, b)))

        def pull():
            n = 0
            while (s := clock() - t0) < 1:
                d = round(path(s))
                x0, y0, x1, y1 = l - d * (dx < 0), t - d * (dy < 0), r + d * (dx > 0), b + d * (dy > 0)
                sw(x0, y0, x1 - x0, y1 - y0)
                steps.append(clock() - t0 - s)
                n += 1
                if n * 0.004 > s:
                    time.sleep(max(0, t0 + n * 0.004 - clock()))
                n = max(n, int((clock() - t0) / 0.004))

        with Film(0, 0, 1, 1) as f:
            watch.start()
            t0 = clock()
            pull()
            time.sleep(0.6)
            stop.set()
            watch.join()
        user.PostMessageW(main, 0x232, 0, 0)
        i = 0 if dx else 1
        T = np.array([x for x, _ in seen]) - t0
        wide = np.array([q[2 + i] - q[i] for _, q in seen]) - ((r - l) if not i else (b - t))
        go_ = (T > 0.03) & (T < 1)
        want = np.array([path(x) for x in T])
        moved = np.abs(np.diff(wide[go_]))
        S = f.sizes
        F_ = f.t - t0
        plus = S[0][i]

        def inner(c):
            return np.array([S[max(0, np.searchsorted(F_, x) - 1)][c + i] - plus for x in T]) if len(S) else wide * 0

        def lag(v):
            return f'behind by {np.median(np.abs(want - v)[go_]):.0f} px, 95% {np.percentile(np.abs(want - v)[go_], 95):.0f}, worst {np.abs(want - v)[go_].max():.0f}'

        trail = np.abs(wide - inner(2))[go_]
        sizes_ = len({tuple(q[2:4]) for q, x in zip(S, F_) if 0 < x < 1.02})
        web_ = len({tuple(q[4:6]) for q, x in zip(S, F_) if 0 < x < 1.02})
        pulls.append((t0, t0 + 1, sizes_))
        print(
            f'resize {edge:7} window {lag(wide)}; moves in {(moved > 0).sum()} of {len(moved)} refreshes, step 95% {np.percentile(moved, 95):.0f}, worst {moved.max()} px; a step takes {np.median(steps) * 1000:.1f} ms, worst {max(steps) * 1000:.0f} | picture {lag(inner(2))}; between the edge and the picture {np.mean(trail):.0f} px, 95% {np.percentile(trail, 95):.0f}, page {np.mean(np.abs(wide - inner(4))[go_]):.0f}; {sizes_} sizes, the page {web_}',
            flush=True,
        )
        if shots:
            np.savetxt(
                shots / f'resize-{edge}-{(url or "start").split("//")[-1].split("/")[0]}.txt',
                np.c_[T * 1000, want, wide, inner(2), inner(4)],
                fmt='%.1f',
                header='ms asked window picture page',
            )
        if shots:  # once more, not measured: what is on the screen meanwhile
            sw(l, t, r - l, b - t)
            time.sleep(0.8)
            user.PostMessageW(main, 0x231, 0, 0)
            t0 = clock()
            puller = threading.Thread(target=pull)
            puller.start()
            q = []
            while puller.is_alive():
                q.append(grab(main))
                time.sleep(0.02)
            puller.join()
            user.PostMessageW(main, 0x232, 0, 0)
            dark = [100 * (np.array(x).max(2) < 12).mean() for x in q]
            W, H = max(x.width for x in q), max(x.height for x in q)
            sheet = Image.new('RGB', (W // 3 * 4, H // 3 * 3), (255, 0, 255))
            for j, m in enumerate(np.linspace(0, len(q) - 1, 12).astype(int)):
                sheet.paste(q[m].resize((q[m].width // 3, q[m].height // 3)), (j % 4 * (W // 3), j // 4 * (H // 3)))
            sheet.save(shots / f'resize-{edge}-{(url or "start").split("//")[-1].split("/")[0]}.png')
            page = [np.array(x)[150:600, 150:700] for x in q]
            new = sum(bool((x != y).any()) for x, y in zip(page, page[1:]))
            print(
                f'    {len(q)} looks at the window: black {min(dark):.1f} to {max(dark):.1f} % of it, the page changed {new} times'
            )
    look_.__exit__()
    look_.show([])


begin = clock()
a = App(
    '--instance',
    opt['--instance'],
    '--env',
    f'DYLD_FRAMEWORK_PATH={F}',
    '--env',
    f'DYLD_LIBRARY_PATH={F}',
    '--env',
    'DYLD_INSERT_LIBRARIES=/usr/local/lib/libsafari_compat.dylib' + opt['--insert'],
    *env,
    C + '/MacOS/Safari Technology Preview',
    base,
)
a.timer.cancel()
try:
    while not a.windows() and a.p.poll() is None and clock() < begin + 60:
        time.sleep(0.05)
    main = a.windows()[0]
    film = k.MapViewOfFile(k.OpenFileMappingW(6, 0, f'Local\\cider-film-{a.p.pid}'), 6, 0, 0, 0)
    time.sleep(3)
    w, h = map(int, opt['--size'].split('x'))
    user.SetWindowPos(ctypes.c_void_p(main), None, 0, 0, w, h, 0x16)
    time.sleep(1.5)
    print(
        f'window after {clock() - begin:.1f} s; the screen: {1 / refresh()[1]:.2f} refreshes a second; the window: {client(main)[2:]}, {user.GetDpiForWindow(main)} dpi',
        flush=True,
    )
    for s in args or ['moving', 'notches', 'pad', 'film']:
        kind, _, v = s.partition(':')
        globals()['scene_' + kind](v)
finally:
    (build / f'{opt["--instance"]}.log').write_text('\n'.join(a.lines), encoding='utf8')
    a.p.kill()
    subprocess.run([build / 'cider.exe', '--instance', opt['--instance'], 'stop'], capture_output=True, timeout=60)
