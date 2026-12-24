"""Checks the rule in src/patch.cpp that finds gs: instructions by their bytes against a real disassembly of Darling's
own libraries (never Apple's). First, in WSL, per library: llvm-objdump -d --arch=x86_64 F | grep %gs: | sed "s|^|F |"
Usage: check_gs.py <usr/lib folder> <that listing>"""

import collections
import re
import struct
import sys

root, listing = sys.argv[1:]
true = collections.defaultdict(dict)
for l in open(listing):
    f, a, rest = l.split(None, 2)
    if re.fullmatch('[0-9a-f]+:', a):
        true[f][int(a[:-1], 16)] = rest.strip()
two = (
    set(range(0x10, 0x18))
    | {0x28, 0x29, 0x6E, 0x6F, 0x7E, 0x7F}
    | set(range(0x40, 0x50))
    | {0xB0, 0xB1, 0xB6, 0xB7, 0xBE, 0xBF, 0xC0, 0xC1, 0xD6, 0xBA, 0xA3, 0xAB}
)
one = (
    {o for o in range(0x40) if o & 7 < 4}
    | {0x63}
    | set(range(0x80, 0x8C))
    | {0x69, 0x6B, 0xC0, 0xC1, 0xC6, 0xC7, 0xD1, 0xD3, 0xF6, 0xF7, 0xFE, 0xFF}
)


def match(b, i, short):
    q = i + 1
    w = 0
    while b[q] in (0x66, 0xF0, 0xF2, 0xF3):
        q += 1
    if b[q] & 0xF0 == 0x40:
        w = b[q] & 8
        q += 1
    op = b[q]
    q += 1
    if op == 0xF:
        if b[q] not in two:
            return False
        q += 1
    elif op not in one:
        return False
    r = b[q]
    q += 1
    if (
        short
        and w
        and op == 0x8B
        and not 0x70 <= b[i - 1] <= 0x7F
        and b[i - 1] != 0xEB
        and (r >> 6 == 0 and r & 7 not in (4, 5) or r >> 6 == 1 and r & 7 == 5 and b[q] == 0)
    ):
        return True
    return (
        r >> 6 == 0
        and r & 7 == 4
        and b[q] & 7 == 5
        and -0x1000 < int.from_bytes(b[q + 1 : q + 5], 'little', signed=True) < 0x2000
    )


right = wrong = 0
for f in true:
    b = open(f'{root}/{f}', 'rb').read()
    p = 32
    for _ in range(struct.unpack_from('<I', b, 16)[0]):
        c, n = struct.unpack_from('<II', b, p)
        if c == 0x19 and b[p + 8 : p + 14] == b'__TEXT':
            vm, _, lo, size = struct.unpack_from('<QQQQ', b, p + 24)
        p += n
    got = {
        lo + x.start() - lo + vm
        for x in re.finditer(b'\x65', b[lo : lo + size - 16])
        if match(b, lo + x.start(), f.endswith('libsystem_c.dylib'))
    }
    for a in got ^ true[f].keys():
        wrong += 1
        print('false match' if a in got else 'missed', f, hex(a), true[f].get(a, ''))
    right += len(got & true[f].keys())
print(right, 'right,', wrong, 'wrong')
