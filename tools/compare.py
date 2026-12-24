"""Which of Safari's strong/weak system imports does a Darling root export? Reads symbol/export tables only."""

import json
import sys
import os
import collections

root, needf = sys.argv[1:3]
need = json.load(open(needf))
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import exports as E

E.root = root
exports = E.exports
cache = E.cache
for l in need:
    if l.startswith('/'):
        exports(l)
anywhere = set().union(*(e for e in cache.values() if e))
moved = {}
optional = {}
T = collections.Counter()
miss = []
nolib = []
for lib, (st, wk, _) in need.items():
    if lib[0] not in '/!':
        continue
    ex = exports(lib) if lib[0] == '/' else set()
    T['strong'] += len(st)
    T['weak'] += len(wk)
    if ex is None:
        nolib.append((len(st), len(wk), lib))
        T['strong_nolib'] += len(st)
        continue
    o = [s for s in wk if s not in ex]
    if o and lib[0] == '/':
        optional[lib] = o
    m = [s for s in st if s not in ex]
    moved.update({s: lib for s in m if s in anywhere})
    T['strong_ok'] += len(st) - len(m)
    T['strong_missing'] += len(m)
    if m:
        miss.append((len(m), len(st), lib, m))
print(dict(T))
print('libraries needed', len([l for l in need if l[0] == '/']), 'absent', len(nolib))
print('exported, but by a different library:', len(moved), dict(list(moved.items())[:12]))
print('\nABSENT LIBRARIES (strong,weak)')
for a, b, l in sorted(nolib, reverse=True):
    print(f'{a:4}{b:4} {l}')
print('\nPRESENT BUT INCOMPLETE')
for a, b, l, m in sorted(miss, reverse=True):
    print(f'{a:4}/{b:<4} {l}  e.g. {", ".join(m[:3])}')
json.dump(
    {'optional': optional, 'absent': sorted(nolib, reverse=True), 'missing': {l: m for _, _, l, m in miss}},
    open(sys.argv[3], 'w'),
    indent=1,
)
