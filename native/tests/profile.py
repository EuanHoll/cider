"""What an instance's processes do with the processor.
python tests/profile.py INSTANCE [seconds] [--of part-of-a-name] [--top N] [--callers part-of-a-function]
The instance must have been started with
CIDER_PROFILE=<folder> in the environment (src/profile.cpp); set it for this script too. For each process: how
much of one processor it used, its threads, the functions it was in ("self"), those that led there ("all"), and
with --callers who called one.
--waits N: how often a second its threads go to sleep, and the N places where they do so most: a second, what is
waited for (a futex, files, a request to the server by name), the calls. ~name: that function has no name; it is
the nearest one before it. <folder>/methods.txt, if there, has names of Objective-C methods: file, offset, name.
"""

import bisect
import collections
import ctypes
import functools
import os
import pathlib
import struct
import subprocess
import sys
import time

here = pathlib.Path(__file__).parent
sys.path.insert(0, str(here))
from processes import processes

root = here.parent / 'root'
folder = pathlib.Path(os.environ.get('CIDER_PROFILE') or here.parent / 'build/profile')


def number(b, p):  # ULEB128
    r = s = 0
    while True:
        c = b[p]
        p += 1
        r |= (c & 127) << s
        s += 7
        if c < 128:
            return r, p


@functools.cache
def methods():
    r = collections.defaultdict(dict)
    f = folder / 'methods.txt'
    for l in f.read_text(errors='replace').splitlines() if f.exists() else []:
        p, at, n = l.split('\t', 2)
        r[p.rsplit('/', 1)[-1]][int(at, 16)] = n
    return r


@functools.cache
def image(path):  # its functions: slice offset, addresses, names, addresses where one begins
    try:
        b = (root / path.lstrip('/')).resolve().read_bytes()
    except OSError:
        return None
    base = 0
    names = dict(methods().get(path.rsplit('/', 1)[-1], {}))
    starts = []
    if b[:4] == b'\xca\xfe\xba\xbe':
        base = next(
            struct.unpack('>5I', b[8 + 20 * i : 28 + 20 * i])[2]
            for i in range(struct.unpack('>I', b[4:8])[0])
            if struct.unpack('>I', b[8 + 20 * i : 12 + 20 * i])[0] == 0x1000007
        )
    n = struct.unpack('<I', b[base + 16 : base + 20])[0]
    at = base + 32
    text = 0
    for _ in range(n):
        c, size = struct.unpack('<II', b[at : at + 8])
        if c == 0x19 and b[at + 8 : at + 24].rstrip(b'\0') == b'__TEXT':
            text = struct.unpack('<Q', b[at + 24 : at + 32])[0]
        if c == 2:
            s, count, t, _ = struct.unpack('<4I', b[at + 8 : at + 24])
            for name, kind, sect, _, value in struct.iter_unpack('<IBBHQ', b[base + s : base + s + 16 * count]):
                if kind & 0xE == 0xE and not kind & 0xE0 and value:
                    e = b.index(b'\0', base + t + name)
                    names.setdefault(value - text, b[base + t + name : e].decode(errors='replace'))
        if c == 0x26:
            o, size_ = struct.unpack('<2I', b[at + 8 : at + 16])
            p = base + o
            end = p + size_
            a = 0
            while p < end:
                d, p = number(b, p)
                if not d:
                    break
                a += d
                starts.append(a)
        at += size
    k = sorted(names)
    return base, k, [names[x] for x in k], starts


@functools.cache
def name(f):
    if f.startswith('win:') or '+' not in f:
        return f
    path, at = f.rsplit('+', 1)
    short = path.rsplit('/', 1)[-1]
    i = image(path)
    if not i:
        return short
    a = int(at, 16) - i[0]
    n = bisect.bisect_right(i[1], a) - 1
    if n < 0:
        return short + '!?'
    s = bisect.bisect_right(i[3], a) - 1
    exact = s < 0 or i[3][s] <= i[1][n]
    return f'{short}!{i[2][n]}' if exact else f'{short}!~{i[2][n]}'


def plain(names):  # C++ names, by LLVM in WSL
    names = list(dict.fromkeys(names))
    try:
        out = subprocess.run(
            ['wsl', '-d', 'safari-on-windows', '--', 'llvm-cxxfilt', '-_'],
            input='\n'.join(n.replace('!', '! ', 1).replace('! ~', '! ~ ') for n in names),
            capture_output=True,
            text=True,
            encoding='utf8',
            timeout=20,
        ).stdout.splitlines()
    except Exception:
        out = []
    return {n: (o.replace('! ', '!', 1).replace('!~ ', '!~') if out else n) for n, o in zip(names, out or names)}


def signal(pids):
    k = ctypes.WinDLL('kernel32')
    k.OpenEventW.restype = ctypes.c_void_p
    n = 0
    for p in pids:
        h = k.OpenEventW(2, 0, f'Local\\cider-profile-{p}')
        if h:
            k.SetEvent(ctypes.c_void_p(h))
            k.CloseHandle(ctypes.c_void_p(h))
            n += 1
    return n


def record(instance, seconds):
    """Samples; returns {process number: what it wrote}"""
    pids = [p[0] for p in processes(instance)]
    folder.mkdir(exist_ok=True)
    for p in pids:
        (folder / f'{p}.txt').unlink(missing_ok=True)
    if not signal(pids):
        sys.exit('no process of this instance listens; was it started with CIDER_PROFILE?')
    time.sleep(seconds)
    signal(pids)
    end = time.time() + 15
    files = {p: folder / f'{p}.txt' for p in pids}
    alive = {p[0] for p in processes(instance)}
    while time.time() < end and any(not f.exists() for p, f in files.items() if p in alive):
        time.sleep(0.1)
    return {p: f.read_text(encoding="utf8", errors="replace") for p, f in files.items() if f.exists()}


@functools.cache
def requests():
    import re

    return {
        int(m[2], 16): m[1]
        for m in re.finditer(
            r'struct rpc_(\w+) \{ enum : uint32_t \{ N = (0x[0-9a-f]+)', (here.parent / 'src/rpc_gen.h').read_text()
        )
    }


def sleeps(files, of='', top=20):
    for pid, f in files.items():
        l = [x.split('\t') for x in f.splitlines()]
        seconds, program = float(l[0][0]), l[0][2].rsplit('/', 1)[-1]
        C = [(int(x[1]), int(x[2]), x[3:]) for x in l if x[0] == 'C']
        all_ = sum(c[0] for c in C)
        if of.lower() not in program.lower() or all_ < 20 * seconds:
            continue

        def what(w):
            return (
                'futex'
                if w == 1
                else 'files'
                if w == 2
                else ('lock in ' if w & 0x2000 else '')
                + (f'host {w & 0x7FF}' if w & 0x800 else requests().get(w & 0x7FF, str(w & 0x7FF)))
            )

        by = collections.Counter()
        r = []
        for c, w, fr in C:
            n = [x for x in map(name, fr) if not re_skip(x)]
            by[(what(w), tuple(n[:9]))] += c
        for (w, n), c in by.most_common(top):
            r.append((c, w, n))
        p = plain([x for _, _, n in r for x in n])
        print(f'\n==== {program} ({pid}): {all_ / seconds:.0f} sleeps a second')
        for c, w, n in r:
            print(f'  {c / seconds:6.0f}/s  {w}: ' + ' < '.join(p[x].split('!', 1)[-1][:70] for x in n))


def re_skip(x):
    return any(
        s in x
        for s in (
            'darling_bsd_syscall',
            'darling_mach_syscall',
            '!_dserver_rpc',
            '_trap_impl',
            '_pthread_cancelable_syscall',
            '_syscall_ret',
        )
    )


def show(files, of='', top=25, callers=''):
    found = []
    for pid, f in files.items():
        l = [x.split('\t') for x in f.splitlines()]
        seconds, hz, program = float(l[0][0]), float(l[0][1]), l[0][2]
        T = {x[1]: (int(x[2]), x[3]) for x in l if x[0] == 'T'}
        S = [(x[1], int(x[2]), int(x[3]), x[4:]) for x in l if x[0] == 'S']
        found.append((sum(t[0] for t in T.values()) / hz / seconds, pid, program.rsplit('/', 1)[-1], seconds, hz, T, S))
    found.sort(key=lambda x: -x[0])
    print(
        f'{sum(x[0] for x in found) * 100:.0f}% of one processor in all:',
        ', '.join(f'{n} {u * 100:.1f}%' for u, _, n, *_ in found if u > 0.002),
    )
    for used, pid, program, seconds, hz, T, S in found:
        if of.lower() not in program.lower() or used < 0.01:
            continue
        print(f'\n==== {program} ({pid}): {used * 100:.1f}% of one processor for {seconds:.0f} s')
        total = sum(s[1] for s in S) or 1
        looks = collections.Counter()
        for s in S:
            looks[s[0]] += s[2]
        for i, (c, n) in sorted(T.items(), key=lambda x: -x[1][0])[:8]:
            print(f'  thread {i:6} {c / hz / seconds * 100:6.1f}%  {looks[i] / seconds:5.0f} looks/s  {n}')
        mine, every, by = collections.Counter(), collections.Counter(), collections.Counter()
        for _, c, _, frames in S:
            n = [name(x) for x in frames]
            mine[n[0]] += c
            for x in set(n):
                every[x] += c
            if callers:
                for i, x in enumerate(n):
                    if callers in x:
                        by[' < '.join(n[i : i + 14])] += c
                        break
        p = plain([n for n, _ in mine.most_common(top)] + [n for n, _ in every.most_common(top * 3)])
        print('  self:')
        for n, c in mine.most_common(top):
            print(f'  {c / total * 100:5.1f}%  {p[n][:170]}')
        print('  all:')
        for n, c in every.most_common(top * 3):
            print(f'  {c / total * 100:5.1f}%  {p[n][:170]}')
        for n, c in by.most_common(10):
            print(f'  callers {c / total * 100:5.1f}%  {n[:2500]}')


if __name__ == '__main__':
    a = sys.argv[1:]
    opt = {}
    while any(x.startswith('--') for x in a):
        i = next(i for i, x in enumerate(a) if x.startswith('--'))
        opt[a[i][2:]] = a[i + 1]
        del a[i : i + 2]
    files = record(a[0], float(a[1]) if len(a) > 1 else 5)
    if 'waits' in opt:
        sleeps(files, opt.get('of', ''), int(opt['waits']))
    else:
        show(files, opt.get('of', ''), int(opt.get('top', 25)), opt.get('callers', ''))
