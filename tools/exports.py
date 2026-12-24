"""Which symbols does a library in a Darling root export, including re-exports? Set `root` first."""

import os
import struct

root = ''


def uleb(b, o):
    r = s = 0
    while True:
        c = b[o]
        o += 1
        r |= (c & 127) << s
        s += 7
        if c < 128:
            return r, o


def trie(b, start, size):
    out = set()
    st = [(0, b'')]
    seen = set()
    while st:
        o, p = st.pop()
        if o in seen or o >= size:
            continue
        seen.add(o)
        t, q = uleb(b, start + o)
        if t:
            out.add(p.decode('utf8', 'replace'))
        q += t
        n = b[q]
        q += 1
        for _ in range(n):
            e = b.index(b'\0', q)
            lab = b[q:e]
            c, q = uleb(b, e + 1)
            st.append((c, p + lab))
    return out


def load(path):
    with open(path, 'rb') as f:
        d = f.read()
    if d[:4] == b'\xca\xfe\xba\xbe':
        for i in range(struct.unpack('>I', d[4:8])[0]):
            c, _, o, z, _ = struct.unpack('>5I', d[8 + 20 * i : 28 + 20 * i])
            if c == 0x01000007:
                d = d[o : o + z]
                break
        else:
            return None
    if d[:4] != b'\xcf\xfa\xed\xfe' or struct.unpack('<I', d[4:8])[0] != 0x01000007:
        return None
    o = 32
    ex = set()
    re = []
    for _ in range(struct.unpack('<I', d[16:20])[0]):
        c, s = struct.unpack('<II', d[o : o + 8])
        if c == 0x8000001F:
            q = o + struct.unpack('<I', d[o + 8 : o + 12])[0]
            re.append(d[q : d.index(b'\0', q)].decode())
        elif c in (0x22, 0x80000022):
            a, z = struct.unpack('<II', d[o + 40 : o + 48])
            ex |= trie(d, a, z) if z else set()
        elif c == 0x80000033:
            a, z = struct.unpack('<II', d[o + 8 : o + 16])
            ex |= trie(d, a, z) if z else set()
        o += s
    return ex, re


cache = {}


def exports(lib, seen=()):
    if lib in cache:
        return cache[lib]
    p = os.path.realpath(root + lib)
    if not p.startswith(root) or not os.path.isfile(p):
        cache[lib] = None
        return None
    r = load(p)
    if r is None:
        cache[lib] = None
        return None
    ex = set(r[0])
    for x in r[1]:
        if x not in seen and x != lib:
            ex |= exports(x, seen + (lib,)) or set()
    cache[lib] = ex
    return ex
