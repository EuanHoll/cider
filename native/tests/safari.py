"""Starts Safari behind the other windows and drives it with posted messages; the real mouse, keyboard and clipboard are not used.
python tests/safari.py [--instance name] [--env NAME=VALUE] [address] step...   Steps, in points from the window's top left:
wait:SECONDS  shot:FILE.png  click:X,Y  right:X,Y  move:X,Y  wheel:X,Y,LINES  type:TEXT  key:ctrl+l  windows (lists them)
front:X,Y  clicks in the front window, X from its middle
typespeed:TEXT  types into the address field and says how long each letter takes to appear"""
import ctypes, os, pathlib, struct, subprocess, sys, time
args = sys.argv[1:]; sys.argv[1:] = []; from window import App, at, build, capture, client, gdi, user
from ctypes import wintypes as w
C = '/Applications/Safari Technology Preview.app/Contents'; F = C + '/Frameworks'; VK = dict(ctrl=0x11, shift=0x10, alt=0x12, enter=13, escape=27, tab=9, back=8, delete=46, up=38, down=40, left=37, right=39, space=32, comma=0xbc)
name = 'safari-test'; env = []; user.VkKeyScanW.restype = ctypes.c_short
while args and args[0].startswith('--'):
    if args[0] == '--instance': name = args[1]
    else: env += ['--env', args[1]]
    args = args[2:]
address = [args.pop(0)] if args and '://' in args[0] else []
def windows(a): return a.windows()                      # Safari's visible ones, front to back
def press(h, codes):
    for c in codes: user.PostMessageW(h, 0x100, c, 1 | user.MapVirtualKeyW(c, 0) << 16 | (c in (37, 38, 39, 40, 46)) << 24)
    for c in reversed(codes): user.PostMessageW(h, 0x101, c, 0xc0000001 - (1 << 32) | user.MapVirtualKeyW(c, 0) << 16 | (c in (37, 38, 39, 40, 46)) << 24)
def strip(h, x, y, W, H):                               # a part of the window's picture, as bytes
    dc = gdi.CreateCompatibleDC(None); _, _, r, b = client(h); bits = ctypes.c_void_p(); bitmap = gdi.CreateDIBSection(dc, struct.pack('<IiiHHIIiiII', 40, r, -b, 1, 32, 0, 0, 0, 0, 0, 0), 0, ctypes.byref(bits), None, 0)
    gdi.SelectObject(dc, bitmap); user.PrintWindow(h, dc, 3); gdi.GdiFlush(); data = b''.join(ctypes.string_at(bits.value + ((y + i) * r + x) * 4, W * 4) for i in range(H)); gdi.DeleteDC(dc); gdi.DeleteObject(bitmap); return data
start = time.time()
a = App('--instance', name, '--env', f'DYLD_FRAMEWORK_PATH={F}', '--env', f'DYLD_LIBRARY_PATH={F}', '--env', 'DYLD_INSERT_LIBRARIES=/usr/local/lib/libsafari_compat.dylib', *env, C + '/MacOS/Safari Technology Preview', *address); a.timer.cancel()
try:
    while not windows(a) and a.p.poll() is None and time.time() < start + 90: time.sleep(.1)
    print(f'first window after {time.time() - start:.1f} s' if windows(a) else 'no window', flush=True); main = (windows(a) or [0])[0]
    for step in args:
        if a.p.poll() is not None: print('Safari ended:', a.p.returncode); break
        kind, _, v = step.partition(':'); dpi = user.GetDpiForWindow(main) / 96; print(f'{time.time() - start:6.1f}', f'{time.time():.2f}' if env and 'CLOCK=1' in env else '', step, flush=True)
        def point(x, y, screen=False): return at(round(float(x) * dpi) + (client(main)[0] if screen else 0), round(float(y) * dpi) + (client(main)[1] if screen else 0))
        def target(x, y):                               # a menu or list on top gets the click
            X, Y = (round(float(q) * dpi) + o for q, o in zip((x, y), client(main)))
            for h in windows(a):
                l, t, W, H = client(h)
                if l <= X < l + W and t <= Y < t + H: return h, at(X - l, Y - t)
            return main, point(x, y)
        if kind == 'wait': time.sleep(float(v))
        elif kind == 'windows':
            for h in windows(a): print('      ', hex(h), client(h))
        elif kind == 'shot':
            for i, h in enumerate(windows(a)): capture(h, os.path.abspath(v if i == 0 else v.replace('.png', f'-{i}.png')))
        elif kind == 'type':
            for c in v:
                k = user.VkKeyScanW(ord(c)); press(main, [VK['shift']] * (k >> 8 & 1) + [k & 255]); time.sleep(.06)
        elif kind == 'typespeed':
            box = lambda: strip(main, *(round(q * dpi) for q in (400, 8, 540, 36))); times = []; t = time.perf_counter(); box(); print(f'       one look: {(time.perf_counter() - t) * 1000:.0f} ms')
            for c in v:
                old = box(); t = time.perf_counter(); press(main, [user.VkKeyScanW(ord(c)) & 255])
                while box() == old and time.perf_counter() < t + 5: time.sleep(.004)
                times.append((time.perf_counter() - t) * 1000); a.lines.append(f'[time] {t:.3f} posted {c}, seen {t + times[-1] / 1000:.3f}'); time.sleep(.12)
            print('       ms:', *(round(t) for t in times), flush=True)
        elif kind == 'key': press(main, [VK.get(k) or user.VkKeyScanW(ord(k)) & 255 for k in v.split('+')])
        elif kind in ('click', 'right', 'move'):
            h, p = target(*v.split(',')); user.PostMessageW(h, 0x200, 0, p); time.sleep(.05); down = {'click': 0x201, 'right': 0x204}.get(kind)
            if down: user.PostMessageW(h, down, 1 if kind == 'click' else 2, p); time.sleep(.05); user.PostMessageW(h, down + 1, 0, p)
        elif kind == 'front':                           # a click in the front window; x from its middle
            h = windows(a)[0]; x, y = v.split(','); p = at(client(h)[2] // 2 + round(float(x) * dpi), round(float(y) * dpi))
            for m, b in (0x200, 0), (0x201, 1), (0x202, 0): user.PostMessageW(h, m, b, p); time.sleep(.05)
        elif kind == 'wheel': x, y, n = v.split(','); h, _ = target(x, y); user.PostMessageW(h, 0x20a, ctypes.c_size_t(int(n) * 120 << 16 & 0xffff0000), point(x, y, True))
        else: print('unknown step', step)
finally:
    (build / 'safari-test.log').write_text('\n'.join(a.lines), encoding='utf8')
    a.p.kill(); subprocess.run([build / 'cider.exe', '--instance', name, 'stop'], capture_output=True, timeout=60)
