"""What sites store is kept, each site's for itself, and what is deleted is gone.
python native/tests/storage.py
localStorage, IndexedDB, the Cache API and the private file system: written, read again after visits to other
sites, changed at once after, deleted, and read after a new start.
"""

import http.server
import pathlib
import socket
import sys
import threading
import time

socket.getfqdn = lambda *a: 'x'
here = pathlib.Path(__file__).resolve().parent
sys.path[:0] = [str(here / 'media'), str(here)]
sys.argv = sys.argv[:1] + ['--instance', 'storage']
from stream import Browser

JS = '''
const db = () => new Promise((y, n) => { const q = indexedDB.open('d', 1); q.onupgradeneeded = () => q.result.createObjectStore('s'); q.onsuccess = () => y(q.result); q.onerror = () => n(q.error); });
const act = async (mode, f) => { const d = await db(); try { return await new Promise((y, n) => { const t = d.transaction('s', mode), q = f(t.objectStore('s')); t.oncomplete = () => y(q.result); t.onerror = () => n(t.error); }); } finally { d.close(); } };
const all = {
    local: [v => localStorage.setItem('k', v), () => localStorage.getItem('k'), () => localStorage.clear()],
    indexed: [v => act('readwrite', s => s.put(v, 'k')), async () => (await act('readonly', s => s.get('k'))) ?? null, () => new Promise((y, n) => { const q = indexedDB.deleteDatabase('d'); q.onsuccess = y; q.onerror = n; })],
    cache: [async v => (await caches.open('c')).put('/k', new Response(v)), async () => { const r = await caches.match('/k'); return r ? r.text() : null; }, () => caches.delete('c')],
    files: [async v => { const w = new Worker('/worker.js'); await new Promise((y, n) => { w.onmessage = e => e.data ? n(Error(e.data)) : y(); w.postMessage(v); }); w.terminate(); }, async () => { try { return await (await (await (await navigator.storage.getDirectory()).getFileHandle('k')).getFile()).text(); } catch (e) { if (e.name == 'NotFoundError') return null; throw e; } }, async () => (await navigator.storage.getDirectory()).removeEntry('k')]};
const run = async (n, v) => { const r = {}; for (const k in all) try { r[k] = await Promise.race([all[k][n](v), new Promise((y, n) => setTimeout(() => n(Error('no answer')), 6000))]) ?? null; if (n != 1) r[k] = 'ok'; } catch (e) { r[k] = String(e); } window.got = JSON.stringify(r); };'''
WORKER = '''onmessage = async e => { try { const h = await (await navigator.storage.getDirectory()).getFileHandle('k', {create: true}), a = await h.createSyncAccessHandle(), b = new TextEncoder().encode(e.data); a.truncate(0); a.write(b, {at: 0}); a.flush(); a.close(); postMessage(''); } catch (x) { postMessage(String(x)); } }'''


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        w = 'worker' in self.path
        b = (WORKER if w else '<!doctype html><title>storage</title><script>' + JS + '</script>').encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/javascript' if w else 'text/html')
        self.send_header('Content-Length', str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def log_message(self, *a):
        pass


port = 47613
servers = [http.server.ThreadingHTTPServer((f'127.0.0.{i}', port), H) for i in (1, 2, 3)]
for s in servers:
    threading.Thread(target=s.serve_forever, daemon=True).start()
good = total = 0


def check(what, ok, more=''):
    global good, total
    total += 1
    good += bool(ok)
    print('ok    ' if ok else 'FAILED', what, '' if ok else more, flush=True)


# A new window begins with about:blank
def there(b, i):
    b.until(f'return location.hostname == "127.0.0.{i}" && document.readyState == "complete"', 30)


def go(b, i):
    b.ask(f'setTimeout(() => {{ location.href = "http://127.0.0.{i}:{port}/" }}, 30); return 1')
    there(b, i)


def run(b, n, v=''):
    b.ask(f'window.got = null; run({n}, {v!r}); return 1')
    b.until('return !!window.got', 20)
    return __import__('json').loads(b.ask('return window.got'))


def same(v):
    return dict.fromkeys(('local', 'indexed', 'cache', 'files'), v)


b = Browser(f'http://127.0.0.1:{port}/')
try:
    there(b, 1)
    r = run(b, 0, 'one')
    check('a site stores something', r == same('ok'), r)
    r = run(b, 1)
    check('and has it at once', r == same('one'), r)
    go(b, 2)
    r = run(b, 1)
    check('another site does not see it', r == same(None), r)
    run(b, 0, 'two')
    go(b, 3)
    go(b, 1)
    r = run(b, 1)
    check('it is there after visits to others', r == same('one'), r)
    run(b, 0, 'a longer text than before')
    r = run(b, 1)
    check('what is changed is read as changed', r == same('a longer text than before'), r)
    r = run(b, 2)
    check('it can be deleted', r == same('ok'), r)
    r = run(b, 1)
    check('and is gone', r == same(None), r)
    go(b, 2)
    r = run(b, 1)
    check('the other site still has its own', r == same('two'), r)
    time.sleep(2)
finally:
    b.stop()
b = Browser(f'http://127.0.0.2:{port}/')
try:
    there(b, 2)
    r = run(b, 1)
    check('it is there after a new start', r == same('two'), r)
    run(b, 2)
    go(b, 1)
    r = run(b, 1)
    check('what was deleted stays so', r == same(None), r)
finally:
    b.stop()
print(f'{good} of {total} passed')
sys.exit(good != total)
