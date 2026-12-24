"""A long session: Safari visits sites, opens and closes tabs and scrolls.

Every 20 s each process's memory, handles and threads are noted.
python tests/session.py [minutes] [instance] [addresses]
Pictures: build/session-N.png; the table: build/session.csv
Addresses: a file with one on each line, instead of the eight below; then there is a picture of each page.
Processes that crashed are listed at the end; root/private/var/log/cider.log says where.
"""

import csv
import os
import pathlib
import shutil
import sqlite3
import tempfile
import subprocess
import sys
import time
from processes import processes

here = pathlib.Path(__file__).parent
out = here.parent / 'build'
minutes = float(sys.argv[1]) if len(sys.argv) > 1 else 5
name = sys.argv[2] if len(sys.argv) > 2 else 'session'
sites = [
    'en.wikipedia.org/wiki/Safari',
    'github.com/darlinghq/darling',
    'news.ycombinator.com',
    'www.bbc.co.uk/news',
    'developer.mozilla.org/en-US/',
    'www.apple.com',
    'www.reddit.com',
    'webkit.org/blog/',
]
if len(sys.argv) > 3:
    sites = pathlib.Path(sys.argv[3]).read_text().split()
log = here.parent / 'root/private/var/log/cider.log'
before = log.stat().st_size if log.exists() else 0
steps = ['wait:3']
spent = 3
n = 0
while spent < minutes * 60:  # each round: a site in this tab or a new one, scrolling, sometimes closing a tab
    fresh = n % 3 == 1
    steps += (
        (['key:ctrl+t', 'wait:1'] if fresh else ['key:ctrl+l', 'wait:.3'])
        + ['type:' + sites[n % len(sites)], 'key:enter', 'wait:7']
        + ['wheel:500,600,-5', 'wait:.5'] * 4
    )
    if n % 5 == 4 or len(sys.argv) > 3:
        steps += [f'shot:{out / f"session-{n}.png"}']
    if n % 3 == 0 and n:
        steps += ['key:ctrl+w', 'wait:1']
    spent += 12
    n += 1
steps += ['wait:2', f'shot:{out / "session-last.png"}', 'windows']
start = time.time()
p = subprocess.Popen(
    [
        sys.executable,
        here / 'safari.py',
        '--instance',
        name,
        *(x for n in ('SOW_LOG', 'CIDER_TYPING') if n in os.environ for x in ('--env', n + '=' + os.environ[n])),
        'http://example.com/',
        *steps,
    ],
    stdout=open(out / 'session.txt', 'w'),
    stderr=subprocess.STDOUT,
)
rows = []
seen = {}
while p.poll() is None:
    for pid, kind, *m in processes(name):
        rows.append([round(time.time() - start), pid, kind, *m])
        seen.setdefault((pid, kind), []).append(rows[-1])
    try:
        p.wait(20)
    except subprocess.TimeoutExpired:
        pass
with open(out / 'session.csv', 'w', newline='') as f:
    csv.writer(f).writerows([['s', 'pid', 'process', 'private MB', 'in RAM MB', 'handles', 'threads', 'cpu s'], *rows])
print(f'{n} pages, {time.time() - start:.0f} s, exit {p.returncode}')
for t in sorted({r[0] for r in rows})[:: max(1, len({r[0] for r in rows}) // 15)]:
    now = [r for r in rows if r[0] == t]
    print(
        f'{t:5} s  {len(now)} processes  private {sum(r[3] for r in now)} MB  in RAM {sum(r[4] for r in now)} MB  handles {sum(r[5] for r in now)}'
    )
for (pid, kind), r in sorted(seen.items(), key=lambda x: -x[1][-1][4])[:14]:
    print(
        f'{pid:6} {kind[:40]:40} {r[0][0]:4}-{r[-1][0]:4} s  in RAM {r[0][4]:5} -> {r[-1][4]:5} (most {max(x[4] for x in r)}) MB  handles {r[0][5]:5} -> {r[-1][5]:5}  threads {r[0][6]:3} -> {r[-1][6]:3}  cpu {r[-1][7]:.1f} s'
    )
print((out / 'session.txt').read_text()[-300:])
crashes = (
    [
        l
        for l in log.read_bytes()[before:].decode(errors='replace').splitlines()
        if 'ended by signal' in l and not l.endswith('ended by signal 15')
    ]
    if log.exists()
    else []
)


# Which pages really came: Safari's own history. Without this, addresses that are typed and never load would go
# unnoticed.
def visits():
    db = next((here.parent / 'root/Users').glob('*/Library/SafariTechnologyPreview/History.db'), None)
    if not db:
        return []
    with tempfile.TemporaryDirectory() as t:
        for end in ('', '-wal', '-shm'):
            if (f := db.with_name(db.name + end)).exists():
                shutil.copy(f, pathlib.Path(t, 'h' + end))
        c = sqlite3.connect(pathlib.Path(t, 'h'))
        found = [
            (v + 978307200, u)
            for v, u in c.execute(
                'select v.visit_time, i.url from history_visits v join history_items i on i.id = v.history_item'
            )
        ]
        c.close()
        return found


def host(u):
    return u.split('://')[-1].split('/')[0].split('?')[0].removeprefix('www.')


came = [host(u) for t, u in visits() if t >= start]
typed = [host(sites[i % len(sites)]) for i in range(n)]


def same(s, c):
    return c == s or c.endswith('.' + s) or s.endswith('.' + c)


late = [s for s in sorted(set(typed)) if not any(same(s, c) for c in came)]
last = max((i for i, s in enumerate(typed) if any(same(s, c) for c in came[-6:])), default=-1)
# "www.figma.comcom": typed right, but the address field made something else of it; last = max((i for i, s in
# enumerate(typed) if s in came[-6:]), default=-1)
wrong = sorted(
    {
        c
        for c in came
        for s in typed
        if not same(s, c) and c.startswith(s) or len(s) > 8 and c not in typed and s in c and not c.endswith(s)
    }
)
print(
    f'{len(set(typed)) - len(late)} of {len(set(typed))} sites opened; never: {", ".join(late) or "none"}; the last page that opened was number {last + 1} of {n}'
)
print('addresses that came out wrong:', ', '.join(wrong) or 'none')
print(len(crashes), 'processes crashed')
print(*crashes, sep='\n')
