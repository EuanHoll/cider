"""Inventory the Mach-O files in a gzip'd cpio payload and their system imports."""

import gzip
import struct
import sys
import json
import collections

payload, out = sys.argv[1], sys.argv[2]
CPU = {0x01000007: 'x86_64', 0x0100000C: 'arm64', 7: 'i386'}
DY = {0xC: 'load', 0x80000018: 'weak', 0x8000001F: 'reexport', 0x20: 'lazy', 0x80000023: 'upward'}


def entries(f):
    while True:
        m = f.read(6)
        if m == b'070707':
            h = f.read(70)
            mode = int(h[12:18], 8)
            ns = int(h[53:59], 8)
            fs = int(h[59:70], 8)
            name = f.read(ns)[:-1].decode()
            data = f.read(fs)
        elif m in (b'070701', b'070702'):
            h = f.read(104)
            v = [int(h[i : i + 8], 16) for i in range(0, 104, 8)]
            mode, fs, ns = v[1], v[6], v[11]
            name = f.read(ns)[:-1].decode()
            f.read(-(110 + ns) % 4)
            data = f.read(fs)
            f.read(-fs % 4)
        else:
            raise SystemExit(f'unknown cpio magic {m!r}')
        if name == 'TRAILER!!!':
            return
        yield name, mode, data


def cstr(b, o):
    return b[o : b.index(b'\0', o)].decode('utf8', 'replace')


def slices(d):
    if len(d) < 32:
        return
    m = d[:4]
    if m == b'\xca\xfe\xba\xbe':
        n = struct.unpack('>I', d[4:8])[0]
        if n > 8:
            return
        for i in range(n):
            c, s, o, z, a = struct.unpack('>5I', d[8 + 20 * i : 28 + 20 * i])
            yield c, s, d[o : o + z]
    elif m == b'\xcf\xfa\xed\xfe':
        c, s = struct.unpack('<II', d[4:12])
        yield c, s, d


def chained(b, o):
    """Imports from LC_DYLD_CHAINED_FIXUPS: the list dyld really binds (the symbol table can omit entries)."""
    _, _, io, so, n, fmt, sf = struct.unpack_from('<7I', b, o)
    assert sf == 0, 'compressed chained symbols'
    for i in range(n):
        if fmt == 3:
            v = struct.unpack_from('<Q', b, o + io + 16 * i)[0]
            lib, w, nm = v & 0xFFFF, v >> 16 & 1, v >> 32
        else:
            v = struct.unpack_from('<I', b, o + io + (4 if fmt == 1 else 8) * i)[0]
            lib, w, nm = v & 0xFF, v >> 8 & 1, v >> 9
        yield [cstr(b, o + so + nm), lib, bool(w)]


def trie(b, start, size):
    def uleb(o):
        r = s = 0
        while True:
            c = b[o]
            o += 1
            r |= (c & 127) << s
            s += 7
            if c < 128:
                return r, o

    st = [(0, b'')] if size else []
    seen = set()
    while st:
        o, p = st.pop()
        if o in seen or o >= size:
            continue
        seen.add(o)
        t, q = uleb(start + o)
        if t:
            yield p.decode('utf8', 'replace')
        q += t
        n = b[q]
        q += 1
        for _ in range(n):
            e = b.index(b'\0', q)
            lab = b[q:e]
            c, q = uleb(e + 1)
            st.append((c, p + lab))


def parse(b):
    ft, nc = struct.unpack('<II', b[12:20])
    o = 32
    r = dict(filetype=ft, dylibs=[], rpaths=[], id=None, minos=None, sdk=None, imports=[], exports=[])
    sy = cf = None
    tr = []
    for _ in range(nc):
        c, s = struct.unpack('<II', b[o : o + 8])
        x = b[o : o + s]
        if c in DY:
            r['dylibs'].append([cstr(x, struct.unpack('<I', x[8:12])[0]), DY[c]])
        elif c == 0xD:
            r['id'] = cstr(x, struct.unpack('<I', x[8:12])[0])
        elif c == 0x8000001C:
            r['rpaths'].append(cstr(x, 12))
        elif c == 2:
            sy = struct.unpack('<4I', x[8:24])
        elif c == 0x80000034:
            cf = struct.unpack('<I', x[8:12])[0]
        elif c == 0x80000033:
            tr.append(struct.unpack('<II', x[8:16]))
        elif c in (0x22, 0x80000022):
            tr.append(struct.unpack('<II', x[40:48]))
        elif c == 0x32:
            v = struct.unpack('<II', x[12:20])
            r['minos'], r['sdk'] = ['%d.%d' % (q >> 16, q >> 8 & 255) for q in v]
        o += s
    if sy:
        so, n, st, _ = sy
        for i in range(n):
            x, t, _, d, _v = struct.unpack_from('<IBBHQ', b, so + 16 * i)
            if t & 0xE0 or not t & 1:
                continue
            nm = cstr(b, st + x)
            if t & 0xE == 0:
                r['imports'].append([nm, d >> 8, bool(d & 0x40)])
            else:
                r['exports'].append(nm)
    if cf is not None:
        r['imports'] = list(chained(b, cf))
    r['chained'] = cf is not None
    for a, z in tr:
        r['exports'] += trie(b, a, z)
    r['exports'] = sorted(set(r['exports']))
    return r


bins, total, nfiles, links = {}, 0, 0, 0
with gzip.open(payload, 'rb') as f:
    for name, mode, data in entries(f):
        nfiles += 1
        total += len(data)
        if mode & 0o170000 == 0o120000:
            links += 1
            continue
        for c, s, b in slices(data):
            r = parse(b)
            r['size'] = len(b)
            bins.setdefault(name, {})[CPU.get(c, hex(c)) + ('e' if c == 0x0100000C and s & 0xFF == 2 else '')] = r
json.dump(bins, open(out, 'w'))
print(f'files={nfiles} symlinks={links} bytes={total:,} macho={len(bins)}')
print('using chained fixups:', sum(a['x86_64']['chained'] for a in bins.values()))
print('archs', collections.Counter(','.join(sorted(a)) for a in bins.values()))
for n, a in sorted(bins.items(), key=lambda k: -max(r['size'] for r in k[1].values()))[:45]:
    r = a.get('x86_64') or next(iter(a.values()))
    print(f"{r['size'] / 1e6:8.1f}MB ft={r['filetype']} min={r['minos']} sdk={r['sdk']} imp={len(r['imports'])} {n}")
