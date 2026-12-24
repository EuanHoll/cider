"""Checks that a package holds nothing of Apple's Safari and nothing personal.
check.py list <unpacked Apple package> <list>     writes the names and SHA-256 of Apple's files: as they are,
                                                  x86-64 only, and with our changes
check.py mac <folder> <list>                      compares every file of our Mac folder with that list
check.py dist <package folder> <list> [name...]   the same for the finished package, also inside mac.cpio.xz;
                                                  the names must not occur in it
"""

import hashlib
import json
import lzma
import os
import re
import struct
import sys

APP = 'Safari Technology Preview.app'


def thin(d):  # the x86-64 part of a universal program
    if d[:4] != b'\xca\xfe\xba\xbe' or struct.unpack_from('>I', d, 4)[0] > 7:
        return d
    for i in range(struct.unpack_from('>I', d, 4)[0]):
        cpu, _, at, size, _ = struct.unpack_from('>5I', d, 8 + 20 * i)
        if cpu == 0x01000007:
            return d[at : at + size]
    return d


def unlocked(d):  # what tools/unlock_data_const.py makes of it
    if d[:4] != b'\xcf\xfa\xed\xfe':
        return d
    d = bytearray(d)
    o = 32
    for _ in range(struct.unpack_from('<I', d, 16)[0]):
        cmd, size = struct.unpack_from('<II', d, o)
        if cmd == 0x19 and d[o + 8 : o + 21] == b'__DATA_CONST\0':
            struct.pack_into('<I', d, o + 68, struct.unpack_from('<I', d, o + 68)[0] & ~0x10)
        o += size
    return bytes(d)


def sha(d):
    return hashlib.sha256(d).hexdigest()


def tree(top):
    for d, dirs, names in os.walk(top):
        for n in names:
            p = os.path.join(d, n)
            if not os.path.islink(p):
                yield os.path.relpath(p, top).replace(os.sep, '/'), p


def cpio(f):  # the files in a cpio archive (odc)
    while True:
        h = f.read(76)
        assert h[:6] == b'070707', 'not a cpio archive'
        name = f.read(int(h[59:65], 8))[:-1].decode()
        size = int(h[65:76], 8)
        mode = int(h[18:24], 8)
        data = f.read(size)
        if name == 'TRAILER!!!':
            return
        if mode >> 12 == 8:
            yield name.removeprefix('./'), data
        elif mode >> 12 == 10:
            yield name.removeprefix('./') + ' (link)', data


CREDIT = 'Licences/GPL 3 (Cider, Darling).txt'  # names Cider's author, who may well be the user that packs it


def compare(files, apple, words):
    names, sums, bad, n, seen = set(apple['names']), {x: k for k, v in apple['sums'].items() for x in v}, [], 0, {}
    for name, d in files:
        n += 1
        same = seen.setdefault(name.lower(), name)
        if same != name:
            bad.append(f'{name}: Windows takes this for the same name as {same}')
        if name in names or APP in name:
            bad.append(f'{name}: the name of a file of Apple\'s package')
        for v in {sha(d), sha(thin(d))} if d else ():
            if v in sums:
                bad.append(f'{name}: the same as Apple\'s {sums[v]}')
        if re.search(r'(^|/)(Users|home)/[^/]+/|\.log$|(^|/)\.(DS_Store|bash_history)$', name):
            bad.append(f'{name}: something of a user')
        for w in words if name != CREDIT else ():
            if re.search(rb'(?i)(?<![a-z])' + re.escape(w.encode()) + rb'(?![a-z])', d) or re.search(
                rb'(?i)(?<![a-z]\0)' + re.escape(w.encode('utf-16le')) + rb'(?![a-z]\0)', d
            ):
                bad.append(f'{name}: contains the name "{w}"')
    for b in bad[:20]:
        print('FAILED', b)
    print(
        f'{n} files compared with {len(names)} of Apple\'s:',
        f'{len(bad)} problems' if bad else 'none of them is in the package',
    )
    return not bad


if sys.argv[1] == 'list':
    names, sums = [], {}
    for name, p in tree(sys.argv[2]):
        d = open(p, 'rb').read()
        names.append(name)
        if d:
            sums[name] = sorted({sha(d), sha(thin(d)), sha(unlocked(thin(d)))})
    json.dump({'names': names, 'sums': sums}, open(sys.argv[3], 'w'))
else:
    apple, words = json.load(open(sys.argv[3])), sys.argv[4:]

    def files():
        for name, p in tree(sys.argv[2]):
            if name.endswith('.cpio.xz') and sys.argv[1] == 'dist':
                yield from cpio(lzma.open(p))
            else:
                yield name, open(p, 'rb').read()

    sys.exit(not compare(files(), apple, words))
