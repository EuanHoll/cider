"""How long Safari takes to start.
python tests/start.py [--times 5] [--instance start] [--env NAME=VALUE]
                      [--profile part-of-a-program's-name] [--from s --to s] [--shots folder] [--exe folder]
                      [--starts yes] [address]
From the start of cider.exe, as Safari.exe starts it, in seconds: when each process begins, when the window
shows, and when its picture stops changing much.
--profile: what the main thread of that program did, second by second and in all (needs CIDER_PROFILE_START,
which this sets). --starts: when each program of the last start was asked for, had its libraries and ended. In
the background, like safari.py.
"""

import collections
import ctypes
import os
import pathlib
import struct
import subprocess
import sys
import time

here = pathlib.Path(__file__).resolve().parent
args = sys.argv[1:]
sys.argv[1:] = []
os.environ.setdefault('CIDER_PROFILE', str(here.parent / 'build' / 'profile'))
C = '/Applications/Safari Technology Preview.app/Contents'
F = C + '/Frameworks'
opt = {
    '--times': '5',
    '--instance': 'start',
    '--profile': '',
    '--from': '0',
    '--to': '99',
    '--shots': '',
    '--exe': str(here.parent / 'build'),
    '--seconds': '6',
    '--starts': '',
}
starts = here.parent / 'build' / 'starts.txt'
env = []
while args and args[0].startswith('--'):
    if args[0] == '--env':
        env += args[:2]
    else:
        opt[args[0]] = args[1]
    args = args[2:]
if opt['--profile']:
    os.environ['CIDER_PROFILE_START'] = '1'
if opt['--starts']:
    os.environ['CIDER_STARTS'] = str(starts)
os.environ['CIDER_BACKGROUND'] = '1'
os.environ.setdefault('CIDER_SOUND', 'silent')
import profile
from processes import processes
from ctypes import wintypes as w

k = ctypes.WinDLL('kernel32')
user = ctypes.WinDLL('user32')
k.OpenFileMappingW.restype = k.MapViewOfFile.restype = k.OpenProcess.restype = ctypes.c_void_p
k.MapViewOfFile.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_size_t]
hz = ctypes.c_int64()
k.QueryPerformanceFrequency(ctypes.byref(hz))
hz = hz.value
ctypes.windll.winmm.timeBeginPeriod(1)


def clock():
    q = ctypes.c_int64()
    k.QueryPerformanceCounter(ctypes.byref(q))
    return q.value / hz


def wall():
    f = ctypes.c_uint64()
    k.GetSystemTimePreciseAsFileTime(ctypes.byref(f))
    return f.value / 1e7


def born(pid):
    h = ctypes.c_void_p(k.OpenProcess(0x1000, 0, pid))
    t = [ctypes.c_uint64() for _ in range(4)]
    ok = k.GetProcessTimes(h, *map(ctypes.byref, t))
    k.CloseHandle(h)
    return t[0].value / 1e7 if ok else None


def windows(pid):
    r = []

    def each(h, _):
        p, n = w.DWORD(), ctypes.create_unicode_buffer(64)
        user.GetWindowThreadProcessId(h, ctypes.byref(p))
        user.GetClassNameW(h, n, 64)
        if p.value == pid and n.value == 'cider':
            r.append((h, bool(user.IsWindowVisible(h))))
        return True

    user.EnumWindows(ctypes.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)(each), 0)
    return r


def once(show):
    exe = pathlib.Path(opt['--exe'])
    name = opt['--instance']
    out = open(here.parent / 'build' / 'start.log', 'w')
    begin, day = clock(), wall()
    p = subprocess.Popen(
        [
            exe / 'cider.exe',
            '--instance',
            name,
            '--env',
            f'DYLD_FRAMEWORK_PATH={F}',
            '--env',
            f'DYLD_LIBRARY_PATH={F}',
            '--env',
            'DYLD_INSERT_LIBRARIES=/usr/local/lib/libsafari_compat.dylib',
            *env,
            C + '/MacOS/Safari Technology Preview',
            *args,
        ],
        stdin=subprocess.DEVNULL,
        stdout=out,
        stderr=out,
    )
    try:
        seen = film = 0
        seconds = float(opt['--seconds'])
        while not seen and clock() < begin + 40 and p.poll() is None:
            for h, visible in windows(p.pid):
                if opt['--shots'] and not film:
                    film = k.MapViewOfFile(k.OpenFileMappingW(6, 0, f'Local\\cider-film-{p.pid}'), 6, 0, 0, 0)
                    r = w.RECT()
                    user.GetClientRect(h, ctypes.byref(r))
                    step = 2
                    W, H = (r.right - 1) // step, (r.bottom - 1) // step
                    ctypes.memmove(film, struct.pack('<QiiiiiiQQ', h, 0, 0, W, H, step, 0, 0, 0), 48)
                    ctypes.c_int.from_address(film + 28).value = 1
                if visible:
                    seen = clock() - begin
            time.sleep(0.002)
        time.sleep(seconds)
        ring = k.MapViewOfFile(k.OpenFileMappingW(4, 0, f'Local\\cider-frames-{p.pid}'), 4, 0, 0, 0)
        n = ctypes.c_uint64.from_address(ring).value if ring else 0
        f = []
        for i in range(max(0, n - 4096), n):
            t, top, bottom = struct.unpack('<Qii', ctypes.string_at(ring + 8 + 16 * (i % 4096), 16))
            f.append((t / hz - begin, bottom - top))
        big = [t for t, rows in f if rows > 200] or [99]
        r = {'window': seen, 'picture': big[0], 'settled': big[-1]}
        all_ = processes(name)
        for q in all_:
            b = born(q[0])
            if b:
                r.setdefault(q[1].rsplit('/', 1)[-1].replace('com.apple.', ''), b - day)
        r['~cpu'] = sum(q[6] for q in all_)
        if film:
            from PIL import Image

            d = pathlib.Path(opt['--shots'])
            d.mkdir(parents=True, exist_ok=True)
            n = ctypes.c_uint64.from_address(film + 32).value
            size = 32 + W * H * 4
            for i in range(n):
                b = ctypes.string_at(film + 64 + i * size, size)
                t = struct.unpack_from('<Q', b)[0] / hz - begin
                Image.frombuffer('RGBA', (W, H), b[32:], 'raw', 'BGRA', 0, 1).convert('RGB').save(d / f'{t:06.3f}.png')
        if show:
            pids = [q[0] for q in all_]
            for q in pids:
                (profile.folder / f'{q}.txt').unlink(missing_ok=True)
            profile.signal(pids)
            end = time.time() + 25
            wanted = [q[0] for q in all_ if opt['--profile'].lower() in q[1].lower()]
            while time.time() < end and any(not (profile.folder / f'{q}.txt').exists() for q in wanted):
                time.sleep(0.1)
            for q in wanted:
                f = profile.folder / f'{q}.txt'
                if f.exists():
                    main_thread(f.read_text(encoding='utf8', errors='replace'), begin)
        if opt['--starts']:
            told = [l.split('\t') for l in starts.read_text(encoding='utf8', errors='replace').splitlines()]
            r['~told'] = [(int(t) / hz - begin, what, int(pid), path) for t, what, pid, path in told]
        return r
    finally:
        p.kill()
        subprocess.run([exe / 'cider.exe', '--instance', name, 'stop'], capture_output=True, timeout=60)


def main_thread(text, begin):
    l = [x.split('\t') for x in text.splitlines()]
    W = [(int(x[1]) / hz - begin, x[2:]) for x in l if x[0] == 'W']
    W = [(t, f) for t, f in W if float(opt['--from']) <= t < float(opt['--to'])]
    if not W:
        return
    print(f'\n==== {l[0][2]}: {len(W)} looks at its main thread from {W[0][0]:.2f} to {W[-1][0]:.2f} s')
    every, first = collections.Counter(), {}
    for t, f in W:
        for x in set(profile.name(q) for q in f):
            every[x] += 1
            first.setdefault(x, t)
    top = [x for x, _ in every.most_common(int(os.environ.get('TOP', 70)))]
    n = profile.plain(top)
    for x in top:
        print(f'  {every[x] * 100 / len(W):5.1f}%  from {first[x]:5.2f} s  {n[x][:170]}')
    mine = collections.Counter(profile.name(f[0]) for _, f in W)
    n = profile.plain([x for x, _ in mine.most_common(25)])
    print('  self:')
    for x, c in mine.most_common(25):
        print(f'  {c * 100 / len(W):5.1f}%  {n[x][:170]}')


rows = [once(opt['--profile'] and i == int(opt['--times']) - 1) for i in range(int(opt['--times']))]
told = [r.pop('~told', []) for r in rows][-1]
each = {}
for t, what, pid, path in told:
    each.setdefault(pid, {'path': path}).setdefault(what, t)
    each[pid]['path'] = path or each[pid]['path']
for pid, e in each.items():
    print(
        '  '
        + ' '.join(
            f"{what} {e[what]:6.3f}" if what in e else ' ' * (len(what) + 7)
            for what in ('asked', 'loaded', 'waits', 'goes on', 'ended')
            if what in e or what in ('asked', 'loaded')
        ),
        f"{pid:5} {e['path'][-90:]}",
    )
for x in sorted({x for r in rows for x in r}, key=lambda x: (x[0] == '~', min(r.get(x, 99) for r in rows))):
    v = sorted(r[x] for r in rows if x in r)
    print(f'{x:44} {v[len(v) // 2]:6.2f}   ({" ".join(f"{q:.2f}" for q in v)})')
