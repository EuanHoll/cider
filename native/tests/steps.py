"""How a page's pictures are made, step by step.
python tests/steps.py [--root folder] [--from S] [--to S] [--all]
WebKit marks each step in all its programs (compat/steps.m). Before Safari starts: an empty file
usr/local/lib/steps-log in the root; afterwards this shows the marks of all programs in one row by time. Without
--all: one line for each picture, and those that came more than 50 ms after the one before with all that
happened in between.
"""

import argparse
import collections
import pathlib
import struct

NAMES = {
    5007: 'style{',
    5008: '}style',
    5011: 'layout{',
    5012: '}layout',
    5017: 'rAF{',
    5018: '}rAF',
    5025: 'refresh->main',
    5028: 'schedule',
    5029: 'trigger',
    5030: 'update{',
    5031: '}update',
    5032: 'layers{',
    5033: '}layers',
    5040: 'scroll thread waits for the page{',
    5041: '}scroll thread waits',
    5042: 'scroll refresh{',
    5043: '}scroll refresh',
    5055: 'scrollTo',
    12001: 'flush{',
    12002: '}flush',
    12003: 'build{',
    12004: '}build',
    12005: 'sync message{',
    12006: '}sync message',
    12013: 'frozen{',
    12014: '}frozen',
    12015: 'paint{',
    12016: '}paint',
    12028: 'schedule layers',
    12029: 'link',
    14001: 'commit{',
    14002: '}commit',
    14015: 'animations{',
    14016: '}animations',
    16001: 'draw{',
    16002: '}draw',
}
a = argparse.ArgumentParser()
a.add_argument('--root', default=pathlib.Path(__file__).resolve().parent.parent / 'root')
a.add_argument('--from', dest='a', type=float, default=0)
a.add_argument('--to', type=float, default=1e9)
a.add_argument('--all', action='store_true')
o = a.parse_args()
rows = []
for f in pathlib.Path(o.root).glob('private/tmp/steps-*.log'):
    r = [x for x in struct.iter_unpack('<IIQQ', f.read_bytes()) if x[2]]
    c = {x[0] for x in r}
    who = 'Safari' if 14001 in c else 'page' if 5030 in c else 'GPU' if 16001 in c else f.stem[6:]
    rows += [
        (t / 1e9, who + ('' if who != 'page' else f.stem[6:]), code, thread, value) for code, thread, t, value in r
    ]
rows.sort()
t0 = rows[0][0]
print(len(rows), 'marks,', f'{rows[-1][0] - t0:.1f} s:', dict(collections.Counter(r[1] for r in rows)))


def line(r):
    return f'{r[0] - t0:9.4f} {r[1]:10} {r[3]:6} {NAMES.get(r[2], r[2])} {r[4] or ""}'


rows = [r for r in rows if o.a <= r[0] - t0 <= o.to]
if o.all:
    print('\n'.join(map(line, rows)))
else:
    n = [i for i, r in enumerate(rows) if r[2] == 5030]
    for i, j in zip(n, n[1:]):
        gap = (rows[j][0] - rows[i][0]) * 1000
        if gap > 50 and rows[i][1] == rows[j][1]:
            print(f'\n{gap:.0f} ms without a picture of the page')
            seen = [line(r) for r in rows[i : j + 1] if r[2] in NAMES]
            print('\n'.join(seen[:30] + (['   ...'] if len(seen) > 45 else []) + seen[30:][-15:]))
