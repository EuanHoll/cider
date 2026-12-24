"""Backtrace a Linux core dump of a Darling process by walking frame pointers. usage: corestack.py <core>
<prefix> <darling root>
"""

import bisect
import functools
import os
import struct
import sys

core, prefix, root = sys.argv[1:4]
f = open(core, 'rb')
h = f.read(64)
phoff, phn = struct.unpack_from('<Q', h, 32)[0], struct.unpack_from('<H', h, 56)[0]
f.seek(phoff)
ph = [struct.unpack('<IIQQQQQQ', f.read(56)) for _ in range(phn)]
segs = sorted((p[3], p[2], p[5]) for p in ph if p[0] == 1)
starts = [s[0] for s in segs]


def rd(a, n):
    i = bisect.bisect(starts, a) - 1
    if i >= 0 and a < segs[i][0] + segs[i][2]:
        f.seek(segs[i][1] + a - segs[i][0])
        return f.read(n)


files, regs, sig = [], None, None
for p in ph:
    if p[0] != 4:
        continue
    f.seek(p[2])
    b = f.read(p[5])
    o = 0
    while o + 12 <= len(b):
        n, d, t = struct.unpack_from('<III', b, o)
        o += 12 + (n + 3 & ~3)
        x = b[o : o + d]
        o += d + 3 & ~3
        if t == 1 and regs is None:
            regs = struct.unpack_from('<27Q', x, 112)
        elif t == 0x53494749 and sig is None:
            sig = struct.unpack_from('<iii4xQ', x)
        elif t == 0x46494C45:
            c, pg = struct.unpack_from('<QQ', x)
            names = x[16 + 24 * c :].split(b'\0')
            files = [(*struct.unpack_from('<QQQ', x, 16 + 24 * i), names[i].decode()) for i in range(c)]
rip, rbp, rsp = regs[16], regs[4], regs[19]
print('signal', sig and sig[0], 'code', sig and sig[2], 'fault address', hex(sig[3]) if sig else '?', 'rip', hex(rip))
syms = {}


def table(path):
    """Sorted (vmaddr, name offset) for the x86_64 slice, and its string table. Read directly: llvm-nm takes a
    minute on WebCore.
    """
    if path not in syms:
        real = next((q for q in (prefix + path, root + path, path) if os.path.isfile(q)), None)  # container paths
        d = open(real, 'rb').read() if real else b''
        out, strs = [], b''
        if d[:4] == b'\xca\xfe\xba\xbe':
            for k in range(struct.unpack_from('>I', d, 4)[0]):
                c, _, o, z, _ = struct.unpack_from('>5I', d, 8 + 20 * k)
                if c == 0x01000007:
                    d = d[o : o + z]
                    break
        if d[:4] == b'\xcf\xfa\xed\xfe':
            o = 32
            for _ in range(struct.unpack_from('<I', d, 16)[0]):
                c, z = struct.unpack_from('<II', d, o)
                if c == 2:
                    so, n, st, sz = struct.unpack_from('<4I', d, o + 8)
                    strs = d[st : st + sz]
                    out = sorted(
                        (v, x)
                        for x, ty, _, _, v in struct.iter_unpack('<IBBHQ', d[so : so + 16 * n])
                        if ty & 0xE0 == 0 and ty & 0xE == 0xE
                    )
                o += z
        syms[path] = out, strs
    return syms[path]


@functools.lru_cache(None)
def headers(path):
    """Addresses where this file's Mach-O header is mapped, highest first."""
    return [
        s for s, e, off, n in sorted(files, reverse=True) if n == path and (rd(s, 4) or b'')[:4] == b'\xcf\xfa\xed\xfe'
    ]


def base(path, a):
    """Load address of the image: nearest Mach-O header at or below a, among this file's mappings."""
    for s in headers(path):
        if s <= a:
            return s
    return min((s for s, e, off, n in files if n == path), default=0)


@functools.lru_cache(None)
def where(a):
    for s, e, off, n in files:
        if s <= a < e:
            b = base(n, a)
            t, strs = table(n)
            i = bisect.bisect(t, (a - b, 1 << 40)) - 1
            nm = f'{strs[t[i][1] : strs.index(0, t[i][1])].decode()} + {a - b - t[i][0]}' if i >= 0 and t[i][0] else '?'
            return f'{os.path.basename(n)}  {nm}  (+{a - b:#x})'
    return 'unmapped/anonymous'


print(f'#0  {rip:#x} {where(rip)}')
print(
    'registers',
    ' '.join(
        f'{n}={regs[i]:#x}'
        for n, i in dict(rax=10, rbx=5, rcx=11, rdx=12, rsi=13, rdi=14, r8=9, r9=8, r12=3, r13=2, r14=1, r15=0).items()
    ),
)
print(f'fault in: {where(sig[3]) if sig else "?"}')
top = struct.unpack('<Q', rd(rsp, 8) or bytes(8))[0]
print(f'[rsp] {top:#x} {where(top)}')
frames, scan = 0, None
for i in range(1, 40):
    x = rd(rbp, 16)
    if not x or len(x) < 16:
        break
    nxt, ret = struct.unpack('<QQ', x)
    if not ret:
        break
    print(f'#{i:<2} {ret:#x} {where(ret)}')
    frames += 1
    if '_sig_restorer' in where(ret):  # Linux signal frame: the interrupted registers follow the return address
        g = struct.unpack('<23Q', rd(rbp + 16 + 40, 184))
        cr2, ip, err = g[22], g[16], g[19]
        print(
            f'    interrupted at {ip:#x} {where(ip)}\n    accessing {cr2:#x} ({"write" if err & 2 else "read"}, {"protected" if err & 1 else "not mapped"}): {where(cr2)}'
        )
        print(
            '    '
            + ' '.join(
                f'{n}={v:#x}'
                for n, v in zip('r8 r9 r10 r11 r12 r13 r14 r15 rdi rsi rbp rbx rdx rax rcx rsp'.split(), g)
            )
        )
        nxt, scan = g[10], g[15]
        frames = 0
        for q in (cr2 & ~15, g[8], g[9]):
            m = rd(q, 32)
            print(f'    [{q:#x}] {m.hex(" ", 8) if m else None}  {where(q)}')
    if nxt <= rbp and scan is None:
        break
    rbp = nxt
if frames < 4 and scan:  # no usable frame pointers: show everything on the stack that looks like a return address
    print('-- stack scan')
    n = 0
    for i, v in enumerate(struct.unpack('<600Q', (rd(scan, 4800) or b'').ljust(4800, b'\0'))):
        w = where(v) if v > 0x10000 else ''
        if ' + ' in w and '~' not in w.split()[1] and n < 30 and not w.split()[1].startswith(('__OBJC', '_OBJC', 'l_')):
            print(f'  [{i * 8:#x}] {w}')
            n += 1
