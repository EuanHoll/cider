"""Drives build/appkit/window (appkit/test.m) with messages posted to its own window and checks what it says.
The window opens behind the others and never takes the focus.
python tests/window.py [folder for the pictures]
"""

import atexit
import ctypes
import os
import pathlib
import re
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zlib
from concurrent.futures import ThreadPoolExecutor
from ctypes import wintypes as w

here = pathlib.Path(__file__).resolve().parent
build = here.parent / 'build'
out = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else tempfile.gettempdir() + '/cider-window')
out.mkdir(parents=True, exist_ok=True)
user, gdi = ctypes.windll.user32, ctypes.windll.gdi32
user.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))
for f, r, a in (
    (user.SendMessageW, ctypes.c_ssize_t, [w.HWND, w.UINT, ctypes.c_size_t, ctypes.c_ssize_t]),
    (user.PostMessageW, w.BOOL, [w.HWND, w.UINT, ctypes.c_size_t, ctypes.c_ssize_t]),
    (user.GetDC, w.HDC, [w.HWND]),
    (user.GetWindow, w.HWND, [w.HWND, w.UINT]),
    (user.PrintWindow, w.BOOL, [w.HWND, w.HDC, w.UINT]),
    (gdi.CreateCompatibleDC, w.HDC, [w.HDC]),
    (gdi.CreateDIBSection, w.HBITMAP, [w.HDC, ctypes.c_void_p, w.UINT, ctypes.c_void_p, w.HANDLE, w.DWORD]),
    (gdi.SelectObject, w.HANDLE, [w.HDC, w.HANDLE]),
    (gdi.DeleteDC, w.BOOL, [w.HDC]),
    (gdi.DeleteObject, w.BOOL, [w.HANDLE]),
):
    f.restype, f.argtypes = r, a


class App:
    program = 'cider.exe'  # passkeys.py has another

    def __init__(self, *command, **env):
        self.lines = []
        self.p = subprocess.Popen(
            [build / self.program, *command],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            encoding='utf8',
            errors='replace',
            env={**os.environ, 'CIDER_BACKGROUND': '1', **env},
        )
        threading.Thread(target=lambda: [self.lines.append(l.rstrip()) for l in self.p.stdout], daemon=True).start()
        self.timer = threading.Timer(55, self.p.kill)
        self.timer.daemon = True
        self.timer.start()
        atexit.register(self.p.kill)

    def wait(self, pattern, start=0, seconds=5):  # the first line from `start` that matches
        end = time.time() + seconds
        while True:
            for l in self.lines[start:]:
                if m := re.search(pattern, l):
                    return m
            if time.time() > end:
                return None
            time.sleep(0.01)

    def windows(self):  # the visible ones, front to back
        found = []

        def each(h, _):
            pid, name = w.DWORD(), ctypes.create_unicode_buffer(64)
            user.GetWindowThreadProcessId(h, ctypes.byref(pid))
            user.GetClassNameW(h, name, 64)
            if pid.value == self.p.pid and name.value == 'cider' and user.IsWindowVisible(h):
                found.append(h)
            return True

        user.EnumWindows(ctypes.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)(each), 0)
        return found


def client(h):  # left, top, width, height in pixels
    r, p = w.RECT(), w.POINT()
    user.GetClientRect(h, ctypes.byref(r))
    user.ClientToScreen(h, ctypes.byref(p))
    return p.x, p.y, r.right, r.bottom


def outer(h):
    r = w.RECT()
    user.GetWindowRect(h, ctypes.byref(r))
    return r.left, r.top, r.right, r.bottom


def capture(h, name):  # the whole window, as Windows composes it, as rows of BGRA and as a PNG
    l, t, r, b = outer(h)
    W, H = r - l, b - t
    dc = gdi.CreateCompatibleDC(None)
    bits = ctypes.c_void_p()
    head = struct.pack('<IiiHHIIiiII', 40, W, -H, 1, 32, 0, 0, 0, 0, 0, 0)
    bitmap = gdi.CreateDIBSection(dc, head, 0, ctypes.byref(bits), None, 0)
    gdi.SelectObject(dc, bitmap)
    user.PrintWindow(h, dc, 2)
    gdi.GdiFlush()
    data = ctypes.string_at(bits, W * H * 4)
    gdi.DeleteDC(dc)
    gdi.DeleteObject(bitmap)
    rgb = bytearray(W * H * 3)
    rgb[0::3], rgb[1::3], rgb[2::3] = data[2::4], data[1::4], data[0::4]

    def chunk(k, d):
        return struct.pack('>I', len(d)) + k + d + struct.pack('>I', zlib.crc32(k + d))

    (out / name).write_bytes(
        b'\x89PNG\r\n\x1a\n'
        + chunk(b'IHDR', struct.pack('>IIBBBBB', W, H, 8, 2, 0, 0, 0))
        + chunk(b'IDAT', zlib.compress(b''.join(b'\0' + rgb[y * W * 3 : (y + 1) * W * 3] for y in range(H)), 6))
        + chunk(b'IEND', b'')
    )
    # A pixel of the client area
    cx, cy, _, _ = client(h)
    return lambda x, y: tuple(data[((y + cy - t) * W + x + cx - l) * 4 + i] for i in (2, 1, 0))


def at(x, y):
    return (y & 0xFFFF) << 16 | x & 0xFFFF


checks = []


def check(name, ok, more=''):
    checks.append(bool(ok))
    print(
        ('ok    ' if ok else 'FAILED ') + name, '' if ok else more[-8:] if isinstance(more, list) else more, flush=True
    )


def scene(name, test, **env):  # one more program, with another window (see test.m)
    a = App(build / 'appkit' / 'window', name, **env)
    ready = a.wait('^scene$', seconds=25)
    end = time.time() + 5
    while ready and not a.windows() and time.time() < end:
        time.sleep(0.05)
    time.sleep(1)
    h = a.windows()
    check(name + ': starts', ready and h, a.lines)
    if h:
        test(a, h, lambda x, y, i=0: user.SendMessageW(h[i], 0x84, 0, at(client(h[i])[0] + x, client(h[i])[1] + y)))
    a.p.kill()


def click_in(h, x, y):
    for m, b in (0x201, 1), (0x202, 0):
        user.PostMessageW(h, m, b, at(x, y))


def hidden(a, h, hit):  # like Safari: the content reaches the top, only the buttons remain
    def now():
        return (hit(240, 14), hit(55, 11), hit(100, 1))

    end = time.time() + 5
    while now() != (1, 9, 12) and time.time() < end:
        time.sleep(0.1)
    capture(h[0], '7 hidden title bar.png')
    check('hidden: no title bar for Windows, but its zoom button and edge', now() == (1, 9, 12), now())
    end = time.time() + 5
    while not (strip := user.GetWindow(h[0], 5)) and time.time() < end:
        time.sleep(0.05)
    if not strip:
        return check('hidden: has a menu bar', False)

    # The bottom of the Mac's menu bar, from the window's top
    def shown():
        return outer(strip)[3] - client(h[0])[1]

    high = outer(strip)[3] - outer(strip)[1]
    before = shown()
    user.PostMessageW(h[0], 0x200, 0, at(100, 1))
    time.sleep(1)
    check('hidden: the top edge beside the handle brings no menu bar', shown() == 0, shown())
    user.PostMessageW(h[0], 0x200, 0, at(240, 1))
    time.sleep(1)
    out_ = shown()
    capture(h[0], '7 menu bar.png')
    user.PostMessageW(h[0], 0x200, 0, at(240, 200))
    time.sleep(1.5)
    check(
        'hidden: the menu bar comes when the pointer rests on the handle, and goes',
        (before, out_, shown()) == (0, high, 0),
        (before, out_, shown()),
    )


def full(a, h, hit):
    check(
        'full: covers the monitor',
        client(h[0]) == (0, 0, user.GetSystemMetrics(0), user.GetSystemMetrics(1)),
        client(h[0]),
    )
    n = len(a.lines)
    for m in (0x100, 0x11, 0x1D0001), (0x100, 0x46, 0x210001), (0x101, 0x46, 0xC0210001), (0x101, 0x11, 0xC01D0001):
        user.PostMessageW(h[0], *m)
    check(
        'full: Ctrl+F, its menu item, leaves it again',
        a.wait(r'^notfull frame \{\{120, 200\}, \{480, 350\}', n),
        a.lines[n:],
    )


def alert(a, h, hit):
    end = time.time() + 5
    while len(h) < 2 and time.time() < end:
        time.sleep(0.05)
        h = a.windows()
    sheet = [x for x in h if client(x)[3] < 200][0]
    own = [x for x in h if x != sheet][0]
    capture(sheet, '8 sheet.png')
    check('alert: hangs below the title bar', client(sheet)[1] == client(own)[1] + 50, (client(sheet), client(own)))
    n = len(a.lines)
    click_in(sheet, 360, 106)
    check('alert: its button', a.wait('^answer 1000', n), a.lines[n:])


def layer(a, h, hit):
    color = capture(h[0], '11 layer.png')(445, client(h[0])[3] - 125)
    check('layer: OpenGL draws it', color[1] > 150 and max(color[0], color[2]) < 130, color)


def clip(a, h, hit):
    check('clip: the pasteboard', a.wait(r"^has 'from the Mac: é\|line 2'"), a.lines)


def live(a, h, hit):  # what Windows sends while the user drags an edge
    n = len(a.lines)
    l, t, r, b = outer(h[0])
    user.PostMessageW(h[0], 0x231, 0, 0)
    user.SendMessageW(h[0], 0x214, 2, ctypes.addressof(w.RECT(l, t, r, b)))
    times = []
    for i in range(1, 21):
        start = time.time()
        user.SetWindowPos(h[0], None, l, t, r - l + 6 * i, b - t + 3 * i, 0x14)
        times.append(time.time() - start)
    # The edge is still held; a busy PC needs some time for the last picture
    w_, h_ = client(h[0])[2:]
    end = time.time() + 0.4
    while True:
        time.sleep(0.03)
        pixel = capture(h[0], '9 while resizing.png')
        same = pixel(w_ - 5, 14)[0] > 200 and pixel(w_ - 30, h_ - 28) == (255, 255, 255)
        if same or time.time() > end:
            break
    check('live: the picture keeps up', same, (pixel(w_ - 5, 14), pixel(w_ - 30, h_ - 28)))
    user.PostMessageW(h[0], 0x232, 0, 0)
    check('live: begins and ends', a.wait('^liveresize 1', n) and a.wait('^liveresize 0', n), a.lines[n:])
    print(f'      {sum(times) / len(times) * 1000:.0f} ms for a step on average, {max(times) * 1000:.0f} at most')


def scaled(a, h, hit):
    capture(h[0], '10 at 150 percent.png')
    check(
        '150%: points stay, pixels grow',
        client(h[0])[2:] == (720, 525) and any('scale 1.50' in l for l in a.lines),
        client(h[0]),
    )


if __name__ == '__main__':
    with ThreadPoolExecutor(4) as pool:  # list(): shows a scene's exception
        list(
            pool.map(
                lambda j: scene(*j[:2], **j[2]),
                [(f.__name__, f, {}) for f in (hidden, full, alert, layer, clip, live)]
                + [('150', scaled, {'CIDER_SCALE': '1.5'})],
            )
        )
    a = App(build / 'appkit' / 'window')
    check('it starts', a.wait('^ready', seconds=20), a.lines)
    end = time.time() + 5
    while not a.windows() and time.time() < end:
        time.sleep(0.05)
    time.sleep(0.5)
    h = a.windows()[0]
    dpi = user.GetDpiForWindow(h) / 96

    def px(v):
        return round(v * dpi)

    x0, y0, W, H = client(h)

    def post(m, wp=0, lp=0):
        return user.PostMessageW(h, m, wp, lp)

    def expect(name, pattern, *messages, seconds=5):  # posts the messages; the program has to say the pattern
        n = len(a.lines)
        for m in messages:
            post(*m)
        m = a.wait(pattern, n, seconds)
        check(name, m, a.lines[n:])
        return m

    # WM_NCHITTEST; from the client area's top left
    def hit(x, y):
        return user.SendMessageW(h, 0x84, 0, at(client(h)[0] + px(x), client(h)[1] + px(y)))

    check(
        'no Windows title bar: the client area starts at the top',
        outer(h)[1] == y0 and (W, H) == (px(480), px(350)),
        (outer(h), client(h)),
    )
    pixel = capture(h, '1 start.png')
    r, g, b = pixel(px(15), px(14))
    check('the close button is red', r > 200 and g < 130 and b < 130, (r, g, b))
    check(
        'the circle is orange',
        pixel(px(200), px(190))[0] > 200 and pixel(px(200), px(190))[2] < 90,
        pixel(px(200), px(190)),
    )
    check(
        'hit tests: zoom button, title bar, button, content, top and side edges',
        (hit(55, 14), hit(240, 14), hit(15, 14), hit(240, 150), hit(240, 1), hit(-4, 100), hit(484, 354))
        == (9, 2, 1, 1, 12, 10, 17),
        (hit(55, 14), hit(240, 14), hit(15, 14), hit(240, 150), hit(240, 1), hit(-4, 100), hit(484, 354)),
    )

    def p(x, y):
        return at(px(x), px(y))

    def click(x, y, down=513):
        return ((down, 1, p(x, y)), (down + 1, 0, p(x, y)))

    expect('a click', r'^down 300 190 button 0 clicks 1', (0x200, 0, p(300, 100)), *click(300, 100))
    check('and its release', a.wait(r'^up 300 190'))
    expect('a drag', r'^drag 320 180', (0x201, 1, p(300, 100)), (0x200, 1, p(320, 110)), (0x202, 0, p(320, 110)))
    expect('mouse moves', r'^move 100 200', (0x200, 0, p(100, 90)))
    expect('the right button', r'^right 200 150 button 1', *click(200, 140, 0x204))
    expect('the wheel', r'^wheel 0.0 3', (0x20A, 120 << 16, at(x0 + px(200), y0 + px(100))))
    expect('a key', r"^key 0 'a' plain 'a' flags 0 ", (0x100, 0x41, 0x1E0001), (0x101, 0x41, 0xC01E0001))
    expect(
        'Shift',
        r"^key 0 'A' .*flags 2 ",
        (0x100, 0x10, 0x2A0001),
        (0x100, 0x41, 0x1E0001),
        (0x101, 0x41, 0xC01E0001),
        (0x101, 0x10, 0xC02A0001),
    )
    expect('an arrow key', r"^key 123 .*flags a0", (0x100, 0x25, 0x14B0001), (0x101, 0x25, 0xC14B0001))
    expect(
        'Ctrl+1 is Command-1, a menu item',
        r"^menu 'First Item'",
        (0x100, 0x11, 0x1D0001),
        (0x100, 0x31, 0x020001),
        (0x101, 0x31, 0xC0020001),
        (0x101, 0x11, 0xC01D0001),
    )
    expect('the push button', r'^button 1 ', (0x200, 0, p(60, 318)), *click(60, 318))
    time.sleep(0.3)
    capture(h, '2 pushed.png')
    expect(
        'typing in the text field',
        r"^button 2 field 'hi",
        *click(400, 320),
        (0x100, 0x11, 0x1D0001),
        (0x100, 0x41, 0x1E0001),
        (0x101, 0x41, 0xC01E0001),
        (0x101, 0x11, 0xC01D0001),
        (0x100, 0x48, 0x230001),
        (0x101, 0x48, 0xC0230001),
        (0x100, 0x49, 0x170001),
        (0x101, 0x49, 0xC0170001),
        *click(60, 318),
    )

    post(0x200, 0, p(16, 14))
    time.sleep(0.4)
    capture(h, '3 buttons under the pointer.png')
    n = len(a.lines)
    # Opens the menu
    for m in click(40, 40):
        post(*m)
    time.sleep(0.8)
    menus = [x for x in a.windows() if x != h]
    check('the menu opens in a window of its own', len(menus) == 1, menus)
    if menus:
        capture(menus[0], '4 menu.png')
        mw, mh = client(menus[0])[2:]
        for m in (0x200, 0), (0x201, 1), (0x202, 0):
            user.PostMessageW(menus[0], *m, at(mw // 2, px(14)))
        check('and its item works', a.wait("^menu 'First Item'", n), a.lines[n:])
        time.sleep(0.3)
        check('and it closes', len(a.windows()) == 1)

    def SW(x, y, w_, h_):
        return user.SetWindowPos(h, None, x, y, w_, h_, 0x14)

    n = len(a.lines)
    l, t, r, b = outer(h)
    SW(l, t, r - l + px(120), b - t + px(60))
    check('resizing', a.wait(r'^resize frame .*\{600, 410\}', n), a.lines[n:])
    time.sleep(0.4)
    capture(h, '5 larger.png')
    check('the title bar follows', hit(590, 14) == 2 and hit(55, 14) == 9)
    n = len(a.lines)
    SW(l + px(40), t - px(30), r - l + px(120), b - t + px(60))
    check('moving', a.wait(r'^moved frame \{\{160, 170\}', n), a.lines[n:])
    expect('minimising with its button', '^mini 1', *click(35, 14))
    check('it is minimised', user.IsIconic(h))
    n = len(a.lines)
    user.ShowWindow(h, 4)
    check('and back', a.wait('^demini 0', n), a.lines[n:])
    before = client(h)
    n = len(a.lines)
    post(0xA1, 9, at(x0 + px(55 + 40), y0 + px(14 - 30)))
    post(0xA2, 9, at(x0 + px(55 + 40), y0 + px(14 - 30)))
    m = a.wait('^resize', n)
    check('the zoom button maximises', m and user.IsZoomed(h), a.lines[n:])
    time.sleep(0.5)
    capture(h, '6 zoomed.png')
    n = len(a.lines)
    c = client(h)
    post(0xA1, 9, at(c[0] + px(55), c[1] + px(14)))
    post(0xA2, 9, at(c[0] + px(55), c[1] + px(14)))
    a.wait('^resize', n)
    time.sleep(0.3)
    check('and restores', not user.IsZoomed(h) and client(h) == before, (client(h), before))
    pid = w.DWORD()
    user.GetWindowThreadProcessId(user.GetForegroundWindow(), ctypes.byref(pid))
    check('it did not take the focus', pid.value != a.p.pid)
    expect('closing with its button', '^close', *click(15, 14))
    check('the program ends', a.wait('^end', 0, 5))
    try:
        code = a.p.wait(5)
    except subprocess.TimeoutExpired:
        code = 'none'
        a.p.kill()
    check('with exit code 0', code == 0, code)
    print(f'{sum(checks)} of {len(checks)} passed; pictures in {out}')
    sys.exit(not all(checks))
