"""List Objective-C selectors Safari sends that neither Safari nor Darling mentions implementing.

usage: selectors.py <app dir> <darling root>     prints "count selector  <- binaries"
Reads selector references and method-list names only. A listed selector is certainly missing;
a selector Darling merely mentions (without implementing it on the right class) is not listed.
"""

import collections
import os
import struct
import sys

app, root = sys.argv[1:3]


def slice64(p):
    d = open(p, 'rb').read()
    if d[:4] == b'\xca\xfe\xba\xbe' and struct.unpack_from('>I', d, 4)[0] < 8:
        for i in range(struct.unpack_from('>I', d, 4)[0]):
            c, _, o, z, _ = struct.unpack_from('>5I', d, 8 + 20 * i)
            if c == 0x01000007:
                return d[o : o + z]
    return d if d[:8] == b'\xcf\xfa\xed\xfe\x07\x00\x00\x01' else None


def sections(d):
    o, out = 32, []
    for _ in range(struct.unpack_from('<I', d, 16)[0]):
        c, z = struct.unpack_from('<II', d, o)
        if c == 0x19:
            for i in range(struct.unpack_from('<I', d, o + 64)[0]):
                s = o + 72 + 80 * i
                a, n, f = struct.unpack_from('<QQI', d, s + 32)
                out.append((d[s : s + 16].rstrip(b'\0').decode(), a, n, f))
        o += z
    return out


def machos(top):
    for r, _, fs in os.walk(top):
        for f in fs:
            p = os.path.join(r, f)
            if os.path.islink(p) or os.path.getsize(p) < 4096:
                continue
            with open(p, 'rb') as h:
                if h.read(4) not in (b'\xca\xfe\xba\xbe', b'\xcf\xfa\xed\xfe'):
                    continue
            d = slice64(p)
            if d:
                yield p, d


sent, implemented = collections.defaultdict(set), set()
for p, d in machos(app):
    S = sections(d)
    by = {n: (a, z, f) for n, a, z, f in S}
    if '__objc_selrefs' not in by:
        continue
    a, z, f = by['__objc_selrefs']
    na, nz, nf = by['__objc_methname']

    def name(slot):
        t = struct.unpack_from('<Q', d, f + slot - a)[0] & 0xFFFFFFFFF
        if na <= t < na + nz:
            q = nf + t - na
            return d[q : d.index(b'\0', q)].decode()

    refs = {name(a + i) for i in range(0, z, 8)} - {None}
    if '__objc_methlist' in by:
        ma, mz, mf = by['__objc_methlist']
        o = 0
        while o + 8 <= mz:
            e, n = struct.unpack_from('<II', d, mf + o)
            if e >> 31 and e & 0xFFFC == 12 and n < 100000:
                for i in range(n):
                    q = o + 8 + 12 * i
                    slot = ma + q + struct.unpack_from('<i', d, mf + q)[0]
                    if a <= slot < a + z:
                        implemented.add(name(slot))
                o += 8 + 12 * n
            else:
                o += 4
    for s in refs:
        sent[s].add(os.path.basename(p))
known = set()
for p, d in machos(root + '/System/Library'):
    for n, a, z, f in sections(d):
        if n == '__objc_methname':
            known.update(d[f : f + z].split(b'\0'))
for p, d in machos(root + '/usr/lib'):
    for n, a, z, f in sections(d):
        if n == '__objc_methname':
            known.update(d[f : f + z].split(b'\0'))
miss = {s: b for s, b in sent.items() if s not in implemented and s.encode() not in known}
print(len(sent), 'selectors sent,', len(miss), 'unknown', file=sys.stderr)
for s, b in sorted(miss.items(), key=lambda x: (sorted(x[1]), x[0])):
    print(s, ' <-', ' '.join(sorted(b)))
