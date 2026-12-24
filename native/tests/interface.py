"""How quick Safari's own interface is, and what it leaves behind.

python tests/interface.py [--env NAME=VALUE] [--profile yes] [--of PROCESS] [--callers FUNCTION] [--tree MS]
                          [--shots FOLDER] [--times N] scene...

typing     a letter in the address field until its picture is there, while the list under it opens and stays open
tabs[:N]   a new tab while N tabs are open (1 and 20 by themselves)
close[:N]  all but one of N tabs closed quickly (40)
panes      each pane of the settings
popovers   the panels that come out of the toolbar and the menus, and the sidebar
again[:N]  panels opened and closed N times: does memory grow (50)
islands    where SwiftUI is used

For each: ms from the input to the first new picture, to the last large one (300 rows and more: the page or
panel is there, small things may still move), to the end of the work that follows it (a quarter of a second
without any), the main thread's work in all of that, the longest single stop, and the main thread's processor
time (to compare on a busy PC; Windows counts it in steps of 16 ms). In the middle of several, with the worst.
In the background, like safari.py; Safari's own pictures only, no web sites.
"""

import ctypes
import http.server
import os
import pathlib
import re
import statistics
import struct
import subprocess
import sys
import threading
import time

here = pathlib.Path(__file__).resolve().parent
args = sys.argv[1:]
sys.argv[1:] = []
opt = {
    '--times': '5',
    '--profile': '',
    '--of': 'Safari Tech',
    '--callers': '',
    '--top': '45',
    '--tree': '',
    '--skip': '',
    '--shots': '',
    '--keep': '',
    '--instance': 'interface',
}
env = []
while args and args[0].startswith('--'):
    if args[0] == '--env':
        env += args[:2]
    else:
        opt[args[0]] = args[1]
    args = args[2:]
# With it cider also notes when each picture came
os.environ.setdefault('CIDER_PROFILE', str(here.parent / 'build' / 'profile'))
from window import App, at, build, capture, client, user
import profile

name = opt['--instance']
C = '/Applications/Safari Technology Preview.app/Contents'
F = C + '/Frameworks'
tmp = here.parent / 'root/private/tmp'
times = int(opt['--times'])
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


a = App(
    '--instance',
    name,
    '--env',
    f'DYLD_FRAMEWORK_PATH={F}',
    '--env',
    f'DYLD_LIBRARY_PATH={F}',
    '--env',
    'DYLD_INSERT_LIBRARIES=/usr/local/lib/libsafari_compat.dylib',
    '--env',
    'SOW_UI=1',
    '--env',
    'SOW_LOOP=1',
    *env,
    C + '/MacOS/Safari Technology Preview',
)
a.timer.cancel()


def press(*codes, h=None):
    for c in codes:
        user.PostMessageW(h or main, 0x100, c, 1 | user.MapVirtualKeyW(c, 0) << 16)
    for c in reversed(codes):
        user.PostMessageW(h or main, 0x101, c, 0xC0000001 - (1 << 32) | user.MapVirtualKeyW(c, 0) << 16)


def ask(q, seconds=10):  # compat/uitest.m
    (tmp / 'sow-answer').unlink(missing_ok=True)
    (tmp / 'sow-ask.new').write_text(q + '\n', encoding='utf8')
    (tmp / 'sow-ask.new').replace(tmp / 'sow-ask')
    end = time.time() + seconds
    while time.time() < end:
        try:
            return (tmp / 'sow-answer').read_text(encoding='utf8')
        except OSError:
            time.sleep(0.001)
    return ''


def frames(since):  # the pictures since then: when, rows changed
    n = ctypes.c_uint64.from_address(ring).value
    r = []
    for i in range(max(0, n - 4096), n):
        t, top, bottom = struct.unpack('<Qii', ctypes.string_at(ring + 8 + 16 * (i % 4096), 16))
        r.append((t / hz, bottom - top))
    return [x for x in r if x[0] >= since]


def sync():  # Safari's clock is its processor's, which goes a little wrong with time
    global ahead
    r = []
    for _ in range(3):
        t = float(ask('clock').split()[0])
        r.append(t - clock())
    ahead = max(r) + 0.001


def rounds(since):
    return [
        (float(m[1]) - ahead, float(m[2]) / 1000, float(m[3]) / 1000)
        for l in a.lines[-9000:]
        if (m := re.match(r'\[loop\] ([\d.]+) ([\d.]+) (-?[\d.]+)', l))
        and float(m[1]) - ahead + float(m[2]) / 1000 >= since
    ]


def settle(since, most=20, quiet=0.25):  # waits until the main thread has nothing left to do; when that began
    time.sleep(quiet)
    while True:
        # The main thread answers
        now, going = map(float, ask('clock', 90).split())
        now -= ahead
        r = [x for x in rounds(since) if x[1] > 0.008]
        end = max([b + d for b, d, _ in r] or [since])
        if now - end > quiet and going < 0.008 or now - since > most:
            break
    # A gap in it: what comes later is something else (a caret, an animation's end)
    for i, (b, d, _) in enumerate(r):
        if i and b - (r[i - 1][0] + r[i - 1][1]) > quiet:
            r = r[:i]
            break
    return (
        max([b + d for b, d, _ in r] or [since]),
        sum(x[1] for x in r),
        max([x[1] for x in r] or [0]),
        sum(x[2] for x in r),
    )


def measure(do, wait=0):  # do() gives the moment of the input, if not at once
    sync()
    t = clock()
    t = do() or t
    end, busy, stop, cpu = settle(t)
    f = [x for x, rows in frames(t) if rows > 3]
    spans.append((t, end))
    g = [x for x, rows in frames(t) if rows > 300 and x <= end + 0.05]
    return [
        (f[0] - t) * 1000 if f else 9999,
        (end - t) * 1000,
        busy * 1000,
        stop * 1000,
        cpu * 1000,
        (g[-1] - t) * 1000 if g else 0,
    ]


def say(what, rows):
    m = [statistics.median(c) for c in zip(*rows)]
    print(
        f'{what:44} first {m[0]:5.0f}  '
        + (f'large {m[5]:5.0f}  ' if m[5] else '')
        + f'done {m[1]:5.0f} (worst {max(r[1] for r in rows):5.0f})  work {m[2]:5.0f}  longest stop {m[3]:5.0f}  processor {statistics.mean(r[4] for r in rows):5.0f} ms',
        flush=True,
    )
    return m


# What the main thread did, only while something was measured: in how many of the looks at it a function was there
def profiled(seconds, act):
    import collections

    x = {}
    spans.clear()
    w = threading.Thread(target=lambda: x.update(f=profile.record(name, seconds)))
    w.start()
    time.sleep(0.3)
    act()
    w.join()
    top = int(opt['--top'])
    if opt['--keep']:
        pathlib.Path(opt['--keep']).write_bytes(__import__('pickle').dumps((hz, spans, x['f'])))
    for f in x['f'].values():
        l = [y.split('\t') for y in f.splitlines()]
        program = l[0][2].rsplit('/', 1)[-1]
        if opt['--of'].lower() not in program.lower():
            continue
        looks = [y[2:] for y in l if y[0] == 'W' and any(s <= int(y[1]) / hz <= e for s, e in spans)]
        mine, every, by = collections.Counter(), collections.Counter(), collections.Counter()
        for y in looks:
            n = [profile.name(z) for z in y]
            mine[n[0]] += 1
            every.update(set(n))
            if opt['--callers']:
                for i, z in enumerate(n):
                    if opt['--callers'] in z:
                        by[' < '.join(n[i : i + 14])] += 1
                        break
        many = len(looks) or 1
        p = profile.plain([n for n, _ in mine.most_common(top)] + [n for n, _ in every.most_common(top * 4)])
        ms = sum(e - s for s, e in spans) * 1000 / many / len(spans)
        print(f'==== {program}: {many} looks in {len(spans)} times; ms in one time')
        if opt['--tree']:  # who calls whom, down to that many ms
            root = {}
            least = float(opt['--tree']) / ms
            for y in looks:
                at_ = root
                last = None
                for z in reversed(y):
                    n = profile.name(z)
                    if n == last or opt['--skip'] and re.search(opt['--skip'], n):
                        continue
                    last = n
                    c = at_.setdefault(n, [0, {}])
                    c[0] += 1
                    at_ = c[1]
            names = []

            def gather(t):
                for n, c in t.items():
                    if c[0] >= least:
                        names.append(n)
                        gather(c[1])

            gather(root)
            q = profile.plain(names)

            def draw(t, depth):
                for n, c in sorted(t.items(), key=lambda x: -x[1][0]):
                    if c[0] >= least:
                        print(f'  {c[0] * ms:6.1f} {" " * depth}{q[n][:150]}')
                        draw(c[1], depth + 1)

            draw(root, 0)
            continue
        print('  self:')
        for n, c in mine.most_common(top):
            print(f'  {c * ms:6.1f}  {p[n][:170]}')
        print('  all:')
        for n, c in every.most_common(top * 4):
            print(f'  {c * ms:6.1f}  {p[n][:170]}')
        for n, c in by.most_common(12):
            print(f'  callers {c * ms:6.1f}  {n[:2500]}')


def shot(what):
    if opt['--shots']:
        for i, h in enumerate(a.windows()):
            capture(h, str(pathlib.Path(opt['--shots']).resolve() / f'{what}{"" if not i else f"-{i}"}.png'))


def tab():
    press(0x11, ord('T'))


def closed():
    press(0x11, ord('W'))


tabs = 1
spans = []
ahead = 0


def open_to(n):
    global tabs
    first = clock()
    k = tabs
    while tabs < n:
        t = clock()
        tab()
        tabs += 1
        settle(t, 5, 0.1)
    if n > k + 1:
        sync()
        end = settle(clock() - 1, 90, 0.4)[0]
        print(f'{f"open: {n - k} more tabs":44} done {end - first:5.2f} s', flush=True)


def scene_typing(_):
    press(0x11, ord('L'))
    time.sleep(0.6)
    r = []
    words = ('APPLE', 'WIKIPED', 'GITHUB', 'NEWSPAPER')

    def letters(word):
        for c in word:
            t = clock()
            press(ord(c))
            time.sleep(0.13)
            f = frames(t)
            r.append((f[0][0] - t) * 1000 if f else 999)
            spans.append((t, t + r[-1] / 1000))
        time.sleep(0.9)
        press(0x11, ord('A'))
        time.sleep(0.1)

    if opt['--profile']:
        profiled(9, lambda: [letters(w) for w in words])
    else:
        for w in words:
            letters(w)
    shot('typing')
    r.sort()
    print(
        f'{"typing: a letter until its picture":44} {statistics.median(r):5.0f} ms, 9 of 10 within {r[len(r) * 9 // 10]:.0f}, worst {r[-1]:.0f}',
        flush=True,
    )
    press(0x1B)
    press(0x1B)
    time.sleep(0.5)


def scene_tabs(n):
    for n in [int(n)] if n else [1, 20]:
        global tabs
        # Each time from the article in the first tab, so that the new tab's page is a large picture
        page()
        open_to(n)
        time.sleep(1.5)
        r = []

        def once():
            press(0x11, ord('1'))
            time.sleep(0.6)
            r.append(measure(tab))
            time.sleep(0.4)
            t = clock()
            closed()
            settle(t)
            time.sleep(0.3)

        once()
        r.clear()
        if opt['--profile']:
            profiled(times * 2.5, lambda: [once() for _ in range(times)])
        else:
            for _ in range(times):
                once()
        say(f'tabs: a new one beside {n}', r)
        shot(f'tabs-{n}')


def scene_close(n):
    global tabs
    n = int(n or 40)
    open_to(n)
    time.sleep(3)

    def act():
        t = clock()
        for _ in range(n - 1):
            closed()
            time.sleep(0.02)
        end, busy, stop, cpu = settle(t, 100, 1)
        spans.append((t, end))
        print(
            f'{f"close: {n - 1} of {n} tabs":44} done {end - t:5.2f} s  work {busy:5.2f}  longest stop {stop:5.2f}  processor {cpu:5.2f} s',
            flush=True,
        )

    if opt['--profile']:
        profiled(min(30, n), act)
    else:
        act()
    tabs = 1
    shot('close')


def click(h, x, y):  # in points of the whole screen
    z = user.GetDpiForWindow(h) / 96
    l, t, *_ = client(h)
    p = at(round(x * z) - l, round(y * z) - t)
    user.PostMessageW(h, 0x200, 0, p)
    time.sleep(0.03)
    t = clock()
    user.PostMessageW(h, 0x201, 1, p)
    user.PostMessageW(h, 0x202, 0, p)
    return t


def scene_panes(_):
    h0 = set(a.windows())
    t = clock()
    press(0x11, 0xBC)
    say('panes: the settings window', [measure(lambda: t)])
    h = [x for x in a.windows() if x not in h0]
    if not h:
        print('no settings window')
        return
    for pane in 'General Tabs AutoFill Passwords Search Security Privacy Websites Profiles Extensions Advanced Developer Feature*'.split():
        w = ask('where ' + pane).split()
        r = []
        if len(w) < 4:
            print('no pane', pane)
            continue
        other = ask('where ' + ('Tabs' if pane == 'General' else 'General')).split()
        for _ in range(times):
            click(h[0], int(other[0]), int(other[1]))
            time.sleep(0.5)
            r.append(measure(lambda: click(h[0], int(w[0]), int(w[1]))))
        say('panes: ' + pane, r)
        shot('pane-' + pane.strip('*'))
    press(0x11, ord('W'), h=h[0])
    time.sleep(0.6)


def chosen(what):  # a menu item; the moment it was chosen
    n = len(a.lines)
    end = time.time() + 2
    got = ask('do ' + what)
    # Still on its way
    while got != 'ok' and time.time() < end:
        time.sleep(0.1)
        got = ask('do ' + what)
    if got != 'ok':
        raise SystemExit(f'{what}: {got}')
    while True:
        for l in a.lines[n:]:
            if l.startswith('[do] '):
                return float(l.split()[1]) - ahead
        time.sleep(0.002)


def hit(x, y):  # in points of the window
    z = user.GetDpiForWindow(main) / 96
    p = at(round(x * z), round(y * z))
    user.PostMessageW(main, 0x200, 0, p)
    time.sleep(0.05)
    t = clock()
    user.PostMessageW(main, 0x201, 1, p)
    user.PostMessageW(main, 0x202, 0, p)
    return t


panels = {
    'page menu': (lambda: hit(372, 25), lambda: press(0x1B)),
    'add bookmark': (lambda: chosen('Bookmarks/Add Bookmark…'), lambda: press(0x1B)),
    'find bar': (lambda: press(0x11, ord('F')), lambda: press(0x1B)),
    'reader': (lambda: chosen('View/Show Reader'), lambda: chosen('View/Hide Reader')),
    'downloads': (lambda: chosen('View/Show Downloads'), lambda: press(0x1B)),
    'sidebar': (lambda: chosen('View/Show Sidebar'), lambda: chosen('View/Hide Sidebar')),
    'share': (lambda: hit(1084, 25), lambda: press(0x1B)),
    'tab groups': (lambda: hit(132, 25), lambda: press(0x1B)),
    'customise start page': (lambda: hit(1140, 760), lambda: press(0x1B)),
    'favourites bar': (lambda: chosen('View/Show Favorites Bar'), lambda: chosen('View/Hide Favorites Bar')),
    'tab overview': (lambda: chosen('View/Show Tab Overview'), lambda: chosen('View/Hide Tab Overview')),
    'list under the address': (lambda: press(0x11, ord('L')), lambda: (press(0x1B), press(0x1B))),
}


class Page(http.server.BaseHTTPRequestHandler):  # an article of our own: enough text for Reader
    def do_GET(self):
        b = (
            '<!doctype html><title>An article</title><article><h1>An article</h1>'
            + '<p>The quick brown fox jumps over the lazy dog, again and again, until there is enough of it to read.</p>'
            * 40
            + '</article>'
        ).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Content-Length', str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def log_message(self, *_):
        pass


def page():  # for the panels that are about a page
    global loaded
    if loaded:
        return
    s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Page)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    press(0x11, ord('L'))
    time.sleep(0.5)
    for c in f'127.0.0.1:{s.server_port}/':
        user.PostMessageW(main, 0x102, ord(c), 1)
    press(13)
    time.sleep(5)
    loaded = True


def put_away(name_):  # Safari opens as it was left: also after a run that ended early
    for x in {
        'sidebar': 'View/Hide Sidebar',
        'favourites bar': 'View/Hide Favorites Bar',
        'tab overview': 'View/Hide Tab Overview',
    }.items():
        if x[0] == name_ and ask('do ' + x[1]) == 'ok':
            time.sleep(1)


# These need an article
loaded = False
paged = 'reader', 'page menu', 'share', 'add bookmark', 'find bar', 'list under the address'


def scene_popovers(which):
    for name_, (show, hide) in sorted(panels.items(), key=lambda p: p[0] in paged):
        if which and which not in name_:
            continue
        put_away(name_)
        if name_ in paged:
            page()
        r = []
        w = len(a.windows())
        more = 0

        def once(i=1):
            nonlocal more
            r.append(measure(show))
            if not i:
                shot('panel-' + name_.replace(' ', '-'))
            more = len(a.windows()) - w
            time.sleep(0.2)
            sync()
            t = clock()
            hide()
            settle(t)
            time.sleep(0.5)

        once(0)

        def act():
            return [once() for _ in range(times)]

        if opt['--profile']:
            profiled(times * 2.5, act)
        else:
            act()
        say(f'popovers: {name_}' + (f' ({more} more windows)' if more else ''), r[1:])
        print(f'{"":44} the first time {r[0][1]:5.0f}')


def memory():  # private bytes of Safari's own process, in MB
    class C(ctypes.Structure):
        _fields_ = [('cb', ctypes.c_uint32), ('faults', ctypes.c_uint32)] + [
            (f'f{i}', ctypes.c_size_t) for i in range(9)
        ]

    c = C()
    c.cb = ctypes.sizeof(c)
    k.GetCurrentProcess.restype = ctypes.c_void_p
    k.OpenProcess.restype = ctypes.c_void_p
    h = k.OpenProcess(0x1000, 0, a.p.pid)
    k.K32GetProcessMemoryInfo(ctypes.c_void_p(h), ctypes.byref(c), c.cb)
    k.CloseHandle(ctypes.c_void_p(h))
    return c.f8 / 1e6


# How many, their bytes
def alive():
    return {l.split(None, 2)[2]: tuple(map(int, l.split()[:2])) for l in ask('objects', 60).splitlines()}


def scene_again(v):  # what there is after the 10th time and after the last
    n, _, which = v.partition(',')
    n = int(n or 50)
    for name_, (show, hide) in sorted(panels.items(), key=lambda p: p[0] in paged):
        if which and which not in name_:
            continue
        put_away(name_)
        if name_ in paged:
            page()
        for i in range(n):
            if i == 10:
                ask('clock')
                first, had = memory(), alive()
            t = clock()
            show()
            settle(t, 5, 0.08)
            time.sleep(0.05)
            hide()
            t = clock()
            settle(t, 5, 0.08)
        time.sleep(1)
        now, have = memory(), alive()

        def more(i):
            return sorted(((have[c][i] - had.get(c, (0, 0))[i], c) for c in have), reverse=True)[:6]

        used = [sum(b for _, b in x.values()) / 1e6 for x in (had, have)]
        print(
            f'{f"again: {name_}, {n} times":44} {first:5.0f} MB after 10, {now:5.0f} at the end: {(now - first) * 1000 / (n - 10):5.0f} KB each; {used[0]:.1f} and {used[1]:.1f} MB of it in blocks in use\n    more of '
            + ', '.join(f'{c} +{d}' for d, c in more(0) if d > n / 3)
            + '; more bytes in '
            + ', '.join(f'{c} +{d // 1000} KB' for d, c in more(1) if d > 200000),
            flush=True,
        )


def scene_islands(_):
    print(ask('islands'))


try:
    while not a.windows() and a.p.poll() is None and clock():
        time.sleep(0.05)
    main = a.windows()[0]
    ring = k.MapViewOfFile(k.OpenFileMappingW(4, 0, f'Local\\cider-frames-{a.p.pid}'), 4, 0, 0, 0)
    time.sleep(3)
    z = user.GetDpiForWindow(main) / 96
    user.SetWindowPos(ctypes.c_void_p(main), None, 0, 0, round(1200 * z), round(800 * z), 0x16)
    time.sleep(1.5)
    for s in args or ['typing', 'tabs', 'close', 'panes', 'popovers']:
        if a.p.poll() is not None:
            print('Safari ended', a.p.returncode)
            break
        s, _, v = s.partition(':')
        globals()['scene_' + s](v)
finally:
    (build / f'{name}.log').write_text('\n'.join(a.lines), encoding='utf8')
    a.p.kill()
    subprocess.run([build / 'cider.exe', '--instance', name, 'stop'], capture_output=True, timeout=60)
