"""How fast Safari feels.

python tests/bench.py [--instance name] [--env NAME=VALUE] [--profile load|idle|scroll] [--times n]
                      [--only load|type] [--size 2560x1400] [address...]

For each address, from a small local page: seconds from Return to the first picture of the new page and to the
last big change within 8 s, processor time of all processes meanwhile; then with the page left alone, and while
the wheel turns: pictures a second and how much of one processor Safari's processes use.
--gaps N (with --profile scroll): what the main threads did in the N longest pauses between two pictures.
--only type: how long a typed letter takes to show.
--profile also shows what the processes did in that part (profile.py). In the background, like safari.py.
"""

import ctypes
import http.server
import os
import pathlib
import struct
import subprocess
import sys
import threading
import time

here = pathlib.Path(__file__).resolve().parent
args = sys.argv[1:]
sys.argv[1:] = []
os.environ.setdefault('CIDER_PROFILE', str(here.parent / 'build' / 'profile'))
from window import App, at, build, capture, client, user
import profile
from processes import processes

C = '/Applications/Safari Technology Preview.app/Contents'
F = C + '/Frameworks'
opt = {'--instance': 'bench', '--profile': '', '--times': '1', '--wait': '8'}
env = []
while args and args[0].startswith('--'):
    if args[0] == '--env':
        env += args[:2]
    else:
        opt[args[0]] = args[1]
    args = args[2:]
sites = args or [
    'https://en.wikipedia.org/wiki/Netherlands',
    'https://www.bbc.co.uk/news',
    'https://www.reddit.com/r/programming/',
]
name = opt['--instance']
k = ctypes.WinDLL('kernel32')
k.OpenFileMappingW.restype = k.MapViewOfFile.restype = ctypes.c_void_p
k.MapViewOfFile.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_size_t]
hz = ctypes.c_int64()
k.QueryPerformanceFrequency(ctypes.byref(hz))
hz = hz.value


def clock():
    q = ctypes.c_int64()
    k.QueryPerformanceCounter(ctypes.byref(q))
    return q.value / hz


class Page(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        b = (
            b'<!doctype html><title>start</title><body style="background:#cde">start'
            + b'<textarea autofocus rows=20 cols=80 style="caret-color:transparent">' * self.path.endswith('type')
        )
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Content-Length', str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def log_message(self, *a):
        pass


web = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Page)
threading.Thread(target=web.serve_forever, daemon=True).start()
blank = f'http://127.0.0.1:{web.server_port}/'
begin = clock()
a = App(
    '--instance',
    name,
    '--env',
    f'DYLD_FRAMEWORK_PATH={F}',
    '--env',
    f'DYLD_LIBRARY_PATH={F}',
    '--env',
    'DYLD_INSERT_LIBRARIES=/usr/local/lib/libsafari_compat.dylib' + opt.get('--insert', ''),
    *env,
    C + '/MacOS/Safari Technology Preview',
    blank,
)
a.timer.cancel()


class Stamped(list):
    def append(self, x):
        super().append(f'{clock() - begin:7.3f} {x}')


a.lines = Stamped(a.lines)


def press(*codes):
    for c in codes:
        user.PostMessageW(main, 0x100, c, 1 | user.MapVirtualKeyW(c, 0) << 16)
    for c in reversed(codes):
        user.PostMessageW(main, 0x101, c, 0xC0000001 - (1 << 32) | user.MapVirtualKeyW(c, 0) << 16)


def frames(since):  # [time, rows changed]
    n = ctypes.c_uint64.from_address(ring).value
    r = []
    for i in range(max(0, n - 4096), n):
        t, top, bottom = struct.unpack('<Qii', ctypes.string_at(ring + 8 + 16 * (i % 4096), 16))
        r.append((t / hz, bottom - top))
    return [x for x in r if x[0] >= since]


def cpu():
    return {p[0]: (p[1], p[6]) for p in processes(name)}


def used(a, b, seconds):  # by kind of process, in % of one processor
    r = {}
    for p, (n, c) in b.items():
        d = c - a.get(p, (n, 0))[1]
        n = {'Safari Technology Preview': 'Safari', 'ciderserver.exe': 'server'}.get(
            n, n.replace('com.apple.', '').replace('WebKit.', '')
        )
        r[n] = r.get(n, 0) + d
    return round(sum(r.values()) / seconds * 100), ' '.join(
        f'{n} {c / seconds * 100:.0f}' for n, c in sorted(r.items(), key=lambda x: -x[1]) if c / seconds > 0.01
    )


def part(kind, seconds, do=None):
    x = {}
    watch = None
    if opt['--profile'] == kind:
        watch = threading.Thread(target=lambda: x.update(f=profile.record(name, seconds)))
        watch.start()
    c = cpu()
    t = clock()
    (do or time.sleep)(seconds)
    d = clock() - t
    r = used(c, cpu(), d)
    if watch:
        watch.join()
        found.append((kind, x['f']))
    return t, d, r


found = []


def pauses(files, times, count):
    import collections

    W = {}
    for f in files.values():
        l = [x.split('\t') for x in f.splitlines()]
        W[l[0][2].rsplit('/', 1)[-1]] = [(int(x[1]) / hz, x[2:]) for x in l if x[0] == 'W']
    for a, b in sorted(sorted(zip(times, times[1:]), key=lambda p: p[0] - p[1])[:count]):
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


def typing():  # from a key to the picture with its letter, in ms
    r = []
    for c in 'THEQUICKBROWNFOXJUMPSOVERTHELAZYDOG':
        t = clock()
        press(ord(c))
        time.sleep(0.15)
        f = frames(t)
        r.append((f[0][0] - t) * 1000 if f else 999)
    r.sort()
    return f'{r[len(r) // 2]:.0f} ms in the middle, {r[-3]:.0f} {r[-2]:.0f} {r[-1]:.0f} at worst'


def stuck():  # for finding out why: every process's call stacks go to its log, and the logs are kept
    import shutil

    kept = build / f'{name}-stuck'
    shutil.rmtree(kept, ignore_errors=True)
    k.OpenEventW.restype = ctypes.c_void_p
    for p in processes(name):
        h = k.OpenEventW(2, 0, f'Local\\cider-dump-{p[0]}')
        if h:
            k.SetEvent(ctypes.c_void_p(h))
        time.sleep(0.3)
    time.sleep(6)
    shutil.copytree(
        here.parent / 'root/private/tmp', kept, ignore=lambda d, l: [x for x in l if not x.endswith('.log')]
    )
    shutil.copy(here.parent / 'root/private/var/log/cider.log', kept)


def open_page(url):
    press(0x11, ord('L'))
    time.sleep(0.25)
    for c in url:
        v = user.VkKeyScanW(ord(c))
        press(*([0x10] if v >> 8 & 1 else []), v & 255)
        time.sleep(0.012)
    time.sleep(0.35)
    t = clock()
    a.lines.append(f'---- Return for {url}')
    press(13)
    return t


def wheel(seconds):
    x, y, W, H = client(main)
    end = time.time() + seconds
    n = 0
    while time.time() < end:
        user.PostMessageW(
            main,
            0x20A,
            ctypes.c_size_t((-120 if n // 60 % 4 < 3 else 120) // 2 << 16 & 0xFFFF0000),
            at(x + W // 2, y + H // 2),
        )
        n += 1
        time.sleep(0.0155)


try:
    while not a.windows() and a.p.poll() is None and clock() < begin + 60:
        time.sleep(0.05)
    print(f'first window after {clock() - begin:.1f} s', flush=True)
    main = a.windows()[0]
    ring = k.MapViewOfFile(k.OpenFileMappingW(4, 0, f'Local\\cider-frames-{a.p.pid}'), 4, 0, 0, 0)
    time.sleep(4)
    if '--size' in opt:
        w, h = map(int, opt['--size'].split('x'))
        user.SetWindowPos(ctypes.c_void_p(main), None, 0, 0, w, h, 0x16)
        time.sleep(2)
    print(f'{"":34} first   last  cpu   | left alone            | wheel: pictures/s, cpu', flush=True)
    if opt.get('--only') == 'type':
        open_page(blank + 'type')
        time.sleep(2)
        print('a letter in a page:', typing())
        capture(main, str(build / f'{name}-type.png'))
        press(0x11, ord('L'))
        time.sleep(1)
        print('in the address bar:', typing())
        sites = []
    for n in range(int(opt['--times'])):
        for url in sites:
            if n or url != sites[0]:
                open_page(blank)
                time.sleep(2.5)
            got = []

            def load(s):
                got.append(open_page(url))
                time.sleep(s)

            _, d, (total, who) = part('load', float(opt['--wait']), load)
            f = [t - got[0] for t, rows in frames(got[0]) if rows > 200]
            line = f'{url.split("//")[1][:33]:34} {f[0] if f else 99:5.2f}  {f[-1] if f else 99:5.2f}  {total * d / 100:4.1f} s |'
            loads = who
            if not f:
                capture(main, str(build / f'{name}-stuck-{n}-{sites.index(url)}.png'))
                line += ' (nothing came; see the picture)'
            if not f and '--stop-stuck' in opt:
                print(line, loads)
                stuck()
                break
            if '--only' in opt:
                print(line, loads, flush=True)
                continue
            time.sleep(2)
            t, d, (total, who) = part('idle', 4)
            line += f' {len(frames(t)) / d:3.0f}/s {total:4}%: {who} |'
            t, d, (total, who) = part('scroll', 4, wheel)
            s = [x for x, rows in frames(t) if x < t + d and rows > 200]
            gaps = sorted(b - a for a, b in zip(s, s[1:])) or [9]
            print(
                line,
                f'{len(s) / d:3.0f}/s, worst gaps {" ".join(f"{g * 1000:.0f}" for g in gaps[-3:])} ms, {total}%: {who}\n{"":34} load: {loads}',
                flush=True,
            )
            if '--gaps' in opt and found:
                pauses(found[-1][1], s, int(opt['--gaps']))
            if '--shots' in opt:
                capture(main, str(build / f'{opt["--shots"]}-{url.split("/")[2]}.png'))
            if a.p.poll() is not None:
                print('Safari ended', a.p.returncode)
                break
finally:
    (build / f'{name}.log').write_text('\n'.join(a.lines), encoding='utf8')
    a.p.kill()
    subprocess.run([build / 'cider.exe', '--instance', name, 'stop'], capture_output=True, timeout=60)
for kind, f in found:
    print('\n########', kind)
    profile.show(f, top=int(opt.get('--top', 22)), callers=opt.get('--callers', ''), of=opt.get('--of', ''))
