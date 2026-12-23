"""The setup program itself, driven with messages to its own window: `python tests/setup.py all <image> [reference]` runs it all, and
python tests/setup_window.py install|safari|remove <image> only makes, starts or removes the test installation (build/test/setup/Cider)."""
import ctypes, http.server, os, pathlib, shutil, subprocess, sys, threading, time, winreg
from ctypes import wintypes as w
here = pathlib.Path(__file__).resolve().parent; build = here.parent / 'build'; base = build / 'test' / 'setup'; pictures = build / 'test' / 'pictures'
argv, sys.argv = sys.argv, [sys.argv[0], str(pictures)]
import trees, window as win
sys.argv = argv; user, k32 = win.user, ctypes.windll.kernel32; EXE, TERMS = 'Cider Setup.exe', 'comes with these terms'; KEY = r'Software\Cider setup test'
LINK, CHOOSE, GO, CANCEL, AGAIN, START, CLOSE, REMOVE, KEEP, BAR, STEP, LICENCE = range(100, 112)       # setup/setup.cpp
k32.GlobalAlloc.restype = k32.GlobalLock.restype = w.HANDLE; k32.GlobalLock.argtypes = k32.GlobalUnlock.argtypes = [w.HANDLE]; user.GetDlgItem.restype = w.HWND; user.GetDlgItem.argtypes = [w.HWND, ctypes.c_int]

ENV = {**os.environ, 'CIDER_BACKGROUND': '1', 'PATH': os.environ['SystemRoot'] + r'\System32'}      # as on a plain PC: no WSL tools, no compiler

class Setup:
    def __init__(self, exe, *options):
        self.p = subprocess.Popen([str(exe), *map(str, options), '--test', str(base)], env=ENV); self.h = None; end = time.time() + 10
        def each(h, _):
            pid, name = w.DWORD(), ctypes.create_unicode_buffer(64); user.GetWindowThreadProcessId(h, ctypes.byref(pid)); user.GetClassNameW(h, name, 64)
            if pid.value == self.p.pid and name.value == 'CiderSetup' and user.IsWindowVisible(h): self.h = h
            return True
        while not self.h and time.time() < end: user.EnumWindows(ctypes.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)(each), 0); time.sleep(.02)
    def words(self):                                    # all text in the window
        t = []
        def each(h, _): b = ctypes.create_unicode_buffer(4000); user.SendMessageW(h, 0x0d, 4000, ctypes.addressof(b)); t.append(b.value); return True
        user.EnumChildWindows(self.h, ctypes.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)(each), 0); return '\n'.join(t)
    def wait(self, *some, seconds=20):                  # until one of these texts is there
        end = time.time() + seconds
        while time.time() < end and self.p.poll() is None:
            t = self.words()
            for s in some:
                if s in t: return s
            time.sleep(.02)
    def press(self, i): user.PostMessageW(self.h, 0x111, i, 0)
    def drop(self, path):
        d = b'\x14\0\0\0' + b'\0' * 12 + b'\1\0\0\0' + (str(path) + '\0\0').encode('utf-16le'); m = k32.GlobalAlloc(0x42, len(d)); ctypes.memmove(k32.GlobalLock(m), d, len(d)); k32.GlobalUnlock(m); user.PostMessageW(self.h, 0x233, m, 0)
    def at(self): b = user.GetDlgItem(self.h, BAR); return user.SendMessageW(b, 0x408, 0, 0) if b else -1      # of 1000
    def picture(self, name): time.sleep(.15); win.capture(self.h, name + '.png')
    def end(self): user.PostMessageW(self.h, 0x10, 0, 0); return self.p.wait(30)
def left(top=base / 'Cider'): return sorted(p.name for p in top.iterdir()) if top.exists() else None
def key():
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, KEY) as k: return dict(winreg.EnumValue(k, i)[:2] for i in range(winreg.QueryInfoKey(k)[1]))
    except FileNotFoundError: return None
def links(): return sorted(p.name for d in ('Desktop', 'Start') for p in (base / d).glob('*'))
def long(p): return '\\\\?\\' + str(p)

def install(dmg, check, name='install'):                # from the first page to the last, timed
    s = Setup(build / 'dist' / EXE); s.drop(dmg); start = time.time(); check(f'{name}: Apple\'s licence is shown', s.wait(TERMS, 'did not work', seconds=60) == TERMS, s.words()); looked = time.time() - start
    if name == 'install': s.picture('5 licence')
    start = time.time(); s.press(GO); time.sleep(6 if name == 'install' else 0)
    if name == 'install': s.picture('6 installing')
    ok = s.wait('Safari is ready', 'did not work', seconds=300) == 'Safari is ready'; check(f'{name}: {looked:.1f} s to check the download, {time.time() - start:.0f} s to install', ok, s.words()); s.picture('7 ready' if ok else '7 failed'); s.end(); return ok
def remove(check, keep):
    c = base / 'Cider'; s = Setup(c / EXE, '--uninstall'); check('remove: asks first', s.wait('Remove Cider and Safari?'), s.words())
    if not keep: user.SendMessageW(user.GetDlgItem(s.h, KEEP), 0xf1, 0, 0)
    s.picture('8 remove'); s.press(REMOVE); check('remove: done', s.wait('Cider was removed', 'did not work', seconds=60) == 'Cider was removed', s.words()); s.picture('9 removed'); s.end(); end = time.time() + 15
    while (c / EXE).exists() and time.time() < end: time.sleep(.2)
    time.sleep(.5); check('remove: ' + ('only the profile stays' if keep else 'nothing stays'), left() == (['root'] if keep else None) and (not keep or left(c / 'root') == ['Users']), left()); check('remove: no shortcuts, no entry in Windows\' list', not links() and key() is None, (links(), key()))

def pages(dmg, check):                                  # what a user sees before anything is installed
    s = Setup(build / 'dist' / EXE); t = s.words(); check('first page', all(x in t for x in ('your own copy from Apple', 'Download Safari Technology Preview 259 for macOS 26', 'only on Apple hardware', 'sandbox', 'Choose the download')), t); s.picture('1 start')
    wrong = base / 'wrong.dmg'; wrong.write_bytes(b'not a disk image' * 1000); s.drop(wrong); check('a wrong file: an error', s.wait('did not work'), s.words()); s.picture('2 wrong file'); s.press(AGAIN); check('and back', s.wait('Choose the download'))
    if (other := dmg.parent.parent / 'a' / dmg.name).exists():
        s.drop(other); check('another Safari: a warning', s.wait('Another version of Safari', 'did not work', seconds=60) == 'Another version of Safari', s.words()); s.picture('3 other version'); s.press(AGAIN); s.wait('Choose the download')
    s.drop(dmg); s.wait(TERMS, seconds=60); s.press(GO); end = time.time() + 100
    while s.at() < 300 and time.time() < end: time.sleep(.05)
    there = left(); start = time.time(); s.press(CANCEL); ok = s.wait('Choose the download', seconds=60); check(f'cancel half-way: back in {time.time() - start:.1f} s, nothing is left', there and ok and left() is None and not links() and key() is None, (there, left(), links(), key()))
    s.drop(dmg); s.wait(TERMS, seconds=60); s.press(GO)
    while s.at() < 700 and time.time() < end + 100: time.sleep(.05)
    there = left(); code = s.end(); check('closing the window during it: nothing is left', there and code == 0 and left() is None, (there, code, left()))
    pid = w.DWORD(); user.GetWindowThreadProcessId(user.GetForegroundWindow(), ctypes.byref(pid)); check('it did not take the focus', pid.value != s.p.pid)

def installed(check, reference):
    c = base / 'Cider'; check('the folder', left() == sorted(['root', 'build', 'Safari.exe', 'Safari.ico', 'Licences', 'made-for.txt', 'installed.txt', EXE]), left()); check('shortcuts', links() == ['Safari.lnk'] * 2, links())
    b = (base / 'Desktop' / 'Safari.lnk').read_bytes(); check('which lead to Safari.exe, with its icon', all(str(c / n).encode('utf-16le') in b or str(c / n).encode() in b for n in ('Safari.exe', 'Safari.ico'))); k = key(); check('Windows\' list of apps', k and k['UninstallString'] == f'"{c / EXE}" --uninstall', k)
    s = Setup(c / EXE); check('started again: it says what is there', s.wait('Cider is installed'), s.words()); s.picture('10 installed')
    if reference:
        r = subprocess.run([sys.executable, str(here / 'trees.py'), str(c / 'root'), reference, 'Applications/Safari Technology Preview.app'], capture_output=True, text=True); check('Safari is the same as made by the scripts: ' + r.stdout.strip().splitlines()[-1], r.returncode == 0, r.stdout[-600:])
    return s
PAGE = b'<!doctype html><title>Cider test page</title><body style="margin:0;background:#0a7a3c;color:#fff;font:40px Helvetica;padding:60px"><h1>It works</h1><p id=a>no script</p><script>a.textContent = [3, 1, 2].sort().join(" < ") + ", " + navigator.userAgent.match(/Version.*/)[0]</script>'
def safari(check, *more):                               # starts it as Safari.exe does, but with an instance of its own, next to any other that runs
    c = base / 'Cider'; exe = str(c / 'build' / 'cider.exe'); mine = ['--instance', 'setup-test']; asked = []; app = '/Applications/Safari Technology Preview.app/Contents'; f = app + '/Frameworks'
    class Web(http.server.BaseHTTPRequestHandler):
        def do_GET(self): asked.append(self.path); self.send_response(200); self.send_header('Content-Type', 'text/html'); self.send_header('Content-Length', str(len(PAGE))); self.end_headers(); self.wfile.write(PAGE)
        def log_message(self, *a): pass
    web = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Web); threading.Thread(target=web.serve_forever, daemon=True).start(); log = open(base / 'safari.log', 'wb'); start = time.time()
    p = subprocess.Popen([exe, *mine, *more, '--env', 'DYLD_FRAMEWORK_PATH=' + f, '--env', 'DYLD_LIBRARY_PATH=' + f, '--env', 'DYLD_INSERT_LIBRARIES=/usr/local/lib/libsafari_compat.dylib', app + '/MacOS/Safari Technology Preview', f'http://127.0.0.1:{web.server_port}/'], cwd=c / 'build', env=ENV, stdin=subprocess.DEVNULL, stdout=log, stderr=log, creationflags=0x08000000)
    def windows():
        found = []
        def each(h, _):
            pid = w.DWORD(); user.GetWindowThreadProcessId(h, ctypes.byref(pid))
            if pid.value == p.pid and user.IsWindowVisible(h): found.append(h)
            return True
        user.EnumWindows(ctypes.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)(each), 0); return found
    try:
        shown = None; green = False
        while time.time() < start + 75 and p.poll() is None and not green:
            time.sleep(.5); h = windows(); shown = shown or h and time.time() - start
            if h: pixel = win.capture(max(h, key=lambda x: (lambda r: (r[2] - r[0]) * (r[3] - r[1]))(win.outer(x))), '11 safari.png'); W, H = win.client(h[0])[2:]; green = any(abs(pixel(W // 2, y)[0] - 10) < 12 and abs(pixel(W // 2, y)[1] - 122) < 12 for y in range(H // 4, max(H - 4, H // 4 + 1), 40))
        check(f'Safari starts from the installation: window after {shown or 0:.0f} s, page after {time.time() - start:.0f} s', shown and green and '/' in asked, (p.poll(), asked, (base / 'safari.log').read_text(errors='replace')[-1500:]))
    finally:
        subprocess.run([exe, *mine, 'stop'], timeout=30, creationflags=0x08000000); time.sleep(1); web.shutdown(); log.close(); p.poll() is None and p.kill()
def run(dmg, reference, check):
    dmg = dmg.resolve(); assert left() is None, f'{base} has an installation'; base.mkdir(parents=True, exist_ok=True); pages(dmg, check)
    if not install(dmg, check): return
    safari(check); open_ = installed(check, reference); s = Setup(build / 'dist' / EXE); s.drop(dmg); s.wait(TERMS, seconds=60); s.press(GO); check('a program of it is running: it says so', s.wait('still running'), s.words()); s.end(); open_.end()
    profile = base / 'Cider' / 'root' / 'Users' / 'me'; profile.mkdir(parents=True); (profile / 'Bookmarks.plist').write_text('mine'); mine = lambda: (profile / 'Bookmarks.plist').read_text() == 'mine'
    remove(check, True); check('the profile is as it was', mine()); install(dmg, check, 'again'); check('and also after a new installation', mine()); remove(check, False); shutil.rmtree(base)
if __name__ == '__main__':
    good = []; check = lambda n, ok, more='': (good.append(bool(ok)), print(('ok    ' if ok else 'FAILED ') + n, '' if ok else more, flush=True)); base.mkdir(parents=True, exist_ok=True)
    {'safari': lambda: safari(check, *sys.argv[2:]), 'install': lambda: install(pathlib.Path(sys.argv[2]).resolve(), check), 'pages': lambda: pages(pathlib.Path(sys.argv[2]).resolve(), check), 'remove': lambda: remove(check, False)}[sys.argv[1]](); sys.exit(not all(good))
