"""own-names.py LIBRARY: names that the library has itself and that its loader would look for in every library
are looked for in this one only. lld writes them so with -interposable. They stay replaceable (dyld's
__interpose works on every name that is looked up); only the search gets short. Says how many it changed. The
page hashes of the ad hoc signature are made anew.
"""

import hashlib
import struct
import sys

path = sys.argv[1]
d = bytearray(open(path, 'rb').read())
magic, _, _, _, count, size = struct.unpack_from('<6I', d)
assert magic == 0xFEEDFACF, 'one Intel library, please'
info = symbols = sign = None
at = 32
for _ in range(count):
    cmd, n = struct.unpack_from('<2I', d, at)
    # LC_DYLD_INFO
    if cmd & 0x7FFFFFFF == 0x22:
        info = struct.unpack_from('<10I', d, at + 8)
    if cmd == 2:
        symbols = struct.unpack_from('<4I', d, at + 8)
    if cmd == 0x1D:
        sign = struct.unpack_from('<2I', d, at + 8)
    at += n
first, many, texts, _ = symbols
own = set()
for i in range(many):
    name, kind, _, _, _ = struct.unpack_from('<IBBHQ', d, first + i * 16)
    # External, not for debuggers, defined
    if kind & 1 and not kind & 0xE0 and kind & 0xE:
        s = texts + name
        own.add(bytes(d[s : d.index(0, s)]))
changed, others = set(), set()


def uleb(p):
    while d[p] & 0x80:
        p += 1
    return p + 1


for start, length in (info[2:4], info[6:8]):  # those at the start, those at first use
    p, end, where, name, weak = start, start + length, None, b'', 0
    while p < end:
        op, low, here = d[p] & 0xF0, d[p] & 15, p
        p += 1
        if op in (0x10, 0x30):
            where = here
        elif op == 0x20:
            where = None
            p = uleb(p)
        elif op == 0x40:
            stop = d.index(0, p)
            name = bytes(d[p:stop])
            weak = low & 1
            p = stop + 1
        elif op in (0x60, 0x70, 0x80):
            p = uleb(p)
        # The names after one mark share it; one that may be missing is as missing here
        elif op >= 0x90 and op <= 0xC0:
            # "in every library"; "in library 0", which is this one
            if where is not None and d[where] in (0x3E, 0x10):
                if name in own:
                    d[where] = 0x10
                    changed.add(name)
                elif weak:
                    others.add(name)
                else:
                    sys.exit(f'{name} is in another library, but nothing says in which')
            if op == 0xA0:
                p = uleb(p)
            elif op == 0xC0:
                p = uleb(uleb(p))
        elif op not in (0, 0x50):
            sys.exit(f'unknown mark {op:x}')
if sign:
    s = sign[0]
    magic, _, blobs = struct.unpack_from('>3I', d, s)
    for i in range(blobs):
        c = s + struct.unpack_from('>I', d, s + 12 + i * 8 + 4)[0]
        if struct.unpack_from('>I', d, c)[0] == 0xFADE0C02:
            hashes, _, _, pages, limit = struct.unpack_from('>5I', d, c + 16)
            page = 1 << d[c + 39]
            assert d[c + 36 : c + 38] == b'\x20\x02', 'not SHA-256'
            for k in range(pages):
                d[c + hashes + 32 * k : c + hashes + 32 * k + 32] = hashlib.sha256(
                    d[k * page : min(limit, k * page + page)]
                ).digest()
open(path, 'wb').write(d)
print(f'{len(changed)} names are looked for in the library itself only; missing: {len(others)}')
