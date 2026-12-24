"""Runs the test programs in tests/bin with build/cider.exe, a few at a time.
python tests/run.py [times] [names...]
"""

import subprocess
import sys
import pathlib
import time
import threading
import http.server
from concurrent.futures import ThreadPoolExecutor

here = pathlib.Path(__file__).resolve().parent
exe = here.parent / 'build' / 'cider.exe'
args = sys.argv[1:]
times = int(args.pop(0)) if args and args[0].isdigit() else 1
expected = {'raw': 41, 'hello': 7}
app = '/Applications/Safari Technology Preview.app/Contents/Frameworks'
jsc = app + '/JavaScriptCore.framework/Versions/A/Helpers/jsc'
# From scripts/get-safari.sh
dyld = ['--env', 'DYLD_FRAMEWORK_PATH=' + app, '--env', 'DYLD_LIBRARY_PATH=' + app]
have_app = (here.parent / ('root' + jsc)).exists()


class Page(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        b = b'<!doctype html><title>native</title><h1>Hello</h1><script>document.title += " " + (6 * 7)</script>'
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Content-Length', str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def log_message(self, *a):
        pass


web = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Page)
threading.Thread(target=web.serve_forever, daemon=True).start()
# webkit runs in an instance (launchd and Safari's helper processes) and loads a page from a web server in this script
commands = {
    'clips': [exe, '--env', 'DYLD_INSERT_LIBRARIES=/usr/local/lib/libsafari_compat.dylib', here / 'bin' / 'clips'],
    'jsc': [exe, '--folder', here, *dyld, jsc, '--useDollarVM=1', '/Volumes/win/jsc.js'],
    'webkit': [
        exe,
        '--instance',
        'test',
        *dyld,
        '--env',
        'DYLD_INSERT_LIBRARIES=/usr/local/lib/libsafari_compat.dylib',
        here / 'bin' / 'webkit',
        f'http://127.0.0.1:{web.server_port}/',
        "document.title == 'native 42' && document.querySelector('h1').offsetHeight > 20 ? 'as expected' : 'wrong: ' + document.title",
    ],
}
wanted = {'webkit': 'page: as expected'}


def run(t):
    start = time.time()
    try:
        r = subprocess.run(
            commands.get(t, [exe, here / 'bin' / t]), capture_output=True, timeout=40, stdin=subprocess.DEVNULL
        )
        text = r.stdout + r.stderr + b'\nexit %d' % r.returncode
        ok = r.returncode == expected.get(t, 0) and wanted.get(t, '').encode() in text
    except subprocess.TimeoutExpired as e:
        ok = False
        text = (e.stdout or b'') + (e.stderr or b'') + b'\ntimed out'
    return ok, text.decode('utf8', 'replace'), time.time() - start


names = args or (
    sorted(p.name for p in (here / 'bin').iterdir() if p.suffix != '.dylib' and (have_app or p.name != 'webkit'))
    + ['jsc'] * have_app
)
failed = 0
with ThreadPoolExecutor(6) as pool:
    # webkit last and alone: an instance that starts empties /private/tmp, where the others have files and sockets
    for group in [t for t in names if t != 'webkit'], [t for t in names if t == 'webkit']:
        jobs = {t: [pool.submit(run, t) for _ in range(times)] for t in group}
        for t, runs in jobs.items():
            r = [x.result() for x in runs]
            bad = [x for x in r if not x[0]]
            failed += len(bad)
            if bad:
                print(bad[0][1][-3000:])
            print(
                f'{t}: {times - len(bad)}/{times} passed, {sum(x[2] for x in r) / times * 1000:.0f} ms each', flush=True
            )
if 'webkit' in names:
    subprocess.run([exe, '--instance', 'test', 'stop'], timeout=20, stderr=subprocess.DEVNULL)
sys.exit(failed != 0)
