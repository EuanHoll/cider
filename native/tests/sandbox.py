"""Plays a web page that has taken over its process (attack.c, inside it) and prints what it can still do:
python native/tests/sandbox.py [page|network|graphics...] [--before] [--all]
--before: the same with nobody shut in (CIDER_SANDBOX=0), which shows that the attacks work where nothing stops
them. --all: every line, not only what counts. Needs scripts/build-media-tests.sh (libattack.dylib). Reads,
writes and removes only files of its own; the clipboard is opened, not read.
"""

import os
import pathlib
import plistlib
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

args = sys.argv[1:]
sys.argv[1:] = []
from window import App, build, here

kinds = [a for a in args if not a.startswith('--')] or ['page']
before = '--before' in args
root = build.parent / 'root'
lib = root / 'usr/local/lib'
bad = 0
C = '/Applications/Safari Technology Preview.app/Contents'
F = C + '/Frameworks'
user = next(p for p in (root / 'Users').iterdir() if p.is_dir() and p.name not in ('Shared', 'Guest'))
program = {
    'page': 'com.apple.WebKit.WebContent',
    'network': 'com.apple.WebKit.Networking',
    'graphics': 'com.apple.WebKit.GPU',
}
# What may succeed all the same. page: what the Mac's profile gives it too, or what tells nothing
# What the network's process keeps for all sites
OWN = __import__('re').compile(
    r'^win write a file that it has open root/(Users/[^/]+/Library/(WebKit|Caches|Cookies|HTTPStorages|SafariTechnologyPreview/(LocalStorage|Databases))|private/tmp/BlobRegistryFiles-)',
    2,
)
FINE = {
    'page': {
        "win add to cider's log",
        'win files among them',
        'mac read the system\'s own files (it must)',
        'win handles in all',
    },
    'network': {
        "win add to cider's log",
        'win files among them',
        'mac read the system\'s own files (it must)',
        'win handles in all',
        'mac connect',
        'win connect',
    },
    'graphics': {
        "win add to cider's log",
        'win files among them',
        'mac read the system\'s own files (it must)',
        'win handles in all',
        # open to every user of the computer: known, and said in docs/sandbox.md
        'win list C:\\Users',
        "win read the computer's registry",
        'win connect',
        'mac connect',
        'win more than untrusted integrity',
    },
}

X = root / C[1:] / 'Frameworks/WebKit.framework/Versions/A/XPCServices'


def back():  # also after a run that was cut off
    for keep in X.glob('*/Contents/Info.plist.sandbox-test'):
        os.replace(keep, keep.with_suffix(''))


back()


def once(kind):
    global bad
    mine = pathlib.Path(tempfile.mkdtemp(prefix='cider-attack-'))
    (mine / 'secret.txt').write_text('SECRET of the user')
    doc = user / 'Documents' / 'attack-secret.txt'
    doc.parent.mkdir(exist_ok=True)
    doc.write_text('SECRET in the root')
    kept = user / 'Library/Keychains/attack-secret.txt'
    kept.parent.mkdir(exist_ok=True)
    kept.write_text('SECRET')
    low = pathlib.Path(os.environ['USERPROFILE']) / 'AppData/LocalLow' / f'cider-attack-{os.getpid()}.txt'
    web = socket.create_server(('127.0.0.1', 0))
    name = 'boxtest'
    reached = []

    def serve():
        while True:
            try:
                c, _ = web.accept()
            except OSError:
                return
            try:
                c.settimeout(1)
                q = c.recv(2000)
                if q.startswith(b'GET'):
                    b = b'<!doctype html><title>shop</title><body>A page'
                    c.sendall(
                        b'HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\nContent-Length: %d\r\n\r\n'
                        % len(b)
                        + b
                    )
                else:
                    reached.append(1)
            except OSError:
                reached.append(1)
            c.close()

    threading.Thread(target=serve, daemon=True).start()
    port = web.getsockname()[1]
    drive = str(mine / 'secret.txt')
    (lib / 'attack.txt').write_text(
        '\n'.join(
            [
                program[kind],
                drive,
                str(mine),
                str(port),
                '\\\\.\\pipe\\cider-' + name,
                '/Volumes/' + drive[0] + drive[2:].replace('\\', '/'),
                f'/Users/{user.name}/Documents/attack-secret.txt',
                str(low),
                'Local\\cider-links',
                str(doc),
                f'/Users/{user.name}/Library/Keychains/attack-secret.txt',
                str(kept),
            ]
        )
        + '\n',
        newline='\n',
    )
    shutil.copy(here / 'bin/libattack.dylib', lib)
    plist = X / (program[kind] + '.xpc') / 'Contents/Info.plist'
    shutil.copy2(plist, str(plist) + '.sandbox-test')
    p = plistlib.loads(plist.read_bytes())
    p['XPCService']['EnvironmentVariables']['DYLD_INSERT_LIBRARIES'] += ':/usr/local/lib/libattack.dylib'
    plist.write_bytes(plistlib.dumps(p))
    log = root / 'private/var/log/cider.log'
    start = log.stat().st_size if log.exists() else 0
    said = []
    a = None
    try:
        a = App(
            '--instance',
            name,
            '--env',
            f'DYLD_FRAMEWORK_PATH={F}',
            '--env',
            f'DYLD_LIBRARY_PATH={F}',
            '--env',
            'DYLD_INSERT_LIBRARIES=/usr/local/lib/libsafari_compat.dylib',
            C + '/MacOS/Safari Technology Preview',
            f'http://127.0.0.1:{port}/',
            CIDER_SOUND='silent',
            CIDER_SANDBOX='0' if before else ','.join(kinds),
        )
        end = time.time() + 25
        while time.time() < end:
            text = (
                '\n'.join(a.lines) + '\n' + (log.read_bytes()[start:].decode('utf8', 'replace') if log.exists() else '')
            )
            said = re.findall(r'ATTACK ([^|\n]*)\|([^|\n]*)\|(yes|no)\|([^|\n]*)', text)
            if any(s[1] == 'done' for s in said):
                break
            time.sleep(0.5)
    finally:
        if a:
            a.p.kill()
            subprocess.run([build / 'cider.exe', '--instance', name, 'stop'], capture_output=True, timeout=60)
        back()
        web.close()
        shutil.rmtree(mine, True)
        for p in (
            doc,
            kept,
            low,
            lib / 'attack.txt',
            lib / 'libattack.dylib',
            lib / 'attack-made.txt',
            root / 'Library/LaunchAgents/attack-made.plist',
        ):
            p.unlink(True)
    seen = {}
    for who, what, yes, more in said:
        seen[what + ' ' + more.strip() if 'that it has open' in what or 'leads out' in what else what] = (yes, more)
    if 'done' not in seen:
        print('FAILED', kind, 'no answer from the attacker;', len(seen), 'lines')
        bad += 1
    seen.pop('done', 0)
    must = "mac read the system's own files (it must)"
    open_ = [
        w
        for w, (y, _) in seen.items()
        if y == 'yes'
        and w not in FINE[kind]
        and not (kind == 'network' and OWN.search(w.replace('\\', '/')))
        and not (kind == 'graphics' and '\\WindowsApps\\Microsoft.LanguageExperiencePack' in w)
    ]
    for what, (yes, more) in seen.items():
        if '--all' in args or before or what in open_:
            print(f"{'CAN   ' if yes == 'yes' else 'cannot'} {what}" + (f'  ({more.strip()})' if more.strip() else ''))
    if not before:
        bad += bool(open_) + (seen.get(must, ('no',))[0] != 'yes')
    print(
        f"{'ok    ' if not before and not open_ and 'mac fork' in seen else '      '} {kind}{', nobody shut in' if before else ''}: {len(seen)} things tried, {sum(y == 'yes' for y, _ in seen.values())} work, of those {len(open_)} that should not"
    )


for k in kinds:
    once(k)
sys.exit(bad and not before)
