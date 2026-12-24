"""Starts Safari behind the other windows and drives it with posted messages.

The real mouse, keyboard and clipboard are not used.
python tests/safari.py [--instance name] [--env NAME=VALUE] [--insert LIBRARY] [address] step...

Steps, in points from the window's top left:
wait:SECONDS
until:N               N windows are there
title:TEXT            the window's title begins so
shot:FILE.png
click:X,Y[,MS,DX]
right:X,Y
move:X,Y
wheel:X,Y,LINES
type:TEXT
key:ctrl+l
windows               lists them
window:N              goes on in the Nth of them
size:W,H
place:X,Y,W,H         in pixels of the whole desktop
maximise
front:X,Y             clicks in the front window, X from its middle
drag:X,Y              pulls the window there by 30, 20 and back; says how far it went
caption:X,Y,DX,DY     Windows' own way of moving it
ask:QUESTION          has Safari answer (compat/uitest.m: tree, layers CLASS, value KEYPATH), with --env SOW_UI=1
select:X1,Y1,X2,Y2    pulls over text in the page
pull:X,Y,X2,Y2[,FILE.png][,KEYS]
                      presses at one place (in the panel that is there), moves in small steps and lets go at the
                      other; a picture and keys (escape) just before
drop:X,Y|tTEXT|uADDRESS|hHTML|fFILE|pNAME[|FILE.png]
                      another program drags that there (p: a file that is only made when it is dropped) and lets
                      go; a picture just before
copy:tTEXT|fFILE...   what the program finds on the clipboard, which is one of its own
film:X,Y,WIDTH,HEIGHT,SECONDS,FILE.png
                      every different picture of that part below each other, with its time (Pillow draws it)
typespeed:TEXT        types into the address field and says how long each letter takes to appear
"""

import ctypes
import os
import pathlib
import struct
import subprocess
import sys
import time

here = pathlib.Path(__file__).resolve().parent
args = sys.argv[1:]
sys.argv[1:] = []
from window import App, at, build, capture, client, gdi, user
from ctypes import wintypes as w

C = '/Applications/Safari Technology Preview.app/Contents'
F = C + '/Frameworks'
VK = dict(
    ctrl=0x11,
    shift=0x10,
    alt=0x12,
    enter=13,
    escape=27,
    tab=9,
    back=8,
    delete=46,
    up=38,
    down=40,
    left=37,
    right=39,
    space=32,
    comma=0xBC,
    backslash=0xDC,
    f11=0x7A,
    semicolon=0xBA,
    home=36,
    end=35,
    pageup=33,
    pagedown=34,
    f5=0x74,
)
name = 'safari-test'
insert = '/usr/local/lib/libsafari_compat.dylib'
env = []
user.VkKeyScanW.restype = ctypes.c_short
while args and args[0].startswith('--'):
    if args[0] == '--instance':
        name = args[1]
    elif args[0] == '--insert':
        insert += ':' + args[1]
    else:
        env += ['--env', args[1]]
    args = args[2:]
address = [args.pop(0)] if args and '://' in args[0] else []


# Safari's visible ones, front to back
def windows(a):
    return a.windows()


def press(h, codes):
    for c in codes:
        user.PostMessageW(h, 0x100, c, 1 | user.MapVirtualKeyW(c, 0) << 16 | (33 <= c <= 40 or c == 46) << 24)
    for c in reversed(codes):
        user.PostMessageW(
            h, 0x101, c, 0xC0000001 - (1 << 32) | user.MapVirtualKeyW(c, 0) << 16 | (33 <= c <= 40 or c == 46) << 24
        )


def strip(h, x, y, W, H):  # a part of the window's picture, as bytes
    dc = gdi.CreateCompatibleDC(None)
    _, _, r, b = client(h)
    bits = ctypes.c_void_p()
    bitmap = gdi.CreateDIBSection(
        dc, struct.pack('<IiiHHIIiiII', 40, r, -b, 1, 32, 0, 0, 0, 0, 0, 0), 0, ctypes.byref(bits), None, 0
    )
    gdi.SelectObject(dc, bitmap)
    user.PrintWindow(h, dc, 3)
    gdi.GdiFlush()
    data = b''.join(ctypes.string_at(bits.value + ((y + i) * r + x) * 4, W * 4) for i in range(H))
    gdi.DeleteDC(dc)
    gdi.DeleteObject(bitmap)
    return data


start = time.time()
a = App(
    '--instance',
    name,
    '--env',
    f'DYLD_FRAMEWORK_PATH={F}',
    '--env',
    f'DYLD_LIBRARY_PATH={F}',
    '--env',
    'DYLD_INSERT_LIBRARIES=' + insert,
    *env,
    C + '/MacOS/Safari Technology Preview',
    *address,
)
a.timer.cancel()
try:
    while not windows(a) and a.p.poll() is None and time.time() < start + 90:
        time.sleep(0.1)
    print(f'first window after {time.time() - start:.1f} s' if windows(a) else 'no window', flush=True)
    main = (windows(a) or [0])[0]
    for step in args:
        if a.p.poll() is not None:
            print('Safari ended:', a.p.returncode)
            break
        kind, _, v = step.partition(':')
        dpi = user.GetDpiForWindow(main) / 96
        print(f'{time.time() - start:6.1f}', f'{time.time():.2f}' if env and 'CLOCK=1' in env else '', step, flush=True)

        def point(x, y, screen=False):
            return at(
                round(float(x) * dpi) + (client(main)[0] if screen else 0),
                round(float(y) * dpi) + (client(main)[1] if screen else 0),
            )

        def target(x, y):  # a menu or list on top gets the click
            X, Y = (round(float(q) * dpi) + o for q, o in zip((x, y), client(main)))
            # Another browser window is never meant
            for h in sorted(windows(a), key=lambda h: h != main and client(h)[2:] == client(main)[2:]):
                l, t, W, H = client(h)
                if l <= X < l + W and t <= Y < t + H:
                    return h, at(X - l, Y - t)
            return main, point(x, y)

        if kind == 'wait':
            time.sleep(float(v))
        elif kind == 'until':  # as many windows (or more), 5 seconds at most
            end = time.time() + 5
            while len(windows(a)) < int(v) and time.time() < end:
                time.sleep(0.02)
        elif kind == 'title':  # the page is there (a space is written _), 15 seconds at most
            end = time.time() + 15
            t = ctypes.create_unicode_buffer(300)
            while not t.value.startswith(v.replace('_', ' ')) and time.time() < end:
                time.sleep(0.05)
                user.GetWindowTextW(ctypes.c_void_p(main), t, 300)
            if time.time() >= end:
                print(f'title never came: {v}, only {t.value!r}')
        elif kind == 'window':
            main = windows(a)[int(v)]
        elif kind == 'size':
            W, H = (round(float(q) * dpi) for q in v.split(','))
            user.SetWindowPos(ctypes.c_void_p(main), None, 0, 0, W, H, 0x16)
        elif kind == 'place':
            X, Y, W, H = map(int, v.split(','))
            user.SetWindowPos(ctypes.c_void_p(main), None, X, Y, W, H, 0x14)
        elif kind == 'maximise':
            user.ShowWindow(ctypes.c_void_p(main), 3)
            user.SetWindowPos(ctypes.c_void_p(main), ctypes.c_void_p(1), 0, 0, 0, 0, 0x13)
        elif kind == 'every':  # every program's window of Safari's process, front to back, Windows' own dialogs too

            def each(h, _):
                pid, c, t = ctypes.c_uint32(), ctypes.create_unicode_buffer(64), ctypes.create_unicode_buffer(200)
                user.GetWindowThreadProcessId(ctypes.c_void_p(h), ctypes.byref(pid))
                user.GetClassNameW(ctypes.c_void_p(h), c, 64)
                user.GetWindowTextW(ctypes.c_void_p(h), t, 200)
                if pid.value == a.p.pid and user.IsWindowVisible(ctypes.c_void_p(h)):
                    print(
                        '      ',
                        c.value,
                        repr(t.value),
                        'belongs to',
                        hex(user.GetWindow(ctypes.c_void_p(h), 4) or 0),
                        'its window is',
                        'usable' if user.IsWindowEnabled(ctypes.c_void_p(h)) else 'waiting',
                        flush=True,
                    )
                return True

            user.EnumWindows(ctypes.WINFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)(each), 0)
        elif kind == 'windows':

            class G(ctypes.Structure):
                _fields_ = [
                    ('n', ctypes.c_uint32),
                    ('flags', ctypes.c_uint32),
                    ('w', ctypes.c_void_p * 6),
                    ('r', ctypes.c_long * 4),
                ]

            for h in windows(a):
                t = ctypes.create_unicode_buffer(300)
                g = G(72)
                user.GetGUIThreadInfo(user.GetWindowThreadProcessId(ctypes.c_void_p(h), None), ctypes.byref(g))
                user.GetWindowTextW(ctypes.c_void_p(h), t, 300)
                print(
                    '      ',
                    hex(h),
                    client(h),
                    t.value,
                    'maximised' if user.IsZoomed(h) else '',
                    'has the keyboard' if g.w[1] == h else '',
                    flush=True,
                )
        elif kind == 'shot':
            for i, h in enumerate(windows(a)):
                capture(h, os.path.abspath(v if i == 0 else v.replace('.png', f'-{i}.png')))
        elif kind == 'type':
            for c in v:
                k = user.VkKeyScanW(ord(c))
                press(main, [VK['shift']] * (k >> 8 & 1) + [k & 255])
                time.sleep(0.06)
        elif kind == 'typespeed':

            def box():
                return strip(main, *(round(q * dpi) for q in (400, 8, 540, 36)))

            times = []
            t = time.perf_counter()
            box()
            print(f'       one look: {(time.perf_counter() - t) * 1000:.0f} ms')
            for c in v:
                old = box()
                t = time.perf_counter()
                press(main, [user.VkKeyScanW(ord(c)) & 255])
                while box() == old and time.perf_counter() < t + 5:
                    time.sleep(0.004)
                times.append((time.perf_counter() - t) * 1000)
                a.lines.append(f'[time] {t:.3f} posted {c}, seen {t + times[-1] / 1000:.3f}')
                time.sleep(0.12)
            print('       ms:', *(round(t) for t in times), flush=True)
        elif kind == 'ask':  # compat/uitest.m; needs --env SOW_UI=1
            tmp = here.parent / 'root/private/tmp'
            n = len(a.lines)
            (tmp / 'sow-answer').unlink(missing_ok=True)
            (tmp / 'sow-ask.new').write_text(v + '\n', encoding='utf8')
            (tmp / 'sow-ask.new').replace(tmp / 'sow-ask')
            end = time.time() + 4
            while not (tmp / 'sow-answer').exists() and time.time() < end:
                time.sleep(0.02)
            time.sleep(0.2)
            print(
                '       ',
                (tmp / 'sow-answer').read_text(encoding='utf8') if (tmp / 'sow-answer').exists() else 'no answer',
                *(l for l in a.lines[n:] if l.startswith(('[tree]', '[layers]'))),
                sep='\n        ',
                flush=True,
            )
        elif kind == 'key':
            press(main, [VK.get(k) or user.VkKeyScanW(ord(k)) & 255 for k in v.split('+')])
        elif kind in ('click', 'right', 'move'):
            x, y, *hand = v.split(',')
            held, slip = (float(i) for i in hand or (50, 0))
            h, p = target(x, y)
            user.PostMessageW(h, 0x200, 0, p)
            time.sleep(0.05)
            down = {'click': 0x201, 'right': 0x204}.get(kind)
            if down:  # as a hand does it: held for MS, and DX points further on when it lets go
                user.PostMessageW(h, down, 1 if kind == 'click' else 2, p)
                time.sleep(held / 2000)
                if slip:
                    p = target(float(x) + slip, y)[1]
                    user.PostMessageW(h, 0x200, 1 if kind == 'click' else 2, p)
                time.sleep(held / 2000)
                user.PostMessageW(h, down + 1, 0, p)
        elif kind == 'front':  # a click in the front window; x from its middle
            h = windows(a)[0]
            x, y = v.split(',')
            p = at(client(h)[2] // 2 + round(float(x) * dpi), round(float(y) * dpi))
            for m, b in (0x200, 0), (0x201, 1), (0x202, 0):
                user.PostMessageW(h, m, b, p)
                time.sleep(0.05)
        elif kind == 'select':
            x, y, X, Y = map(float, v.split(','))
            user.PostMessageW(main, 0x200, 0, point(x, y))
            time.sleep(0.1)
            user.PostMessageW(main, 0x201, 1, point(x, y))
            n = int(os.environ.get("PULLS", 8))
            for i in range(1, n + 1):
                time.sleep(0.04)
                user.PostMessageW(main, 0x200, 1, point(x + (X - x) * i / n, y + (Y - y) * i / n))
            for i in range(int(os.environ.get("HOLD", 0))):
                time.sleep(0.1)
                user.PostMessageW(main, 0x200, 1, point(X + i % 2, Y))
            time.sleep(0.1)
            user.PostMessageW(main, 0x202, 0, point(X, Y))
        elif kind == 'film':
            *q, file = v.split(',')
            x, y, W, H = (round(float(i) * dpi) for i in q[:4])
            t = time.perf_counter()
            seen = [(0, strip(main, x, y, W, H))]
            looks = 1
            while (n := time.perf_counter() - t) < float(q[4]):
                b = strip(main, x, y, W, H)
                looks += 1
                if b != seen[-1][1]:
                    seen.append((n, b))
                time.sleep(0.004)
            from PIL import Image, ImageDraw

            for part in range(0, len(seen), 60):
                some = seen[part : part + 60]
                o = Image.new('RGB', (W + 60, (H + 2) * len(some)), 'red')
                d = ImageDraw.Draw(o)
                for i, (n, b) in enumerate(some):
                    o.paste(Image.frombuffer('RGB', (W, H), b, 'raw', 'BGRX', 0, 1), (60, i * (H + 2)))
                    d.text((2, i * (H + 2)), f'{n:.3f}', 'white')
                o.save(file.replace('.png', f'-{part // 60}.png'))
            print('       pictures', len(seen), 'looks', looks, flush=True)
        elif kind == 'drag':  # Windows itself moves it where the hit test says 2 (a title bar)
            X, Y = (round(float(q) * dpi) + o for q, o in zip(v.split(','), client(main)))
            l, t, *_ = client(main)
            hit = user.SendMessageW(main, 0x84, 0, at(X, Y))
            far = 0, 0

            def post(m, b, dx=0, dy=0):
                x, y, *_ = client(main)
                user.PostMessageW(main, m, b, at(X + dx - x, Y + dy - y))
                time.sleep(0.06)

            post(0x200, 0)
            post(0x201, 1)
            time.sleep(0.1)
            for i in 1, 2, 3, 3, 3:
                post(0x200, 1, 10 * i, 7 * i - (i == 3))
            time.sleep(0.3)
            far = client(main)[0] - l, client(main)[1] - t
            for i in 1, 0, 0:
                post(0x200, 1, 10 * i, 7 * i)
            post(0x202, 0)
            time.sleep(0.2)
            print('       hit', hit, 'moved', far, 'in the end', (client(main)[0] - l, client(main)[1] - t), flush=True)
        # As Windows moves it, by its own command: how far the pointer goes; what becomes of a maximised window
        elif kind == 'caption':
            x, y, dx, dy = (round(float(q) * dpi) for q in v.split(','))
            l, t, *_ = client(main)

            def post(m, b, X, Y):
                return (
                    user.PostMessageW(main, m, b, at(X - client(main)[0], Y - client(main)[1])),
                    time.sleep(0.05),
                )

            user.PostMessageW(main, 0x112, 0xF012, at(l + x, t + y))
            time.sleep(0.2)
            for i in range(1, 11):
                post(0x200, 1, l + x + dx * i // 10, t + y + dy * i // 10)
            post(0x202, 0, l + x + dx, t + y + dy)
            time.sleep(0.3)
        elif kind == 'pull':
            x, y, X, Y, *more = v.split(',')
            (x, y), (X, Y) = ((float(i), float(j)) for i, j in ((x, y), (X, Y)))
            (h, _) = target(x, y)
            L, T, l, t = *client(main)[:2], *client(h)[:2]

            def spot(x, y):
                return at(round(x * dpi) + L - l, round(y * dpi) + T - t)

            n = max(8, round(max(abs(X - x), abs(Y - y)) / 6))
            user.PostMessageW(h, 0x200, 0, spot(x, y))
            time.sleep(0.05)
            user.PostMessageW(h, 0x201, 1, spot(x, y))
            time.sleep(0.1)
            for i in range(1, n + 1):
                user.PostMessageW(h, 0x200, 1, spot(x + (X - x) * i / n, y + (Y - y) * i / n))
                time.sleep(0.016)
            time.sleep(0.3)
            for m in more:
                if m.endswith('.png'):
                    for i, w in enumerate(windows(a)):
                        capture(w, os.path.abspath(m if i == 0 else m.replace('.png', f'-{i}.png')))
                else:
                    press(h, [VK.get(k) or user.VkKeyScanW(ord(k)) & 255 for k in m.split('+')])
                    time.sleep(0.3)
            user.PostMessageW(h, 0x202, 0, spot(X, Y))
        elif kind in ('drop', 'copy'):
            where, *what = v.split('|') if kind == 'drop' else ['0,0', *v.split('|')]
            shot = what.pop() if what[-1].endswith('.png') and what[-1][0] not in 'pf' else None
            px = ','.join(str(round(float(q) * dpi)) for q in where.split(','))

            def send(s):
                class Copy(ctypes.Structure):
                    _fields_ = [('kind', ctypes.c_size_t), ('size', ctypes.c_uint32), ('data', ctypes.c_wchar_p)]

                c = Copy(0x706F7264, len(s) * 2, s)
                return user.SendMessageW(main, 0x4A, 0, ctypes.addressof(c))

            if kind == 'copy':
                send('c' + ''.join('\n' + i for i in what))
                continue
            seen = [send('e' + px + ''.join('\n' + i for i in what))]
            for _ in range(int(os.environ.get("HOLD", 6))):
                time.sleep(0.05)
                seen.append(send('o' + px))
            if shot:
                capture(main, os.path.abspath(shot))
            seen.append(send('d' + px))
            print('       effects', seen, flush=True)
        elif kind == 'wheel':
            x, y, n = v.split(',')
            h, _ = target(x, y)
            user.PostMessageW(h, 0x20A, ctypes.c_size_t(int(n) * 120 << 16 & 0xFFFF0000), point(x, y, True))
        else:
            print('unknown step', step)
finally:
    (build / f'{name}.log').write_text('\n'.join(a.lines), encoding='utf8')
    a.p.kill()
    subprocess.run([build / 'cider.exe', '--instance', name, 'stop'], capture_output=True, timeout=60)
