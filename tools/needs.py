"""What the programs need from the system's libraries: libraries, and functions of each.

needs.py BINS.json OUT.json
"""

import json
import sys
import collections

b = json.load(open(sys.argv[1]))
own = set()
need = collections.defaultdict(lambda: [set(), set()])
libs = collections.defaultdict(set)


def base(p):
    return p.split('/')[-1]


bundled = {base(n) for n in b}
for n, a in b.items():
    r = a['x86_64']
    for d, k in r['dylibs']:
        if d.startswith(('/System/', '/usr/lib')):
            libs[d].add(k)
    own.update(r['exports'])
allu = set()
for n, a in b.items():
    r = a['x86_64']
    for s, o, w in r['imports']:
        if 1 <= o <= len(r['dylibs']):
            lib = r['dylibs'][o - 1][0]
        else:
            lib = {0: 'self', 0xFE: 'dynamic_lookup', 0xFF: 'main'}.get(o, str(o))
        if s in own and (lib.startswith('@') or base(lib) in bundled):
            continue
        # Safari's copy replaces the system one at runtime, so a symbol its copy lacks must come from elsewhere.
        if lib.startswith('@') or base(lib) in bundled:
            lib = '!overridden'
        need[lib][w].add(s)
        allu.add(s)
strong = set().union(*(v[0] for v in need.values()))
print(
    'distinct external symbols',
    len(allu),
    'strong',
    len(strong),
    'objc classes',
    sum(s.startswith('_OBJC_CLASS_$_') for s in allu),
    'swift',
    sum(s.startswith('_$s') for s in allu),
)
pub = [l for l in need if '/PrivateFrameworks/' not in l]
pri = [l for l in need if '/PrivateFrameworks/' in l]
print(
    'libs public',
    len(pub),
    'private',
    len(pri),
    'symbols from private',
    len(set().union(*(need[l][0] | need[l][1] for l in pri))),
)
print(
    'linked system libs',
    len(libs),
    'load-kinds',
    collections.Counter('weak' if v == {'weak'} else 'strong' for v in libs.values()),
)
for l, v in sorted(need.items(), key=lambda k: -len(k[1][0] | k[1][1])):
    print(f'{len(v[0]):5} strong {len(v[1]):4} weak  {l}')
for l in libs:
    if base(l) not in bundled:
        need[l]  # makes an empty entry for it
json.dump(
    {l: [sorted(v[0]), sorted(v[1]), bool(libs.get(l, set()) - {'weak'})] for l, v in need.items()},
    open(sys.argv[2], 'w'),
)
