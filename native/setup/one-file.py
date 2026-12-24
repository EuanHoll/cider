"""Makes one program of a package's folder: one-file.py <build/dist> <Cider Setup.exe to write>. The files
follow the setup program, then their list (length and name) and its length; install.cpp (Parts) reads it. A
program that Windows runs may have anything behind it.
"""

import pathlib
import struct
import sys

dist, out = map(pathlib.Path, sys.argv[1:])
files = sorted(p for d in ('files', 'Licences') for p in (dist / d).iterdir())
assert (dist / 'files' / 'mac.cpio.xz') in files
out.parent.mkdir(exist_ok=True)
listed = ''.join(f'{p.stat().st_size} {p.parent.name}/{p.name}\n' for p in files).encode()
with open(out, 'wb') as f:
    for p in [dist / 'Cider Setup.exe', *files]:
        f.write(p.read_bytes())
    f.write(listed + struct.pack('<Q', len(listed)) + b'CIDER PACKAGE 1\n')
print(f'{out}: {out.stat().st_size / 1e6:.0f} MB, {len(files)} files')
