"""List frameworks, classes and symbols that Safari loads at runtime (dlopen/dlsym) and Darling lacks.

usage: softframeworks.py <app dir> <darling root>    prints JSON {"libraries": [...], "classes": [...],
                                                     "symbols": [...]}
Sources: path strings, and the local names Apple's soft-linking macros generate (getFooClass, getFooSymbolLoc).
"""

import json
import os
import re
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import exports as E

app, root = sys.argv[1:3]
E.root = root


def x86(p):
    d = open(p, 'rb').read()
    if d[:4] == b'\xca\xfe\xba\xbe' and struct.unpack_from('>I', d, 4)[0] < 8:
        for i in range(struct.unpack_from('>I', d, 4)[0]):
            c, _, o, z, _ = struct.unpack_from('>5I', d, 8 + 20 * i)
            if c == 0x01000007:
                return d[o : o + z]
    return d if d[:8] == b'\xcf\xfa\xed\xfe\x07\x00\x00\x01' else None


paths, classes, symbols, inits, functions = set(), set(), set(), set(), set()
for r, _, fs in os.walk(app):
    for f in fs:
        p = os.path.join(r, f)
        if os.path.islink(p) or os.path.getsize(p) < 4096:
            continue
        d = x86(p)
        if not d:
            continue
        paths |= {
            m.decode()
            for m in re.findall(rb'(?<=\0)/System/Library/(?:Private)?Frameworks/[\w./]+(?=\0)', d)
            if b'.framework/' in m
        }
        paths |= {m.decode() for m in re.findall(rb'(?<=\0)/usr/lib/[\w./]+\.dylib(?=\0)', d)}
        classes |= {m.decode() for m in re.findall(rb'\0_+get([A-Z_]\w+?)Class(?:_block_invoke[.\w]*)?(?=\0)', d)}
        # C++ names carry their length: L40initAccessibilityAXAnimatedImagesEnabledEv
        for m in re.finditer(rb'(?<=[A-Z])(\d+)(init(?=[A-Z])|softLink_)', d):
            n = d[m.end(1) : m.end(1) + int(m[1][-3:])].decode('latin1')
            if len(n) == int(m[1][-3:]) and re.fullmatch(r'\w+', n):
                if n.startswith('init'):
                    inits.add(n[4:])
                elif '_' in n[9:]:
                    functions.add(n[9:].split('_', 1)[1])
        inits |= {m.decode() for m in re.findall(rb'\0_init([A-Z]\w+)(?=\0)', d)}
        classes |= {m.decode() for m in re.findall(rb'\0_*ZL\d+get([A-Z_]\w+?)Classv(?:_block_invoke[.\w]*)?(?=\0)', d)}
        symbols |= {
            m.decode() for m in re.findall(rb'\0_*ZL\d+get([A-Za-z_]\w+?)SymbolLocv(?:_block_invoke[.\w]*)?(?=\0)', d)
        }
        symbols |= {
            m.decode() for m in re.findall(rb'\0_+get([A-Za-z_]\w+?)SymbolLoc(?:_block_invoke[.\w]*)?(?=\0)', d)
        }
own = {
    s[14:]
    for a in json.load(open(os.path.expanduser('~/safari-work/bins.json'))).values()
    for s in a['x86_64']['exports']
    if s.startswith('_OBJC_CLASS_$_')
}


def exists(p):
    return os.path.exists(root + p)


everything = set()
for d, _, fs in os.walk(root + '/System/Library'):
    m = re.search(r'/([^/]+)\.framework/Versions/[A-Z]$', d)
    if m and m[1] in fs and not os.path.islink(d):
        everything |= E.exports((d + '/' + m[1])[len(root) :]) or set()
for f in os.listdir(root + '/usr/lib'):
    if f.endswith('.dylib'):
        everything |= E.exports('/usr/lib/' + f) or set()
# WebKit's names join framework and function: initAccessibilityAXAnimatedImagesEnabled.
fw = {m[1] for p in paths for m in [re.search(r'/([^/]+)\.framework', p)] if m} | {
    d.split('.')[0] for k in ('Frameworks', 'PrivateFrameworks') for d in os.listdir(f'{root}/System/Library/{k}')
}
for i in inits:
    for f in sorted((f for f in fw if i.startswith(f) and len(i) > len(f)), key=len, reverse=True)[:1]:
        functions.add(i[len(f) :])
# WebKit stops if one of these classes is missing and it wants it (its optional classes must stay missing).
classes |= {
    i
    for i in inits
    if re.match(
        r'PK[A-Z]|SOAuthorization|_?WT[A-Z]|MTMaterialLayer|DDDetectionController|DDMacAction|LPFileMetadata|ML[CG]PUComputeDevice|QLItem|RSABSSATokenBlinder|TUCall$',
        i,
    )
}
symbols |= {
    f.lstrip('_') if '_' + f not in everything and '_' + f.lstrip('_') in everything else f
    for f in functions
    if not f.startswith('Library')
}
print(
    json.dumps(
        {
            'libraries': sorted(p for p in paths if not exists(p)),
            'classes': sorted(c for c in classes - own if '_OBJC_CLASS_$_' + c not in everything),
            'symbols': sorted(s for s in symbols if '_' + s not in everything),
            'functions': sorted(f for f in functions if '_' + f not in everything),
        },
        indent=1,
    )
)
print(len(paths), 'paths', len(classes), 'classes', len(symbols), 'symbols loaded at runtime', file=sys.stderr)
