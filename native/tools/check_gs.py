"""Checks the rule in src/patch.cpp that finds gs: instructions by their bytes against a real disassembly of Darling's
own libraries (never Apple's). First, in WSL, per library: llvm-objdump -d --arch=x86_64 F | grep %gs: | sed "s|^|F |"
Usage: check_gs.py <usr/lib folder> <that listing>"""
import collections, re, struct, sys
root, listing = sys.argv[1:]; true = collections.defaultdict(dict)
for l in open(listing):
    f, a, rest = l.split(None, 2)
    if re.fullmatch('[0-9a-f]+:', a): true[f][int(a[:-1], 16)] = rest.strip()
two = set(range(0x10, 0x18)) | {0x28, 0x29, 0x6e, 0x6f, 0x7e, 0x7f} | set(range(0x40, 0x50)) | {0xb0, 0xb1, 0xb6, 0xb7, 0xbe, 0xbf, 0xc0, 0xc1, 0xd6, 0xba, 0xa3, 0xab}
one = {o for o in range(0x40) if o & 7 < 4} | {0x63} | set(range(0x80, 0x8c)) | {0x69, 0x6b, 0xc0, 0xc1, 0xc6, 0xc7, 0xd1, 0xd3, 0xf6, 0xf7, 0xfe, 0xff}
def match(b, i, short):
    q = i + 1; w = 0
    while b[q] in (0x66, 0xf0, 0xf2, 0xf3): q += 1
    if b[q] & 0xf0 == 0x40: w = b[q] & 8; q += 1
    op = b[q]; q += 1
    if op == 0xf:
        if b[q] not in two: return False
        q += 1
    elif op not in one: return False
    r = b[q]; q += 1
    if short and w and op == 0x8b and not 0x70 <= b[i - 1] <= 0x7f and b[i - 1] != 0xeb and (r >> 6 == 0 and r & 7 not in (4, 5) or r >> 6 == 1 and r & 7 == 5 and b[q] == 0): return True
    return r >> 6 == 0 and r & 7 == 4 and b[q] & 7 == 5 and -0x1000 < int.from_bytes(b[q + 1:q + 5], 'little', signed=True) < 0x2000
right = wrong = 0
for f in true:
    b = open(f'{root}/{f}', 'rb').read(); p = 32
    for _ in range(struct.unpack_from('<I', b, 16)[0]):
        c, n = struct.unpack_from('<II', b, p)
        if c == 0x19 and b[p + 8:p + 14] == b'__TEXT': vm, _, lo, size = struct.unpack_from('<QQQQ', b, p + 24)
        p += n
    got = {lo + x.start() - lo + vm for x in re.finditer(b'\x65', b[lo:lo + size - 16]) if match(b, lo + x.start(), f.endswith('libsystem_c.dylib'))}
    for a in got ^ true[f].keys(): wrong += 1; print('false match' if a in got else 'missed', f, hex(a), true[f].get(a, ''))
    right += len(got & true[f].keys())
print(right, 'right,', wrong, 'wrong')
