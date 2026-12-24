"""Streaming in Safari, measured.

python native/tests/media/stream.py [--instance name] [--minutes 4] [--shots folder] [--video id]
                                    [--quality hd720] part...
Parts: youtube, begin[:URL], moved, hls[:recorded|fmp4|hevc|ts|live|URL], faults, hlsjs[:same],
twitch[:channel], drm, keys, playready[:shaka|opensound], page:URL ...

Behind the other windows and silent: sound goes to Windows' output as silence, src/sound.cpp counts it. Needs
build-media-tests.sh (the probe) and the internet. Prints one line for each check and a table over the time.
"""

import atexit
import collections
import ctypes
import glob
import html
import http.server
import json
import os
import pathlib
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from ctypes import wintypes as w

args = sys.argv[1:]
sys.argv[1:] = []
here = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(here.parent))
from window import App, build, capture, client, gdi, user

option = {
    '--instance': 'stream-test',
    '--minutes': '4',
    '--shots': '',
    '--video': 'aqz-KE-bpKQ',
    '--quality': '',
    '--env': '',
}
while args and args[0] in option:
    option[args[0]] = args[1]
    args = args[2:]
C = '/Applications/Safari Technology Preview.app/Contents'
F = C + '/Frameworks'
tmp = build.parent / 'root' / 'private' / 'tmp' / option['--instance']
atexit.register(shutil.rmtree, tmp, True)
stats = tempfile.mkdtemp()
atexit.register(shutil.rmtree, stats, True)
ok = []
k32, psapi = ctypes.windll.kernel32, ctypes.windll.psapi
k32.OpenProcess.restype = k32.OpenThread.restype = k32.CreateToolhelp32Snapshot.restype = w.HANDLE


def check(name, good, more=''):
    ok.append(bool(good))
    print(('ok     ' if good else 'FAILED ') + name + (': ' + str(more) if more != '' else ''), flush=True)
    return good


class Entry(ctypes.Structure):
    _fields_ = [
        ('size', w.DWORD),
        ('usage', w.DWORD),
        ('thread', w.DWORD),
        ('process', w.DWORD),
        ('a', w.LONG),
        ('b', w.LONG),
        ('flags', w.DWORD),
    ]


class Memory(ctypes.Structure):
    _fields_ = [('cb', w.DWORD), ('faults', w.DWORD)] + [
        (n, ctypes.c_size_t) for n in ('peak', 'set', 'a', 'b', 'c', 'd', 'page', 'peakpage', 'private')
    ]


def processes():
    """{name-pid: (private MB, handles, threads)} of the Mac programs of this checkout; the main thread carries
    the program's name
    """
    snap = w.HANDLE(k32.CreateToolhelp32Snapshot(4, 0))
    e = Entry(ctypes.sizeof(Entry))
    threads = {}
    good = k32.Thread32First(snap, ctypes.byref(e))
    while good:
        threads.setdefault(e.process, []).append(e.thread)
        good = k32.Thread32Next(snap, ctypes.byref(e))
    k32.CloseHandle(snap)
    found = {}
    for pid, ts in threads.items():
        h = w.HANDLE(k32.OpenProcess(0x1000 | 0x10, False, pid))
        path = ctypes.create_unicode_buffer(400)
        n = w.DWORD(400)
        if not h:
            continue
        if k32.QueryFullProcessImageNameW(h, 0, path, ctypes.byref(n)) and path.value.lower() in (
            str(build / 'cider.exe').lower(),
            str(build / 'cidertest.exe').lower(),
        ):
            m = Memory()
            m.cb = ctypes.sizeof(m)
            k32.K32GetProcessMemoryInfo(h, ctypes.byref(m), m.cb)
            c = w.DWORD()
            k32.GetProcessHandleCount(h, ctypes.byref(c))
            name = ''
            for t in ts:
                th = w.HANDLE(k32.OpenThread(0x800, False, t))
                s = ctypes.c_wchar_p()
                if th and k32.GetThreadDescription(th, ctypes.byref(s)) >= 0 and s.value and not name:
                    name = s.value
                if th:
                    k32.CloseHandle(th)
            found[f"{name.replace('com.apple.WebKit.', '').replace('Safari Technology Preview', 'Safari')}-{pid}"] = (
                m.private / 1e6,
                c.value,
                len(ts),
            )
        k32.CloseHandle(h)
    return found


class Browser:
    now = None

    def __init__(self, url):
        # One at a time
        if Browser.now:
            Browser.now.stop()
        Browser.now = self
        for f in glob.glob(str(tmp / 'ask-*')) + glob.glob(str(tmp / 'answer-*')):
            os.remove(f)
        self.n = 0
        more = [x for e in option['--env'].split() for x in ('--env', e)]
        self.a = App(
            '--instance',
            option['--instance'],
            '--folder',
            here.parent / 'bin',
            '--env',
            f'DYLD_FRAMEWORK_PATH={F}',
            '--env',
            f'DYLD_LIBRARY_PATH={F}',
            '--env',
            'DYLD_INSERT_LIBRARIES=/usr/local/lib/libsafari_compat.dylib:/Volumes/win/libprobe.dylib',
            '--env',
            'PROBE=' + option['--instance'],
            *more,
            C + '/MacOS/Safari Technology Preview',
            url,
            CIDER_BACKGROUND='1',
            CIDER_SOUND='silent',
            CIDER_SOUND_STATS=stats + '\\s',
        )
        self.a.timer.cancel()
        atexit.register(self.stop)
        end = time.time() + 90
        while not self.a.windows() and time.time() < end and self.a.p.poll() is None:
            time.sleep(0.2)

    def stop(self):
        if not self.a:
            return
        (build / (option['--instance'] + '.log')).write_text('\n'.join(self.a.lines), encoding='utf8')
        self.a.p.kill()
        self.a = None
        subprocess.run(
            [build / 'cider.exe', '--instance', option['--instance'], 'stop'], capture_output=True, timeout=60
        )

    def ask(self, script, seconds=20):  # the body of an async function, run in the page with the rights of a click
        self.n += 1
        tmp.mkdir(parents=True, exist_ok=True)
        f = tmp / f'ask-{self.n}.js'
        (tmp / 'ask.new').write_text(script, encoding='utf8')
        os.replace(tmp / 'ask.new', f)
        answer = tmp / f'answer-{self.n}.json'
        end = time.time() + seconds
        while time.time() < end:
            if answer.exists():
                try:
                    r = json.loads(answer.read_text(encoding='utf8'))
                except (ValueError, OSError):
                    time.sleep(0.05)
                    continue
                return r.get('value') if 'error' not in r else {'error': r['error']}
            if self.a.p.poll() is not None:
                time.sleep(0.5)
                raise SystemExit(
                    f'FAILED Safari ended with {self.a.p.returncode:#x}; its last words:\n'
                    + '\n'.join(l[:300] for l in self.a.lines[-60:])
                )
            time.sleep(0.03)
        # CIDER_STACKS=1 (with CIDER_DUMP=0): where everybody is then
        if os.environ.get('CIDER_STACKS') and seconds > 5:
            self.shot('no-answer')
            import stacks

            stacks.ask('')
            time.sleep(5)
            os._exit('no answer; the stacks are in cider.log' and 9)
        return {'error': 'no answer'}

    def until(self, script, seconds=30):  # until the script answers something true
        end = time.time() + seconds
        r = None
        while time.time() < end:
            r = self.ask(script)
            if r and not (isinstance(r, dict) and 'error' in r):
                return r
            time.sleep(0.5)
        print('       last answer:', r)
        return None

    def shot(self, name):
        if option['--shots'] and self.a.windows():
            capture(self.a.windows()[0], os.path.abspath(f"{option['--shots']}/{name}.png"))


def SOUND():
    return [json.loads(t) for f in glob.glob(stats + '/*.json') if (t := pathlib.Path(f).read_text())]


# The film that plays, with a count of the pictures that reached the page and the longest time between two of them.
FILM = '''const all = [...document.querySelectorAll('video')], v = all.find(v => !v.paused && v.readyState > 1) || all.find(v => v.currentSrc || v.srcObject) || all[0]; if (!v) return null;
if (!v.seen && v.requestVideoFrameCallback) { v.seen = { n: 0, gap: 0, late: 0, last: 0 }; const f = now => { const s = v.seen, d = now - s.last; s.n++; if (s.last && !v.paused && !v.seeking) { s.gap = Math.max(s.gap, d); if (d > 100) s.late++ } s.last = now; v.requestVideoFrameCallback(f) }; v.requestVideoFrameCallback(f) }
'''
LOOK = (
    FILM
    + '''const q = v.getVideoPlaybackQuality(), s = v.seen || {}, b = v.buffered; const r = { now: performance.now() / 1000, at: v.currentTime, paused: v.paused, ready: v.readyState, total: q.totalVideoFrames, dropped: q.droppedVideoFrames, seen: s.n, gap: s.gap, late: s.late,
  size: v.videoWidth + 'x' + v.videoHeight, ahead: b.length ? b.end(b.length - 1) - v.currentTime : 0, held: [...Array(b.length)].reduce((n, _, i) => n + b.end(i) - b.start(i), 0), muted: v.muted, volume: v.volume, rate: v.playbackRate, error: v.error && v.error.message, ad: !!document.querySelector('.ad-showing') }; if (v.seen) v.seen.gap = 0; return r'''
)


def look(b):  # a page that does not answer at once is asked again
    for _ in range(3):
        r = b.ask(LOOK)
        if r and 'at' in r:
            return r
        print('       no answer from the page:', r)
    raise SystemExit('FAILED the page no longer answers')


def screen(b, name, seconds=5):
    """How often a second the film really changes in the window, as Windows composes it."""
    r = b.ask(
        FILM
        + "const r = v.getBoundingClientRect(); return [r.left + r.width * .1, r.top + r.height * .05, r.width * .8, r.height * .8, innerHeight]"
    )
    h = b.a.windows()[0]
    _, _, W, H = client(h)
    bits = ctypes.c_void_p()
    if not r or 'error' in r:
        return check(name, False, r)
    x, y, w_, h_ = [int(max(0, a)) for a in r[:4]]
    y += int(H - r[4]) if H > r[4] else 0
    w_, h_ = min(w_, W - x), min(h_, H - y)
    dc = gdi.CreateCompatibleDC(None)
    m = gdi.CreateDIBSection(
        dc, struct.pack('<IiiHHIIiiII', 40, W, -H, 1, 32, 0, 0, 0, 0, 0, 0), 0, ctypes.byref(bits), None, 0
    )
    gdi.SelectObject(dc, m)
    last = None
    n = looks = 0
    gaps = []
    start = at = time.perf_counter()
    while (now := time.perf_counter()) < start + seconds:
        user.PrintWindow(h, dc, 3)
        gdi.GdiFlush()
        v = b''.join(ctypes.string_at(bits.value + ((y + i) * W + x) * 4, w_ * 4) for i in range(0, h_, 8))
        looks += 1
        if v != last:
            n += 1
            gaps.append(now - at)
            at = now
            last = v
    gdi.DeleteObject(m)
    gdi.DeleteDC(dc)
    gaps = sorted(gaps) or [seconds]
    check(
        name,
        n / seconds > 20,
        f'{n / seconds:.1f} new pictures a second ({looks / seconds:.0f} looks), longest wait {gaps[-1] * 1000:.0f} ms, 95 % within {gaps[int(len(gaps) * 0.95)] * 1000:.0f} ms',
    )


def watch(b, seconds, name='playing', every=10):
    """Looks every few seconds; says how far the film fell behind the clock, what pictures and sound were lost,
    and how the processes grew.
    """
    first = None
    rows = []
    sound0 = SOUND()
    start = time.time()
    print('   time  film  behind  pictures lost  >100ms  longest  ahead   held  size       ' + 'memory MB / handles')
    while time.time() < start + seconds + 0.5:
        r = look(b)
        p = processes()
        first = first or r
        rows.append((r, p))
        behind = (r['now'] - first['now']) - (r['at'] - first['at'])
        print(
            f"{r['now'] - first['now']:7.1f} {r['at']:6.1f} {behind:6.2f} {r['total']:8} {r['dropped']:5} {r['late'] or 0:6} {r['gap'] or 0:7.0f} {r['ahead']:7.1f} {r['held']:6.0f}  {r['size']:10} "
            + ' '.join(
                f"{n.split('-')[0]} {m:.0f}/{h}"
                for n, (m, h, t) in sorted(p.items())
                if any(k in n for k in ('GPU', 'WebContent', 'Networking', 'Safari-'))
            )
            + (' AD' if r['ad'] else '')
            + (' PAUSED' if r['paused'] else ''),
            flush=True,
        )
        time.sleep(max(0, min(every - (time.time() - start) % every, start + seconds + 0.4 - time.time())) or 0.5)
    if len(rows) < 2:
        return check(name, False, 'no film')
    a, z = rows[0][0], rows[-1][0]
    wall = z['now'] - a['now']
    film = z['at'] - a['at']
    total = z['total'] - a['total']
    lost = z['dropped'] - a['dropped']
    seen = (z['seen'] or 0) - (a['seen'] or 0)
    check(
        f'{name}: keeps up with the clock',
        -max(1, wall * (0.01 if all(r['rate'] == 1 for r, _ in rows) else 0.08)) < wall - film < max(1, wall * 0.01),
        f'{film:.1f} s of film in {wall:.1f} s'
        + ''.join(f', at speed {x:g}' for x in sorted({r['rate'] for r, _ in rows} - {1})),
    )
    calm = next((r for r, _ in rows if r['now'] - a['now'] >= min(30, wall / 4)), a)
    late = z['dropped'] - calm['dropped']
    check(
        f'{name}: pictures',
        total and late <= (z['total'] - calm['total']) * 0.01,
        f'{total} pictures, {lost:.0f} dropped, {late:.0f} of them after the first {calm["now"] - a["now"]:.0f} s, {seen / wall:.1f} a second reached the page, {(z["late"] or 0) - (a["late"] or 0)} times more than 0.1 s apart',
    )
    s = SOUND()
    print('       sound:', json.dumps([{**x, 'when': x['when'][-8:]} for x in s]))
    played = sum(x['seconds'] for x in s) - sum(x['seconds'] for x in sound0)
    holes = sum(x['holes'] for x in s) - sum(x['holes'] for x in sound0)
    check(
        f'{name}: sound',
        played > wall * 0.97 and any(x['loudness'] > 0.001 for x in s),
        f'{played:.1f} s played, {holes} holes, {sum(x["missing_ms"] for x in s) - sum(x["missing_ms"] for x in sound0):.0f} ms missing',
    )
    half = rows[len(rows) // 3 :]  # after the buffers have filled
    for n in rows[-1][1]:
        g = [(r['now'], p[n]) for r, p in half if n in p]
        if len(g) > 3 and any(k in n for k in ('GPU', 'WebContent', 'Networking', 'Safari-')):
            m = (g[-1][1][0] - g[0][1][0]) / (g[-1][0] - g[0][0]) * 60
            h = (g[-1][1][1] - g[0][1][1]) / (g[-1][0] - g[0][0]) * 60
            print(
                f'       {n}: {g[0][1][0]:.0f} -> {g[-1][1][0]:.0f} MB ({m:+.1f} a minute), handles {g[0][1][1]} -> {g[-1][1][1]} ({h:+.1f} a minute)'
            )
    return z


def controls(b, seek=True):
    """Pause, play, seek."""
    b.ask(FILM + 'v.pause()')
    time.sleep(0.5)
    x = look(b)
    time.sleep(1.5)
    y = look(b)
    check('pause', y['paused'] and abs(y['at'] - x['at']) < 0.05)
    b.ask(FILM + 'await v.play()')
    time.sleep(2)
    z = look(b)
    check('play again', z['at'] > y['at'] + 1, f"{y['at']:.2f} -> {z['at']:.2f}")
    if seek:
        end = b.ask(FILM + 'return v.seekable.length ? v.seekable.end(v.seekable.length - 1) : 1e9') - 8
        for name, to in (
            ('forwards', min(z['at'] + 120, end)),
            ('back', max(5, z['at'] - 60)),
            ('inside what is loaded', None),
        ):
            to = to or look(b)['at'] + 5
            r = b.ask(
                FILM
                + f"""const t = performance.now(), p = document.getElementById('movie_player'); if (p && p.seekTo) p.seekTo({to}, true); else v.currentTime = {to};
                while (performance.now() - t < 20000 && (v.seeking || v.currentTime < {to} + .1 || v.currentTime > {to} + 20)) await new Promise(r => setTimeout(r, 20)); return performance.now() - t""",
                25,
            )
            time.sleep(2)
            z = look(b)
            check(
                f'seek {name}',
                isinstance(r, (int, float)) and to < z['at'] < to + 6 and not z['paused'],
                f"to {to:.1f}: plays after {r / 1000 if isinstance(r, (int, float)) else r} s, now at {z['at']:.2f}",
            )


def hurried(b):
    """A jump while the one before it is still under way, as when somebody drags along the time line."""
    for n, (first, gap, to) in enumerate(
        ((300, 60, 20), (120, 250, 60), (400, 700, 90), (200, 1300, 30), (90.5, 400, 150))
    ):
        r = b.ask(
            FILM
            + f"""v.currentTime = {first}; await new Promise(r => setTimeout(r, {gap})); const t = performance.now(); v.currentTime = {to};
            while (performance.now() - t < 12000 && (v.seeking || v.currentTime < {to} + .1 || v.currentTime > {to} + 20)) await new Promise(r => setTimeout(r, 20)); return performance.now() - t""",
            18,
        )
        there = b.ask(
            FILM
            + f'for (let i = 0; i < v.buffered.length; i++) if (v.buffered.start(i) <= {to} + .1 && v.buffered.end(i) > {to} + 1) return true; return false'
        )
        time.sleep(1)
        z = look(b)
        good = isinstance(r, (int, float)) and r < 6000 and to < z['at'] < to + 9 and not z['paused']
        name, more = (
            f'jump to {first}, {gap} ms later to {to}',
            f"plays after {r / 1000 if isinstance(r, (int, float)) else r} s, now at {z['at']:.2f}",
        )
        if not good:
            more += (
                ', loaded '
                + str(
                    b.ask(
                        FILM
                        + 'return [...Array(v.buffered.length).keys()].map(i => [v.buffered.start(i), v.buffered.end(i)])'
                    )
                )
                + ', pieces cut off by the page itself: '
                + str(b.ask('return window.cuts || []'))
            )
        if good or there:
            check(name, good, more)
        else:
            print(
                'none   ' + name + ": the page's player left out the piece for that place (dash.js does now and then)",
                more,
                flush=True,
            )


def youtube():
    b = Browser('https://www.youtube.com/watch?v=' + option['--video'])
    where = b.until("return document.readyState != 'loading' && location.href", 60)
    print('       at', where)
    if where and 'consent.' in where:
        b.shot('consent')
        print(
            '      ',
            b.until(
                "const x = [...document.querySelectorAll('button')].find(b => /reject|afwijzen|ablehnen|refuser|rechazar|rifiuta|rejeitar|weiger/i.test(b.ariaLabel + ' ' + b.innerText)); if (x) x.click(); return x && x.innerText",
                20,
            ),
        )
    if not check('the player is there', b.until(FILM + "return location.pathname == '/watch' && v.readyState > 1", 60)):
        b.shot('youtube')
        return
    print(
        '       cookies:',
        b.until(
            "const x = [...document.querySelectorAll('ytd-consent-bump-v2-lightbox button')].find(b => /reject|afwijzen|ablehnen|refuser|rechazar|rifiuta|rejeitar|weiger/i.test(b.ariaLabel + ' ' + b.innerText)); if (x) x.click(); return x && x.innerText",
            25,
        ),
    )
    b.ask(
        FILM
        + 'v.muted = false; const p = document.getElementById("movie_player"); if (p.unMute) p.unMute(); if (v.paused) await v.play()'
    )
    time.sleep(2)
    for i in range(40):  # advertisements: wait, and use their own button
        if not b.ask(
            "const s = document.querySelector('.ytp-skip-ad-button, .ytp-ad-skip-button-modern'); if (s) s.click(); return !!document.querySelector('.ad-showing')"
        ):
            break
        time.sleep(2)
    b.shot('youtube')
    print(
        '       player:',
        json.dumps(
            b.ask(
                "const p = document.getElementById('movie_player'), s = p.getStatsForNerds ? p.getStatsForNerds() : {}; return { quality: p.getPlaybackQuality(), levels: p.getAvailableQualityLevels(), codecs: s.codecs }"
            )
        ),
    )
    if option['--quality']:
        b.ask(
            f"document.getElementById('movie_player').setPlaybackQualityRange('{option['--quality']}', '{option['--quality']}')"
        )
        time.sleep(8)
    watch(b, float(option['--minutes']) * 60, 'YouTube')
    b.shot('youtube-later')
    screen(b, 'on the screen')
    controls(b)
    b.shot('youtube-seeked')
    full = "return !!(document.fullscreenElement || document.webkitFullscreenElement)"
    b.ask("document.querySelector('.ytp-fullscreen-button').click()")
    check('full screen', b.until(full, 10))
    time.sleep(3)
    r = look(b)
    b.shot('youtube-full')
    x = b.until("return [innerWidth, innerHeight, screen.width, screen.height]") or [0] * 4
    check('it fills the screen and plays', x[0] == x[2] and x[1] >= x[3] - 60 and look(b)['at'] > r['at'], x)
    screen(b, 'on the full screen')
    b.ask("document.querySelector('.ytp-fullscreen-button').click()")
    check('and out', b.until("return !(document.fullscreenElement || document.webkitFullscreenElement)", 10))
    time.sleep(3)
    b.shot('youtube-out')
    for q, h in ('hd1080', 1080), ('medium', 360):
        b.ask(f"const p = document.getElementById('movie_player'); p.setPlaybackQualityRange('{q}', '{q}')")
        r = b.until(
            FILM + f"return v.videoHeight == {h} && !v.paused && v.readyState > 2 && [v.videoWidth, v.videoHeight]", 40
        )
        check('quality ' + q, r, r or look(b))
        time.sleep(5)
    b.shot('youtube-quality')
    x = look(b)
    time.sleep(3)
    check('still playing', look(b)['at'] > x['at'] + 2)


def page(url, minutes=None):
    b = Browser(url)
    r = b.until(FILM + 'v.muted = false; if (v.paused) await v.play(); return v.readyState > 1', 60)
    check('a film starts', r)
    time.sleep(3)
    b.shot('page')
    if r:
        watch(b, (minutes or float(option['--minutes'])) * 60, url[:40])
        b.shot('page-later')
        screen(b, 'on the screen')
        controls(b, False)


# Public test streams, each in a page of ours with nothing else.
STREAMS = {
    'recorded': 'https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8',
    'fmp4': 'https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_adv_example_hevc/master.m3u8',
    'ts': 'https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_ts/master.m3u8',
    'live': 'https://demo.unified-streaming.com/k8s/live/stable/live.isml/.m3u8',
}


def ours(body, more={}):
    class Page(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            kind, b = more.get(self.path, ('text/html', None))
            b = (
                b
                or '<!doctype html><meta charset=utf-8><title>stream</title><body style="margin:0;background:#234;color:#fff;font:14px sans-serif">'
                + body
            ).encode()
            self.send_response(200)
            self.send_header('Content-Type', kind)
            self.send_header('Content-Length', str(len(b)))
            self.end_headers()
            self.wfile.write(b)

        def log_message(self, *a):
            pass

    s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Page)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    return f'http://127.0.0.1:{s.server_port}/'


def stream(body, name, more={}):
    b = Browser(ours(body, more))
    start = time.time()
    r = b.until(
        FILM
        + 'v.muted = false; if (v.paused) await v.play(); return v.readyState > 2 && v.currentTime > 0 && [v.videoWidth, v.videoHeight, String(v.duration), v.currentTime]',
        60,
    )
    if not check(
        f'{name}: a film starts',
        r,
        r
        or b.ask(
            "const v = document.querySelector('video'); return { error: v.error && v.error.message, state: v.readyState, network: v.networkState, said: window.said }"
        ),
    ):
        b.shot(name)
        return
    print(f'       after {time.time() - start:.1f} s')
    time.sleep(4)
    b.shot(name)
    z = watch(b, float(option['--minutes']) * 60, name)
    b.shot(name + '-later')
    screen(b, name + ' on the screen')
    live = b.ask(FILM + 'return !isFinite(v.duration)')
    print(
        '       ',
        json.dumps(
            b.ask(
                FILM
                + "const r = (x) => x.length ? [x.start(0), x.end(x.length - 1)] : []; return { live: !isFinite(v.duration), seekable: r(v.seekable), buffered: r(v.buffered), size: [v.videoWidth, v.videoHeight], said: window.said }"
            )
        ),
    )
    if not live:
        controls(b)
        b.shot(name + '-seeked')
        return
    controls(b, False)
    r = b.ask(
        FILM
        + "const s = v.seekable, to = Math.max(s.start(0), v.currentTime - 15); v.currentTime = to; const t = performance.now(); while (performance.now() - t < 15000 && (v.seeking || v.currentTime < to + .1)) await new Promise(r => setTimeout(r, 20)); return [to, performance.now() - t]",
        20,
    )
    time.sleep(2)
    z = look(b)
    check(f'{name}: back in the live window', isinstance(r, list) and r[0] < z['at'] < r[0] + 8, r)


def hevc():  # the same film with only its HEVC qualities: with a choice the player takes H.264
    base = STREAMS['fmp4'].rsplit('/', 1)[0] + '/'
    lines = urllib.request.urlopen(STREAMS['fmp4'], timeout=20).read().decode().splitlines()
    out = ['#EXTM3U', '#EXT-X-VERSION:6']
    for x, y in zip(lines, lines[1:]):
        if x.startswith('#EXT-X-MEDIA:TYPE=AUDIO'):
            out.append(x.replace('URI="', 'URI="' + base))
        if x.startswith('#EXT-X-STREAM-INF') and 'hvc1' in x:
            out += [x, base + y]
    stream(
        '<video src="/hevc.m3u8" controls autoplay width=960 height=540 style="background:#000"></video>',
        'hls-hevc',
        {'/hevc.m3u8': ('application/vnd.apple.mpegurl', '\n'.join(out))},
    )


def hls(which='recorded'):
    if which == 'hevc':
        return hevc()
    url = STREAMS.get(which, which)
    print('      ', url)
    stream(
        f'<video src="{html.escape(url)}" controls autoplay width=960 height=540 style="background:#000"></video>',
        'hls-' + (which if which in STREAMS else 'stream'),
    )


def hlsjs(which='live'):
    url = STREAMS.get(which, which)
    print('      ', url)
    stream(
        '<video controls autoplay width=960 height=540 style="background:#000"></video><script src="https://cdn.jsdelivr.net/npm/hls.js@1.6.13/dist/hls.min.js"></script><script>window.said = []; const h = new Hls(); h.on(Hls.Events.ERROR, (e, d) => said.push(d.type + " " + d.details)); h.on(Hls.Events.MANIFEST_PARSED, () => document.querySelector("video").play()); h.loadSource('
        + json.dumps(url)
        + '); h.attachMedia(document.querySelector("video"))</script>',
        'hlsjs-' + (which if which in STREAMS else 'stream'),
    )


# A server that fails now and then, as real ones do: a playlist and a part that are refused once, and a part that
# never gets an answer
def faults():
    base = 'https://test-streams.mux.dev/x36xhzz/url_0/'
    lines = (
        urllib.request.urlopen(
            urllib.request.Request(base + '193039199_mp4_h264_aac_hd_7.m3u8', headers={'User-Agent': 'Mozilla/5.0'}),
            timeout=20,
        )
        .read()
        .decode()
        .splitlines()
    )
    asked = collections.Counter()

    class Page(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            n = asked[self.path] = asked[self.path] + 1
            p = self.path.split('?')[0]
            kind, code, more, b = 'application/vnd.apple.mpegurl', 200, {}, b''
            if p.endswith('.html'):
                kind = 'text/html'
                b = f'<!doctype html><title>faults</title><video src="/{p[1:-5]}.m3u8" controls autoplay width=960 height=540></video>'.encode()
            elif p == '/list.m3u8' and n > 1:
                parts = iter(range(999))
                b = '\n'.join(
                    x if x.startswith('#') or not x else f'/part{next(parts)}?{base}{x}' for x in lines
                ).encode()
            elif p in ('/some.m3u8', '/none.m3u8'):
                b = (
                    '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\n/' + ('list' if 'some' in p else 'gone') + '.m3u8\n'
                ).encode()
            elif p == '/part3' and n == 1:
                time.sleep(30)
                return
            elif p.startswith('/part') and not (p == '/part1' and n == 1):
                code = 302
                more = {'Location': self.path.split('?')[1]}
            else:
                code = 404
            self.send_response(code)
            for x in {
                'Content-Type': kind,
                'Content-Length': str(len(b)),
                'Cache-Control': 'no-store',
                **more,
            }.items():
                self.send_header(*x)
            self.end_headers()
            self.wfile.write(b)

        def log_message(self, *a):
            pass

    s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Page)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    at = f'http://127.0.0.1:{s.server_port}/'
    b = Browser(at + 'some.html')
    r = b.until(
        "const v = document.querySelector('video'); if (v.paused && v.readyState > 2) await v.play(); return v.readyState > 2 && v.currentTime > 0",
        30,
    )
    check('faults: starts although its playlist is refused once', r)
    if r:
        z = look(b)
        t = time.time()
        time.sleep(45)
        y = look(b)
        check(
            'faults: goes on past a part that is refused and one that never comes',
            y['at'] - z['at'] > 42,
            f"{y['at'] - z['at']:.1f} s of film in {time.time() - t:.1f} s",
        )
        print(
            '        asked for more than once:', ', '.join(sorted(p.split('?')[0] for p, n in asked.items() if n > 1))
        )
    b.ask(f"location.href = '{at}none.html'", 5)
    time.sleep(1)
    t = time.time()
    r = b.until("const v = document.querySelector('video'); return v && v.error && v.error.code", 30)
    check('faults: the page hears of a playlist that never comes', r == 4, f'error {r} after {time.time() - t:.1f} s')


def twitch(channel=''):  # a channel that is live now, or the one asked for
    no = "const no = [...document.querySelectorAll('button')].find(b => /^(reject|weiger|afwijzen|alles weigeren|ablehnen)/i.test(b.innerText.trim())); if (no) no.click(); "
    b = Browser('https://www.twitch.tv/' + (channel or 'directory/all?sort=VIEWER_COUNT'))
    if not channel:
        found = b.until(
            no
            + "const x = [...document.querySelectorAll('a[data-a-target=\"preview-card-image-link\"], article a[href^=\"/\"]')].map(a => a.pathname).filter(p => /^\\/[a-z0-9_]+$/i.test(p)); return x.length > 2 && x.slice(0, 5)",
            60,
        )
        print('       live now:', len(found or []), 'found')
        if not check('twitch: a list of live channels', found):
            b.shot('twitch')
            return
        b.ask(f"location.href = {json.dumps(found[0])}", 5)
        time.sleep(5)
    r = b.until(
        no
        + "const go = document.querySelector('[data-a-target=\"content-classification-gate-overlay-start-watching-button\"]'); if (go) go.click(); "
        + FILM
        + "return !v.paused && v.readyState > 2 && v.currentTime > 5 && [v.videoWidth, v.videoHeight, v.src.slice(0, 5)]",
        90,
    )
    if not check(
        'twitch: a live film starts',
        r,
        r
        or b.ask(
            "return [location.pathname.length, document.querySelectorAll('video').length, document.body.innerText.slice(0, 300)]"
        ),
    ):
        b.shot('twitch')
        return
    # Sound by its own button: a play() or unmuting behind the back of Twitch's player makes it stop for up to 40 s.
    sound = "const v = [...document.querySelectorAll('video')].find(v => !v.paused); "
    b.ask(sound + "if (v && v.muted) document.querySelector('[data-a-target=\"player-mute-unmute-button\"]').click()")
    time.sleep(1)
    check('twitch: with sound', b.ask(sound + 'return v && !v.muted'))
    time.sleep(20)
    b.shot('twitch')
    watch(b, float(option['--minutes']) * 60, 'twitch')
    b.shot('twitch-later')
    screen(b, 'twitch on the screen')
    push = "document.querySelector('[data-a-target=\"player-play-pause-button\"]').click(); "
    b.ask(push)
    time.sleep(2)
    check('twitch: its pause button', b.ask("return [...document.querySelectorAll('video')].every(v => v.paused)"))
    b.ask(push)
    start = time.time()
    r = b.until(FILM + 'return !v.paused && v.currentTime > 0 && v.readyState > 2', 30)
    x = look(b)
    time.sleep(3)
    check('twitch: and its play button', r and look(b)['at'] > x['at'] + 2, f'after {time.time() - start - 3:.1f} s')


def drm():
    """What pages are told about protected films. Safari has FairPlay from macOS; there is none here. WebKit
    says yes to com.apple.fps all the same (it does not look whether the system has it); the request for a key is
    where it ends.
    """
    locked = '#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://nothing",KEYFORMAT="com.apple.streamingkeydelivery",KEYFORMATVERSIONS="1"\n#EXTINF:6,\na.ts\n#EXT-X-ENDLIST\n'
    b = Browser(
        ours(
            '<h3>What this browser says about protected films</h3><pre id=o></pre>',
            {'/locked.m3u8': ('application/vnd.apple.mpegurl', locked)},
        )
    )
    r = b.until('return location.protocol == "http:" && document.readyState == "complete"') and b.ask(
        '''const soon = p => Promise.race([p, new Promise(r => setTimeout(r, 4000, 'no answer in 4 s'))]), out = { secure: isSecureContext, eme: typeof navigator.requestMediaKeySystemAccess, old: typeof window.WebKitMediaKeys }, film = 'video/mp4; codecs="avc1.640028"', sound = 'audio/mp4; codecs="mp4a.40.2"';
        for (const k of ['com.apple.fps', 'com.apple.fps.1_0', 'com.apple.fps.2_0', 'com.apple.fps.3_0', 'com.widevine.alpha', 'com.microsoft.playready', 'org.w3.clearkey']) {
            const o = out[k] = {}; if (navigator.requestMediaKeySystemAccess) try { const a = await soon(navigator.requestMediaKeySystemAccess(k, [{ initDataTypes: ['cenc', 'sinf', 'skd', 'keyids'], videoCapabilities: [{ contentType: film }], audioCapabilities: [{ contentType: sound }] }])); o.access = typeof a == 'string' ? a : 'given'; if (typeof a != 'string') try { const m = await soon(a.createMediaKeys()); o.keys = typeof m == 'string' ? m : 'made';
                if (typeof m != 'string') try { const id = new TextEncoder().encode(k.includes('clearkey') ? '{"kids":["AAAAAAAAAAAAAAAAAAAAAA"]}' : 'skd://nothing'), s = m.createSession(), said = new Promise(r => s.onmessage = e => r('asks for ' + e.messageType)); const x = await soon(s.generateRequest(k.includes('clearkey') ? 'keyids' : 'skd', id)); o.request = x || await soon(said) } catch (e) { o.request = e.name + ': ' + e.message } } catch (e) { o.keys = e.name } } catch (e) { o.access = e.name + ': ' + e.message }
            if (window.WebKitMediaKeys) o.old = WebKitMediaKeys.isTypeSupported(k, 'video/mp4');
            try { const m = await soon(navigator.mediaCapabilities.decodingInfo({ type: 'media-source', video: { contentType: film, width: 1280, height: 720, bitrate: 3e6, framerate: 30 }, keySystemConfiguration: { keySystem: k } })); o.capabilities = typeof m == 'string' ? m : m.supported } catch (e) { o.capabilities = e.name }
        }
        const v = document.createElement('video'); v.src = '/locked.m3u8'; document.body.append(v); out.locked = await Promise.race([new Promise(r => v.onerror = () => r([v.error.code, v.error.message])), new Promise(r => setTimeout(r, 12000, 'nothing happened'))]); return document.getElementById('o').textContent = JSON.stringify(out, null, 1)''',
        100,
    )
    print('' if isinstance(r, str) else r)
    r = json.loads(r) if isinstance(r, str) else None
    time.sleep(3)
    b.shot('drm')
    print(json.dumps(r, indent=1))
    check('pages get an answer', r)
    names = [k for k in r if '.' in k] if r else []
    check(
        'no key for a real film is asked for',
        r and not any('asks' in str(r[k].get('request')) for k in names if 'clearkey' not in k),
        {k: r[k].get('request', r[k]['access']) for k in names} if r else '',
    )
    check(
        'a stream that needs FairPlay ends with an error',
        r and isinstance(r['locked'], list) and r['locked'][0] == 4,
        r and r['locked'],
    )


def playready(player='dash'):
    """A protected film of Microsoft's public test site, with its licence server, through an ordinary player.
    Nobody can look at the picture from outside, so this looks at the clock and at what Windows' player says.
    """
    film, keys = (
        'https://test.playready.microsoft.com/media/profficialsite/tearsofsteel_4k.ism/manifest.mpd',
        'https://test.playready.microsoft.com/service/rightsmanager.asmx?cfg=(persist:false,sl:150)',
    )
    start = {
        'dash': '<script src="https://cdn.jsdelivr.net/npm/dashjs@4.7.4/dist/dash.all.min.js"></script><script>const p = dashjs.MediaPlayer().create(); p.initialize(v, FILM, true); p.setProtectionData({ "com.microsoft.playready": { serverURL: KEYS } }); p.on("error", e => said.push(JSON.stringify(e.error || e).slice(0, 300))); p.on("public_keySessionCreated", e => said.push("session")); window.player = p</script>',
        'shaka': '<script src="https://cdn.jsdelivr.net/npm/shaka-player@4.12.6/dist/shaka-player.compiled.js"></script><script>shaka.polyfill.installAll(); const p = new shaka.Player(); p.addEventListener("error", e => said.push(e.detail.code + " " + e.detail.message)); (async () => { await p.attach(v); p.configure({ drm: { servers: { "com.microsoft.playready": KEYS } } }); await p.load(FILM) })().catch(e => said.push(e.code + " " + e.message)); window.player = p</script>',
    }
    # The same locked pictures with another film's sound, which has no lock: as many film services do it. One
    # quality: dash.js leaves out a piece now and then while it changes it
    if player == 'opensound':
        sound = '<AdaptationSet mimeType="audio/mp4" contentType="audio"><BaseURL>https://dash.akamaized.net/akamai/bbb_30fps/</BaseURL><SegmentTemplate duration="192512" timescale="48000" media="$RepresentationID$/$RepresentationID$_$Number$.m4a" startNumber="1" initialization="$RepresentationID$/$RepresentationID$_0.m4a"/><Representation id="bbb_a64k" codecs="mp4a.40.5" bandwidth="67071" audioSamplingRate="48000"/></AdaptationSet></Period></MPD>'
        change = "fetch(FILM).then(r => r.text()).then(m => p.attachSource(URL.createObjectURL(new Blob([(m.slice(0, m.indexOf('<AdaptationSet id=\"2\"')) + SOUND).replace('<Period>', '<BaseURL>' + FILM.replace('manifest.mpd', '') + '</BaseURL><Period>')], { type: 'application/dash+xml' })))).catch(e => said.push(String(e)))".replace(
            'SOUND', json.dumps(sound).replace('</', '<\\/')
        )
        start[player] = (
            start['dash']
            .replace(
                'p.initialize(v, FILM, true)',
                'p.updateSettings({ streaming: { abr: { autoSwitchBitrate: { video: false }, initialBitrate: { video: 2500 } } } }); p.initialize(v, null, true)',
            )
            .replace('window.player = p', 'window.player = p; ' + change)
        )
    start = start[player]
    log = os.environ.setdefault('CIDER_FILM_LOG', str(build / (option['--instance'] + '-film.log')))
    open(log, 'w').close()
    b = Browser(
        ours(
            '<video controls autoplay width=960 height=400 style="background:#000"></video><script>window.said = []; const v = document.querySelector("video"); v.addEventListener("encrypted", e => said.push("encrypted " + e.initDataType + " " + e.initData.byteLength)); v.addEventListener("error", () => said.push(v.error.message)); window.cuts = []; const stop = SourceBuffer.prototype.abort; SourceBuffer.prototype.abort = function () { if (this.updating) cuts.push([Math.round(performance.now()), Math.round(v.currentTime), this.buffered.length && this.buffered.end(this.buffered.length - 1)]); return stop.call(this) };</script>'
            + start.replace('FILM', json.dumps(film)).replace('KEYS', json.dumps(keys))
        )
    )
    t = time.time()
    r = b.until(
        'const v = document.querySelector("video"); v.muted = false; if (v.paused && v.readyState > 2) await v.play(); return v.mediaKeys && v.readyState > 2 && v.currentTime > 0 && [v.videoWidth, v.videoHeight, String(v.duration), v.currentTime]',
        25,
    )
    more = b.ask(
        'const v = document.querySelector("video"); return { said, keys: !!v.mediaKeys, state: v.readyState, network: v.networkState, at: v.currentTime, paused: v.paused, buffered: v.buffered.length && v.buffered.end(0) }'
    )
    if not check(f'playready with {player}: a protected film starts', r, r or more):
        b.shot('playready')
        return
    print(f'       after {time.time() - t:.1f} s', more)
    if os.environ.get('CIDER_FILM_TEST'):
        place(b)
        return
    if os.environ.get('CIDER_JUMPS_ONLY'):
        hurried(b)
        return
    time.sleep(3)
    x = look(b)
    time.sleep(10)
    y = look(b)
    check(
        'it keeps up with the clock',
        abs((y['now'] - x['now']) - (y['at'] - x['at'])) < 0.3,
        f"{y['at'] - x['at']:.2f} s of film in {y['now'] - x['now']:.2f} s, {y['total'] - x['total']} pictures, {y['dropped'] - x['dropped']} dropped",
    )
    r = b.ask(
        "const v = document.querySelector('video'), c = document.createElement('canvas'); c.width = 64; c.height = 36; const g = c.getContext('2d'); try { g.drawImage(v, 0, 0, 64, 36); return Math.max(...g.getImageData(0, 0, 64, 36).data.filter((_, i) => i % 4 < 3)) } catch (e) { return e.name }"
    )
    check('a page that draws the film gets no picture', r in (0, 'SecurityError'), r)
    check('and hears of new pictures', y['seen'] > x['seen'] + 100, y['seen'] - x['seen'])
    controls(b)
    bad = [l for l in open(log, errors='replace') if 'frozen' in l or 'stands still' in l]
    hurried(b)
    check("Windows' player never stood still or froze", not bad, bad)
    print('       ', b.ask('return [...new Set(said)]'))


def place(b):
    """Where the film is in the window. With CIDER_FILM_TEST cider shows plain green instead, so this never
    looks at a film. The page's own things have to stay in front of it.
    """
    h = b.a.windows()[0]
    _, _, W, H = client(h)

    def green():
        bits = ctypes.c_void_p()
        dc = gdi.CreateCompatibleDC(None)
        m = gdi.CreateDIBSection(
            dc, struct.pack('<IiiHHIIiiII', 40, W, -H, 1, 32, 0, 0, 0, 0, 0, 0), 0, ctypes.byref(bits), None, 0
        )
        gdi.SelectObject(dc, m)
        user.PrintWindow(h, dc, 3)
        gdi.GdiFlush()
        d = ctypes.string_at(bits.value, W * H * 4)
        gdi.DeleteObject(m)
        gdi.DeleteDC(dc)

        def on(x, y):
            return d[(y * W + x) * 4 : (y * W + x) * 4 + 3] == b'\x40\xa0\x00'

        rows = [y for y in range(H) if sum(on(x, y) for x in range(0, W, 8)) > 8]
        mid = rows[len(rows) // 2] if rows else 0
        cols = [x for x in range(W) if on(x, mid)]
        return (cols[0], rows[0], cols[-1] + 1, rows[-1] + 1, on) if rows and cols else None

    def want():
        r = b.ask(
            "const v = document.querySelector('video'), r = v.getBoundingClientRect(), k = Math.min(r.width / v.videoWidth, r.height / v.videoHeight), w = v.videoWidth * k, h = v.videoHeight * k, x = r.left + (r.width - w) / 2, y = r.top + (r.height - h) / 2; return [x, y, x + w, y + h, innerHeight, devicePixelRatio]"
        )
        t = H - r[4] * r[5]
        return [round(r[0] * r[5]), round(r[1] * r[5] + t), round(r[2] * r[5]), round(r[3] * r[5] + t)]

    def fits(name):
        time.sleep(0.5)
        t = time.time()

        def right(g, w):
            return g and all(abs(a - c) <= 2 for a, c in zip(g, w))

        g, w = green(), want()
        while not right(g, w) and time.time() < t + 5:
            time.sleep(0.3)
            g, w = green(), want()
        check(name, right(g, w), f'{g and g[:4]}, the page says {w}, after {time.time() - t + 0.5:.1f} s')
        return g

    b.ask("document.querySelector('video').controls = false")
    b.shot('place')
    fits('the film is where the page has it')
    b.ask(
        "const v = document.querySelector('video'); v.style.cssText = 'position:absolute;left:120px;top:90px;width:480px;height:270px;background:#000'"
    )
    fits('and moves with it')
    b.ask(
        "const d = document.createElement('div'); d.id = 'front'; d.style.cssText = 'position:absolute;left:300px;top:180px;width:100px;height:60px;background:#f00;z-index:9'; document.body.append(d)"
    )
    g = fits('a box of the page in front of it')
    x, y = want()[0] + 230, want()[1] + 121
    b.shot('place-front')
    check('is in front', g and not g[4](x, y), (x, y))
    b.ask(
        "document.getElementById('front').remove(); document.querySelector('video').style.cssText = 'background:#000'"
    )
    fits('and gone again')
    b.ask("document.querySelector('video').style.display = 'none'")
    time.sleep(1)
    check('no film without its element', not green())
    b.ask("document.querySelector('video').style.display = ''")
    fits('and back')
    small = client(h)[2:]
    b.ask("await document.querySelector('video').requestFullscreen()", 10)
    time.sleep(2.5)
    h = b.a.windows()[0]
    _, _, W, H = client(h)
    check('full screen', b.ask("return !!document.fullscreenElement"), (W, H))
    fits('the film fills it')
    b.ask("await document.exitFullscreen()", 10)
    time.sleep(2.5)
    h = b.a.windows()[0]
    _, _, W, H = client(h)
    check(
        'and back in the window',
        (W, H) == tuple(small)
        and b.ask("return !document.fullscreenElement && document.querySelector('video').currentTime > 0"),
        (W, H),
    )
    fits('at its place')


def keys():
    """Film players keep their talk with the service in WebCrypto, with keys that no script can read, and put
    those into IndexedDB. The page here is http://127.0.0.1, which counts as safe.
    """
    b = Browser(ours('<title>keys</title>'))
    r = b.until('return location.protocol == "http:" && document.readyState == "complete"') and b.ask(
        """const S = crypto.subtle, data = new TextEncoder().encode('a film'), store = await new Promise((yes, no) => { const r = indexedDB.open('keys' + Date.now(), 1); r.onupgradeneeded = () => r.result.createObjectStore('k'); r.onsuccess = () => yes(r.result); r.onerror = () => no(r.error) });
        const kept = k => new Promise((yes, no) => { const t = store.transaction('k', 'readwrite'), o = t.objectStore('k'); o.put(k, 1); const g = o.get(1); t.oncomplete = () => yes(g.result); t.onabort = t.onerror = () => no(t.error) }), same = d => new TextDecoder().decode(d) === 'a film', out = {};
        const what = async (name, f) => { try { out[name] = await f() } catch (e) { out[name] = String(e) } }, rsa = { modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' };
        await what('AES', async () => { const k = await kept(await S.generateKey({ name: 'AES-CBC', length: 128 }, false, ['encrypt', 'decrypt'])), iv = new Uint8Array(16); return !k.extractable && same(await S.decrypt({ name: 'AES-CBC', iv }, k, await S.encrypt({ name: 'AES-CBC', iv }, k, data))) });
        await what('HMAC', async () => { const k = await kept(await S.generateKey({ name: 'HMAC', hash: 'SHA-256' }, false, ['sign', 'verify'])); return S.verify('HMAC', k, await S.sign('HMAC', k, data), data) });
        await what('RSA', async () => { const k = await S.generateKey({ name: 'RSA-OAEP', ...rsa }, false, ['encrypt', 'decrypt']), p = await kept(k.privateKey); return same(await S.decrypt({ name: 'RSA-OAEP' }, p, await S.encrypt({ name: 'RSA-OAEP' }, k.publicKey, data))) });
        await what('RSA signature', async () => { const k = await S.generateKey({ name: 'RSASSA-PKCS1-v1_5', ...rsa }, false, ['sign', 'verify']), p = await kept(k.privateKey), s = await S.sign('RSASSA-PKCS1-v1_5', p, data); return await S.verify('RSASSA-PKCS1-v1_5', k.publicKey, s, data) && !await S.verify('RSASSA-PKCS1-v1_5', k.publicKey, s, new Uint8Array(3)) });
        return out""",
        40,
    )
    for n in ('AES', 'HMAC', 'RSA', 'RSA signature'):
        check(
            f'{n}: a kept key still works',
            isinstance(r, dict) and r.get(n) is True,
            r.get(n) if isinstance(r, dict) else r,
        )


def begin(url=''):
    """The first ten seconds of a film: when nothing new was on the screen, and what the page did then."""
    b = Browser(url or 'https://www.youtube.com/watch?v=' + option['--video'])
    said = b.until(
        '''if (window.t0) return window.v0 ? 1 : 0; window.t0 = 1; window.log = []; const T = () => performance.timeOrigin + performance.now(), say = x => log.push([T(), x]); { const o = SourceBuffer.prototype.appendBuffer; const has = b => { try { return [...Array(b.buffered.length)].map((_, i) => b.buffered.start(i).toFixed(2) + '-' + b.buffered.end(i).toFixed(2)).join() } catch (e) { return '' } }; SourceBuffer.prototype.appendBuffer = function (d) { if (!this.tied) { this.tied = 1; const b = this; b.addEventListener('updateend', () => say('appended, has ' + has(b))) } say('append ' + d.byteLength); return o.call(this, d) } } let last = T(); const tick = () => { const t = T(); if (t - last > 90) say('page busy ' + Math.round(t - last)); last = t; requestAnimationFrame(tick) }; requestAnimationFrame(tick);
      const tie = v => { if (v.tied) return; v.tied = 1; window.v0 = v; for (const e of ['play', 'pause', 'playing', 'waiting', 'seeking', 'seeked', 'loadeddata', 'emptied', 'ratechange', 'resize']) v.addEventListener(e, () => say(e + ' at ' + v.currentTime.toFixed(2))); let was = 0; const f = now => { const t = T(); if (was && t - was > 90) say('film: no picture for ' + Math.round(t - was)); was = t; v.requestVideoFrameCallback(f) }; v.requestVideoFrameCallback(f);
        let n = v.parentNode, r = ''; const look = () => { if (v.parentNode !== n) { n = v.parentNode; say('film moved to ' + (n && (n.id || n.className))) } const q = v.getBoundingClientRect(), s = [q.left, q.top, q.width, q.height].map(Math.round) + ''; if (s !== r) say('film at ' + (r = s)); setTimeout(look, 4) }; look() };
      new MutationObserver(m => { for (const x of m) for (const [w, l] of [['in', x.addedNodes], ['out', x.removedNodes]]) for (const y of l) if (y.nodeName === 'VIDEO' || y.querySelector && y.querySelector('video')) say(w + ': ' + y.nodeName + '.' + (y.id || y.className)) ; document.querySelectorAll('video').forEach(tie) }).observe(document, { childList: true, subtree: true }); document.querySelectorAll('video').forEach(tie); return 0''',
        40,
    )
    if not check('there is a film', said):
        return
    h = b.a.windows()[0]
    _, _, W, H = client(h)
    bits = ctypes.c_void_p()
    dc = gdi.CreateCompatibleDC(None)
    m = gdi.CreateDIBSection(
        dc, struct.pack('<IiiHHIIiiII', 40, W, -H, 1, 32, 0, 0, 0, 0, 0, 0), 0, ctypes.byref(bits), None, 0
    )
    gdi.SelectObject(dc, m)
    last = None
    seen = []
    end = time.time() + float(os.environ.get('CIDER_SECONDS', 7))
    while time.time() < end:
        user.PrintWindow(h, dc, 3)
        gdi.GdiFlush()
        now = time.time() * 1000
        v = [ctypes.string_at(bits.value + ((H * i // 40) * W + W // 6) * 4, W // 3 * 4) for i in range(10, 26)]
        if v != last:
            seen.append((now, len(set(v)) == 1 and v[0][:4].hex()))
            last = v
            if option['--shots'] and seen[-1][1] and len(seen) > 20:
                head = struct.pack(
                    '<2sIIIIiiHHIIiiII', b'BM', 54 + W * H * 4, 0, 54, 40, W, -H, 1, 32, 0, 0, 0, 0, 0, 0
                )
                pathlib.Path(option['--shots'], f'begin-{len(seen)}.bmp').write_bytes(
                    head + ctypes.string_at(bits, W * H * 4)
                )
    x = b.ask('return [log, window.v0.currentTime, window.v0.paused]')
    lines = [(t, s) for t, s in x[0]] + [
        (p, f'SCREEN: nothing new for {q - p:.0f} ms' + (f', one colour, {c}' if c else ''))
        for (p, c), (q, _) in zip(seen, seen[1:])
        if q - p > 120
    ]
    lines.sort()
    zero = next((t for t, s in lines if s.startswith('playing')), lines[0][0])
    print(f'zero {zero:.0f}')
    for t, s in lines:
        print(f'{t - zero:8.0f}  {s}')
    print('at', x[1], 'paused' if x[2] else 'playing')
    b.shot('begin')


def moved():
    """A page that puts a playing film elsewhere and is then busy, as YouTube is soon after the start: the
    picture must stay. A film the page takes away must go at once.
    """
    b = Browser(
        ours(
            '<div id=a><div id=player style="width:960px;height:540px"><video controls autoplay width=960 height=540></video></div></div><div id=b></div><script src="https://cdn.jsdelivr.net/npm/hls.js@1.6.13/dist/hls.min.js"></script><script>const h = new Hls(); h.on(Hls.Events.MANIFEST_PARSED, () => document.querySelector("video").play()); h.loadSource('
            + json.dumps(STREAMS['recorded'])
            + '); h.attachMedia(document.querySelector("video"))</script>'
        )
    )
    if not check(
        'a film starts',
        b.until(
            FILM + 'v.muted = false; if (v.paused) await v.play(); return v.readyState > 2 && v.currentTime > 1', 60
        ),
    ):
        return
    time.sleep(2)
    h = b.a.windows()[0]
    _, _, W, H = client(h)
    bits = ctypes.c_void_p()
    dc = gdi.CreateCompatibleDC(None)
    m = gdi.CreateDIBSection(
        dc, struct.pack('<IiiHHIIiiII', 40, W, -H, 1, 32, 0, 0, 0, 0, 0, 0), 0, ctypes.byref(bits), None, 0
    )
    gdi.SelectObject(dc, m)

    def look(seconds):  # [(ms, whether only the page's ground is where the film was)]
        out = []
        start = time.time()
        while (now := time.time() - start) < seconds:
            user.PrintWindow(h, dc, 3)
            gdi.GdiFlush()
            v = {ctypes.string_at(bits.value + ((H * i // 40) * W + 100) * 4, 1200) for i in range(12, 22)}
            out.append((now * 1000, v == {b'\x44\x33\x22\xff' * 300}))
        return out

    def empty(seen):
        return sum(q - p for (p, one), (q, _) in zip(seen, seen[1:]) if one)

    def go(script):
        return b.ask('setTimeout(() => {' + script + '}, 300)')

    for i, (name, script) in enumerate(
        (
            ('moved', '(document.querySelector("#a > #player") ? b : a).append(player);'),
            (
                'taken out and put back',
                'const p = player, to = p.parentNode; p.remove(); document.body.offsetHeight; to.append(p);',
            ),
            (
                'hidden and shown',
                'player.style.display = "none"; document.body.offsetHeight; player.style.display = "";',
            ),
            (
                'away for a moment',
                'player.style.display = "none"; requestAnimationFrame(() => setTimeout(() => { player.style.display = ""; const t = performance.now(); while (performance.now() - t < 1200); }, 0));',
            ),
            ('moved again', '(document.querySelector("#a > #player") ? b : a).append(player);'),
        )
    ):
        go(
            script
            + 'const v = document.querySelector("video"); v.play(); requestAnimationFrame(() => setTimeout(() => { const t = performance.now(); while (performance.now() - t < 1200); }, 0))'
        )
        s = look(3)
        check(f'{name}: the picture stays', empty(s) < 60, f'{empty(s):.0f} ms without')
        if option['--shots']:
            b.shot(f'moved-{i}')
        r = b.ask(
            'const v = document.querySelector("video"), t = v.currentTime; await new Promise(r => setTimeout(r, 1000)); return [v.currentTime - t, v.paused]'
        )
        check('and it plays', isinstance(r, list) and r[0] > 0.8, r)
        s = look(1)
        check('and nothing covers it', not empty(s))
    for name, script, back in (
        ('hidden', 'player.style.display = "none"', 'player.style.display = ""'),
        (
            'paused and taken out',
            'window.p = player; p.remove()',
            'b.append(p); document.querySelector("video").play()',
        ),
        (
            'hidden while it plays on, the page busy',
            'player.style.display = "none"; requestAnimationFrame(() => setTimeout(() => { const t = performance.now(); while (performance.now() - t < 500); }, 0))',
            'player.style.display = ""',
        ),
    ):
        t = time.time()
        go(script)
        off = (time.time() - t) * 1000
        s = look(2)
        gone = next((p for p, one in s if one), 9999)
        check(f'{name}: it goes', gone < 900 and s[-1][1], f'{gone + off - 300:.0f} ms')
        b.shot('gone')
        go(back)
        time.sleep(1.5)
        s = look(0.5)
        check('and comes back', not s[-1][1])


commands = {
    'moved': moved,
    'begin': begin,
    'playready': playready,
    'keys': keys,
    'youtube': youtube,
    'page': page,
    'hls': hls,
    'faults': faults,
    'hlsjs': hlsjs,
    'twitch': twitch,
    'drm': drm,
}
if __name__ == '__main__':
    for a in args:
        name, _, v = a.partition(':')
        print('==', a, flush=True)
        commands[name](*([v] if v else []))
    print(f'{sum(ok)} of {len(ok)} passed')
    sys.exit(not ok or not all(ok))
