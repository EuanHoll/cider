"""Clear SG_READ_ONLY on __DATA_CONST in a local app copy. usage: unlock_data_const.py <app bundle>

Workaround: Darling's dyld write-protects __DATA_CONST before libobjc has uniqued the selector references that
newer Apple linkers put there, so libobjc crashes in fixupMethodList. The real fix is in Darling's dyld/libobjc.
Only the flag is changed, no code. Re-extract the app to undo it.
"""

import os
import struct
import sys

done = 0
for d, _, names in os.walk(sys.argv[1]):
    for n in names:
        p = os.path.join(d, n)
        if os.path.islink(p):
            continue
        with open(p, 'r+b') as f:
            h = f.read(4096)
            if h[:4] == b'\xca\xfe\xba\xbe' and struct.unpack('>I', h[4:8])[0] < 8:
                starts = [
                    struct.unpack('>5I', h[8 + 20 * i : 28 + 20 * i])[2] for i in range(struct.unpack('>I', h[4:8])[0])
                ]
            elif h[:4] == b'\xcf\xfa\xed\xfe':
                starts = [0]
            else:
                continue
            for s in starts:
                f.seek(s)
                hd = f.read(32)
                o = s + 32
                for _ in range(struct.unpack_from('<I', hd, 16)[0]):
                    f.seek(o)
                    c = f.read(72)
                    cmd, size = struct.unpack_from('<II', c)
                    if cmd == 0x19 and c[8:24].startswith(b'__DATA_CONST\0'):
                        fl = struct.unpack_from('<I', c, 68)[0]
                        if fl & 0x10:
                            f.seek(o + 68)
                            f.write(struct.pack('<I', fl & ~0x10))
                            done += 1
                    o += size
print('unlocked', done, 'segments')
