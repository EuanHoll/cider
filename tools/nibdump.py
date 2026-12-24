#!/usr/bin/env python3
"""List the objects in a compiled nib (NIBArchive): nibdump.py file.nib [ClassName ...]"""

import struct
import sys


def load(path):
    b = open(path, 'rb').read()
    assert b[:10] == b'NIBArchive', 'not a NIBArchive'
    n = struct.unpack_from('<10I', b, 10)

    def varint(o):
        v = s = 0
        while True:
            c = b[o]
            o += 1
            v |= (c & 0x7F) << s
            s += 7
            if c & 0x80:
                return v, o

    o, objects = n[3], []
    for _ in range(n[2]):
        c, o = varint(o)
        f, o = varint(o)
        k, o = varint(o)
        objects.append((c, f, k))
    o, keys = n[5], []
    for _ in range(n[4]):
        l, o = varint(o)
        keys.append(b[o : o + l].decode())
        o += l
    o, values = n[7], []
    for _ in range(n[6]):
        k, o = varint(o)
        t = b[o]
        o += 1
        if t in (4, 5, 9):
            v = {4: False, 5: True, 9: None}[t]
        elif t == 8:
            l, o = varint(o)
            v = b[o : o + l]
            o += l
        elif t == 10:
            v = '#%d' % struct.unpack_from('<I', b, o)
            o += 4
        else:
            f = {0: '<b', 1: '<h', 2: '<i', 3: '<q', 6: '<f', 7: '<d'}[t]
            v = struct.unpack_from(f, b, o)[0]
            o += struct.calcsize(f)
        values.append((keys[k], v))
    o, classes = n[9], []
    for _ in range(n[8]):
        l, o = varint(o)
        e, o = varint(o)
        o += 4 * e
        classes.append(b[o : o + l].rstrip(b'\0').decode())
        o += l
    return [(classes[c], values[f : f + k]) for c, f, k in objects]


if __name__ == '__main__':
    objects = load(sys.argv[1])

    def show(v):
        if isinstance(v, str) and v[0] == '#':
            c, f = objects[int(v[1:])]
            if 'String' in c:
                return v + ' ' + repr(next((x for k, x in f if k == 'NS.bytes'), b'').decode(errors='replace'))
            return v + ' ' + c
        return repr(v)

    for i, (c, f) in enumerate(objects):
        if len(sys.argv) > 2 and c not in sys.argv[2:]:
            continue
        print(f'#{i} {c}')
        for k, v in f:
            print('   ', k, '=', show(v))
