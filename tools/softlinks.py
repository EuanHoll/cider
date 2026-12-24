"""List symbols WebKit looks up at runtime (soft links) that Darling does not export.

WebKit's own accessor names spell them out: PAL::get_<Framework>_<symbol>[Singleton]().
usage: softlinks.py <payload app dir> <darling root>    prints JSON {library: [symbols]} for stubgen.py
"""

import glob
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import exports as E

app, root = sys.argv[1:3]
E.root = root
found = set()
for n in ('WebCore', 'WebKit', 'WebKitLegacy', 'WebGPU'):
    p = f'{app}/Contents/Frameworks/{n}.framework/Versions/A/{n}'
    for m in re.finditer(
        rb'\0__ZN[0-9A-Za-z]*?\d+(get|init|is|softLink)_?([A-Z][A-Za-z0-9]*?)_([A-Za-z_][A-Za-z0-9_]*?)(Singleton)?Ev(?=\0)',
        open(p, 'rb').read(),
    ):
        if m[1] == b'get':
            found.add((m[2].decode(), m[3].decode()))
out, absent = {}, set()
for fw, sym in sorted(found):
    c = [
        q
        for d in ('Frameworks', 'PrivateFrameworks')
        for q in glob.glob(f'{root}/System/Library/{d}/{fw}.framework/Versions/[A-Z]/{fw}')
    ] + glob.glob(f'{root}/usr/lib/lib{fw}.dylib')
    if not c:
        absent.add(fw)
        continue
    if '_' + sym not in (E.exports(c[0][len(root) :]) or ()):
        out.setdefault(c[0][len(root) :], []).append('_' + sym)
print(len(found), 'soft-linked constants; frameworks absent:', sorted(absent), file=sys.stderr)
print(sum(map(len, out.values())), 'missing from Darling', file=sys.stderr)
print(json.dumps(out, indent=1))
