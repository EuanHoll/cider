"""Calls between browsers (WebRTC) in Safari, without the internet: this computer talks to itself.

python native/tests/webrtc.py [--env NAME=VALUE] [part...]   default: all; different parts can run side by side

page      two ends in one page
pages     two pages
relay     all through a TURN server of the test's own
capture   the user's question, picture, tone
choosing  devices, pulled out
refused   frames, none
sharing   a window, a screen
window    Windows' real pictures, of a window of the test's own
call      camera and microphone through a connection
leaving   two calls at once, closed windows

No real camera or microphone is ever opened: a program with CIDER_BACKGROUND, which every test's is, has only
the stand-ins of the file named by CIDER_CAPTURE (native/src/capture.cpp).
"""

import atexit
import http.server
import os
import pathlib
import sys
import tempfile
import threading
import time

here = pathlib.Path(__file__).resolve().parent
(here.parent.parent / 'build/shots').mkdir(parents=True, exist_ok=True)
args = sys.argv[1:]
env = []
while args and args[0] == '--env':
    env.append(args[1])
    args = args[2:]
standins = pathlib.Path(tempfile.gettempdir()) / f'webrtc-devices-{os.getpid()}.txt'
os.environ['CIDER_CAPTURE'] = str(standins)
atexit.register(lambda: standins.unlink(missing_ok=True))
own = 'webrtc-' + (pathlib.Path(args[0]).stem if args else 'all')
env.append('SOW_UI=' + own)
CAMERA, CAMERA2, MIC, MIC2 = (
    'camera;cam-1;Bars Camera;200',
    'camera;cam-2;Second Camera;64',
    'microphone;mic-1;Tone Microphone;440',
    'microphone;mic-2;High Microphone;880',
)
SCREEN, WINDOW = 'screen;1;Some Screen;200', 'window;2;Some Window;64'


def devices(*lines):
    t = standins.with_suffix('.new')
    t.write_text('\n'.join(lines), encoding='utf8')
    os.replace(t, standins)


devices()
# What both ends of a call need. `sound` is a tone of WebAudio's, `picture` a canvas that changes its colour;
# nothing of this computer is opened.
PAGE = '''<!doctype html><meta charset=utf8><title>call</title><body style="margin:0;background:#eee"><script>
window.log = []; const until = async (f, ms = 15000) => { const t = performance.now(); for (;;) { const r = await f(); if (r) return r; if (performance.now() - t > ms) return null; await new Promise(r => setTimeout(r, 50)) } }
function picture(w = 640, h = 360, rate = 30) { const c = document.createElement('canvas'); c.width = w; c.height = h; const g = c.getContext('2d'); let n = 0; const draw = () => { n++; g.fillStyle = `rgb(200,${n % 2 ? 40 : 60},30)`; g.fillRect(0, 0, w / 2, h); g.fillStyle = '#1040d0'; g.fillRect(w / 2, 0, w / 2, h); g.fillStyle = '#fff'; g.fillRect(n * 7 % w, h / 2, 20, 20) }; draw(); setInterval(draw, 1000 / rate); return c.captureStream(rate) }
let audio; function sound(hz = 600) { audio ||= new AudioContext(); audio.resume(); const o = audio.createOscillator(), d = audio.createMediaStreamDestination(); o.frequency.value = hz; o.connect(d); o.start(); return d.stream }
async function hears(stream, hz = 600, ms = 12000) { audio ||= new AudioContext(); audio.resume(); const a = audio.createAnalyser(); a.fftSize = 2048; audio.createMediaStreamSource(stream).connect(a); const d = new Float32Array(a.frequencyBinCount); let r; await until(() => { a.getFloatFrequencyData(d); const top = d.reduce((m, x, i) => x > d[m] ? i : m, 0); r = [Math.round(top * audio.sampleRate / a.fftSize), Math.round(d[top])]; return Math.abs(r[0] - hz) < 40 && r[1] > -60 }, ms); return r }
function sees(v) { const c = document.createElement('canvas'); c.width = 64; c.height = 36; const g = c.getContext('2d', { willReadFrequently: true }); g.drawImage(v, 0, 0, 64, 36); return [[...g.getImageData(8, 4, 1, 1).data], [...g.getImageData(56, 4, 1, 1).data]] }
const right = p => p[0][0] > 150 && p[0][2] < 90 && p[1][2] > 150 && p[1][0] < 90;
async function rate(pc) { const n = async () => { let r = {}; for (const s of (await pc.getStats()).values()) if (s.type == 'inbound-rtp') r[s.kind] = s; return r }; const a = await n(); await new Promise(r => setTimeout(r, 3000)); const b = await n(); return { pictures: ((b.video?.framesDecoded || 0) - (a.video?.framesDecoded || 0)) / 3, size: b.video && b.video.frameWidth + 'x' + b.video.frameHeight, sound: ((b.audio?.packetsReceived || 0) - (a.audio?.packetsReceived || 0)) / 3, lost: [b.video?.packetsLost, b.audio?.packetsLost], decoder: b.video?.decoderImplementation } }
const put = (k, v) => fetch('/box/' + k, { method: 'POST', body: JSON.stringify(v) }), take = async k => await until(async () => { const t = await (await fetch('/box/' + k)).text(); return t && JSON.parse(t) }, 30000);
// One of two pages in a call, each in a window: the first sends sound, the second sends a picture and sound. Both send text, and the second a heap of data.
async function far(first) {
    const pc = window.pc = new RTCPeerConnection, out = { heap: 0 }, gathered = () => until(() => pc.iceGatheringState == 'complete', 4000), tracks = {}; pc.ontrack = e => tracks[e.track.kind] = e.track; let c; const said = [];
    const s = sound(first ? 600 : 1000); pc.addTrack(s.getAudioTracks()[0], s); const heap = new Uint8Array(16384), hear = c => { c.binaryType = 'arraybuffer'; c.onmessage = e => { if (typeof e.data == 'string') said.push(e.data); else if ((out.heap += e.data.byteLength) == 8 << 20) c.send('all') } };
    if (first) { hear(c = pc.createDataChannel('talk')); pc.addTransceiver('video', { direction: 'recvonly' }); await pc.setLocalDescription(); await gathered(); await put('offer', pc.localDescription); await pc.setRemoteDescription(await take('answer')) }
    else { const p = picture(); const has = new Promise(r => pc.ondatachannel = e => { hear(e.channel); r(e.channel) }); await pc.setRemoteDescription(await take('offer')); pc.addTrack(p.getVideoTracks()[0], p); await pc.setLocalDescription(); await gathered(); await put('answer', pc.localDescription); c = await has }
    await until(() => c.readyState == 'open'); c.send(first ? 'from the first' : 'from the second'); await until(() => said.length); out.said = said[0]; out.state = pc.connectionState; out.heard = await hears(new MediaStream([tracks.audio]), first ? 1000 : 600);
    if (first) { const v = document.createElement('video'); v.muted = v.playsInline = true; v.srcObject = new MediaStream([tracks.video]); document.body.append(v); v.play(); await until(() => v.videoWidth && right(sees(v)), 8000); out.seen = sees(v); out.rate = (await rate(pc)).video; await until(() => out.heap == 8 << 20, 20000) }
    else { const t = performance.now(); for (let i = 0; i < 512; i++) { while (c.bufferedAmount > 1 << 20) await new Promise(r => setTimeout(r, 5)); c.send(heap) } await until(() => said.includes('all'), 20000); out.speed = Math.round(8 / (performance.now() - t) * 1000 * 10) / 10 }
    await put(first ? 'one' : 'two', out);
}
if (location.search == '?frame') navigator.mediaDevices.getUserMedia({ video: true, audio: true }).then(() => 'yes', e => e.name).then(r => parent.postMessage(r, '*'));
</script>'''
import json


class H(http.server.BaseHTTPRequestHandler):
    box = {}  # what the two pages tell each other

    def do_GET(self):
        if not self.path.startswith('/box'):
            self.give(PAGE.encode(), 'text/html')
        else:
            self.give(self.box.get(self.path, b''), 'text/plain')

    def do_POST(self):
        self.box[self.path] = self.rfile.read(int(self.headers['Content-Length']))
        self.give(b'', 'text/plain')

    def give(self, b, kind):
        self.send_response(200)
        self.send_header('Content-Type', kind)
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Content-Length', str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def log_message(self, *a):
        pass


server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
threading.Thread(target=server.serve_forever, daemon=True).start()
home = f'http://localhost:{server.server_port}/'
sys.argv = ['stream.py', '--instance', own, '--shots', str(here.parent.parent / 'build/shots'), '--env', ' '.join(env)]
f = here / 'media/stream.py'
g = {'__file__': str(f), '__name__': 'stream'}
exec(compile(f.read_text(encoding='utf8'), str(f), 'exec'), g)
Browser = g['Browser']
ok = []


def check(name, good, more=''):
    ok.append(bool(good))
    print('ok    ' if good else 'FAILED', name, more, flush=True)
    return good


PAIR = '''const a = new RTCPeerConnection, b = new RTCPeerConnection, out = { said: [], candidates: [] }; window.pair = [a, b];
for (const [x, y] of [[a, b], [b, a]]) { x.onicecandidate = e => { if (e.candidate) { out.candidates.push(e.candidate.candidate); y.addIceCandidate(e.candidate) } }; x.oniceconnectionstatechange = () => out.said.push((x == a ? 'a ' : 'b ') + x.iceConnectionState) }
'''


def page(b):
    r = b.ask(
        PAIR
        + '''const c = a.createDataChannel('talk'); const got = new Promise(r => b.ondatachannel = e => e.channel.onmessage = m => { e.channel.send('and ' + m.data); r(m.data) }); const back = new Promise(r => c.onmessage = m => r(m.data)); c.onopen = () => c.send('hello');
await a.setLocalDescription(); await b.setRemoteDescription(a.localDescription); await b.setLocalDescription(); await a.setRemoteDescription(b.localDescription);
out.got = await Promise.race([got, new Promise(r => setTimeout(() => r('nothing'), 12000))]); out.back = await Promise.race([back, new Promise(r => setTimeout(() => r('nothing'), 1000))]); out.state = a.connectionState; return out''',
        25,
    )
    check('two ends in one page: text there and back', isinstance(r, dict) and r.get('back') == 'and hello', r)
    r = b.ask(
        '''const [a, b] = pair; const streams = new Promise(r => { const s = []; b.ontrack = e => { s.push(e.track); if (s.length == 2) r(s) } }); const p = picture(), s = sound(); a.addTrack(p.getVideoTracks()[0], p); a.addTrack(s.getAudioTracks()[0], s);
await a.setLocalDescription(); await b.setRemoteDescription(a.localDescription); await b.setLocalDescription(); await a.setRemoteDescription(b.localDescription); const tracks = await streams, v = document.createElement('video'); v.srcObject = new MediaStream(tracks); v.muted = true; v.playsInline = true; v.style.width = '320px'; document.body.append(v); v.play();
const out = {}; out.shown = !!await until(() => v.videoWidth && right(sees(v))); out.colours = sees(v); out.size = [v.videoWidth, v.videoHeight]; out.heard = await hears(new MediaStream(tracks.filter(t => t.kind == 'audio'))); out.rate = await rate(b); out.codecs = b.getReceivers().map(r => r.getParameters().codecs?.[0]?.mimeType); return out''',
        50,
    )
    check('a canvas as the picture', isinstance(r, dict) and r.get('shown'), r)
    check(
        'WebAudio as the sound',
        isinstance(r, dict) and r.get('heard') and abs(r['heard'][0] - 600) < 40 and r['heard'][1] > -60,
    )
    check(
        'pictures a second',
        isinstance(r, dict) and r.get('rate') and r['rate']['pictures'] > 12,
        r.get('rate') if isinstance(r, dict) else '',
    )


def safari(b, question, seconds=4):  # asks Safari itself (compat/uitest.m)
    tmp = here.parent / 'root/private/tmp'
    (tmp / f'sow-answer-{own}').unlink(missing_ok=True)
    (tmp / f'sow-ask-{own}.new').write_text(question + '\n', encoding='utf8')
    (tmp / f'sow-ask-{own}.new').replace(tmp / f'sow-ask-{own}')
    end = time.time() + seconds
    while time.time() < end:
        if (tmp / f'sow-answer-{own}').exists():
            time.sleep(0.05)
            return (tmp / f'sow-answer-{own}').read_text(encoding='utf8').strip()
        time.sleep(0.03)
    return ''


def press(b, text, seconds=8):  # a click, as a posted message, on the control that says `text`
    end = time.time() + seconds
    clicked = False
    tried = []
    while time.time() < end:
        # It slides down first
        r = safari(b, 'where ' + text).split()
        time.sleep(0.4)
        if clicked and not r:
            return True
        if r != safari(b, 'where ' + text).split():
            continue
        # windows may lie over each other: the question is the smallest
        for h in sorted(b.a.windows(), key=lambda h: (tried.count(h), client(h)[2])) if len(r) == 4 else []:
            dpi = user.GetDpiForWindow(h) / 96
            l, t, W, H = client(h)
            x, y = (round(int(q) * dpi) - o for q, o in zip(r, (l, t)))
            if 0 <= x < W and 0 <= y < H:
                for m, k in (0x200, 0), (0x201, 1), (0x202, 0):
                    user.PostMessageW(h, m, k, at(x, y))
                    time.sleep(0.05)
                clicked = True
                tried.append(h)
                break
    return clicked


used = pathlib.Path(str(standins) + '.log')
atexit.register(lambda: used.unlink(missing_ok=True))


def log():
    return used.read_text().split('\n')[:-1] if used.exists() else []


# What is in use now
def still():
    n = {}
    for what, i, *_ in map(str.split, log()):
        n[i] = n.get(i, 0) + (1 if what == 'open' else -1)
    return sorted(i for i, c in n.items() if c)


def free(seconds=3):
    end = time.time() + seconds
    while still() and time.time() < end:
        time.sleep(0.05)
    return not still()


# getUserMedia, with the user's answer to Safari's question; none: there may be no question
def ask_for(b, what, button, name='stream', seconds=12):
    b.ask(
        f"window.got = null; navigator.mediaDevices.getUserMedia({what}).then(s => {{ window.{name} = s; got = 'yes' }}, e => got = e.name); return 1"
    )
    asked = press(b, button, 6) if button else None
    r = b.until('return got', seconds)
    return r if asked is not False else f'{r}, but no question'


LOOK = """const v = document.createElement('video'); v.muted = v.playsInline = true; v.srcObject = new MediaStream(stream.getVideoTracks()); document.body.append(v); await v.play(); await until(() => v.videoWidth && v.currentTime > .2);
const n = v.getVideoPlaybackQuality().totalVideoFrames; await new Promise(r => setTimeout(r, 1500)); const c = document.createElement('canvas'); c.width = 80; c.height = 45; const g = c.getContext('2d'); g.drawImage(v, 0, 0, 80, 45); const s = stream.getVideoTracks()[0].getSettings();
const r = { size: v.videoWidth + 'x' + v.videoHeight, rate: (v.getVideoPlaybackQuality().totalVideoFrames - n) / 1.5, bars: [15, 45, 75].map(x => [...g.getImageData(x, 5, 1, 1).data].slice(0, 3)), settings: [s.width, s.height, s.frameRate], label: stream.getVideoTracks()[0].label }; v.remove(); return r"""


def capture_(b):
    devices(CAMERA, CAMERA2, MIC, MIC2)
    r = b.ask('return (await navigator.mediaDevices.enumerateDevices()).map(d => d.kind + d.label + d.deviceId)')
    check('before the question a page hears no names', r == ['audioinput', 'videoinput'], r)
    r = ask_for(b, '{ audio: true, video: true }', 'Don’t Allow')
    check('“Don’t Allow”: no camera, no microphone', r == 'NotAllowedError' and not log(), (r, log()))
    b.ask('location.reload()', 1)
    time.sleep(1)
    b.until('return document.title == "call" && document.readyState == "complete"', 30)
    r = ask_for(b, '{ audio: true, video: true }', 'Allow')
    check('“Allow”: both', r == 'yes', (r, log()))
    b.shot('capturing')
    print('      ', log())
    r = b.ask(LOOK)
    check('the camera\'s picture', isinstance(r, dict) and r.get('rate', 0) > 12, r)
    r = b.ask('return await hears(stream, 440, 6000)')
    check('the microphone\'s tone', isinstance(r, list) and abs(r[0] - 440) < 30 and r[1] > -60, r)
    r = b.ask('return (await navigator.mediaDevices.enumerateDevices()).map(d => d.label)')
    check(
        'now the names are told',
        isinstance(r, list) and {'Bars Camera', 'Second Camera', 'Tone Microphone', 'High Microphone'} <= set(r),
        r,
    )
    b.ask('stream.getTracks().forEach(t => t.stop()); return 1')
    check('stopped by the page: nothing is in use', free(6), still())


def fresh(b):
    b.ask('window.old = 1; setTimeout(() => location.reload(), 0); return 1')
    b.until('return !window.old && document.title == "call" && document.readyState == "complete"', 30)


def choosing(b):  # which device, one that is pulled out, a page that goes away
    devices(CAMERA, CAMERA2, MIC, MIC2)
    check('allowed', ask_for(b, '{ audio: true, video: true }', 'Allow') == 'yes', log())
    r = b.ask(
        "window.first = stream; window.all = await navigator.mediaDevices.enumerateDevices(); window.id = n => ({ deviceId: { exact: all.find(d => d.label == n).deviceId } }); return all.length"
    )
    r = ask_for(
        b, "{ audio: id('High Microphone'), video: { ...id('Second Camera'), width: 1280, height: 720 } }", None
    )
    print('      ', r, log())
    check(
        'another camera and microphone, without asking again',
        r == 'yes' and {'cam-2', 'mic-2'} <= set(still()),
        still(),
    )
    r = b.ask(LOOK)
    check(
        'the second camera at the size that was asked for',
        isinstance(r, dict)
        and r['size'] == '1280x720'
        and r['label'] == 'Second Camera'
        and r['rate'] > 12
        and r['bars'][2][0] > r['bars'][2][1],
        r,
    )
    r = b.ask('return await hears(stream, 880, 6000)')
    check('the second microphone', isinstance(r, list) and abs(r[0] - 880) < 40, r)
    b.ask(
        "window.stream2 = stream; window.stream = await navigator.mediaDevices.getUserMedia({ video: { ...id('Second Camera'), width: 640, height: 480 } }); return 1"
    )
    r = b.ask(LOOK)
    check(
        'the same camera twice, at another size',
        isinstance(r, dict) and r['size'] == '640x480' and r['rate'] > 12,
        (r, log()[-3:]),
    )
    b.ask(
        "window.said = []; navigator.mediaDevices.ondevicechange = () => said.push('change'); for (const t of [...stream2.getTracks(), ...stream.getTracks()]) t.onended = () => said.push('ended ' + t.kind); return 1"
    )
    devices(CAMERA, MIC)
    r = b.until("return said.includes('change') && said.filter(s => s.startsWith('ended')).length >= 3 && said", 12)
    check(
        'pulled out: the page hears it, its tracks end',
        r,
        r or b.ask('return [said, stream2.getTracks().map(t => t.readyState)]'),
    )
    r = b.ask(
        'return (await navigator.mediaDevices.enumerateDevices()).filter(d => /Second|High/.test(d.label)).length'
    )
    check('and they are gone from the list', r == 0, r)
    print('      ', still())
    b.ask("location.href = 'about:blank'", 1)
    check('the page goes away: nothing is in use', free(5), still())


def refused(b):  # who gets nothing, and what a page hears then
    devices()
    r = b.ask("return await navigator.mediaDevices.getUserMedia({ video: true }).then(() => 'yes', e => e.name)")
    check('no camera at all', r in ('NotFoundError', 'OverconstrainedError'), r)
    r = b.ask('return (await navigator.mediaDevices.enumerateDevices()).length')
    check('and an empty list', r == 0, r)
    devices(CAMERA, MIC, 'forbidden;camera')
    time.sleep(6)
    fresh(b)
    r = ask_for(b, '{ video: true }', None, seconds=6)
    check('forbidden in Windows\' settings', r == 'NotAllowedError' and not log(), (r, log()))
    devices(CAMERA, MIC)
    fresh(b)
    far = home.replace('localhost', '127.0.0.1')
    FRAME = (
        "const f = document.createElement('iframe'); %s f.src = '"
        + far
        + "?frame'; const said = new Promise(r => onmessage = e => r(e.data)); document.body.append(f); return await Promise.race([said, new Promise(r => setTimeout(() => r('nothing'), 5000))])"
    )
    r = b.ask(FRAME % '')
    check(
        'a frame of another site, not allowed by the page',
        r == 'NotAllowedError' and not log() and len(b.a.windows()) == 1,
        (r, log()),
    )
    b.ask(
        'window.framed = null; (async () => { framed = await (async () => { '
        + FRAME % "f.allow = 'camera; microphone';"
        + ' })() })(); return 1'
    )
    asked = press(b, 'Don’t Allow', 6)
    r = b.until('return framed', 6)
    check(
        'one that the page allows still needs the user',
        asked and r == 'NotAllowedError' and not log(),
        (asked, r, log()),
    )
    r = b.ask(
        "return await navigator.mediaDevices.getDisplayMedia ? typeof navigator.mediaDevices.getDisplayMedia : 'none'"
    )
    print('       getDisplayMedia:', r)


# getDisplayMedia; the user's answer to Safari's question, and at once what they pick in Windows' list (the
# stand-in)
def share(b, button, seconds=12):
    b.ask(
        "window.got = null; navigator.mediaDevices.getDisplayMedia({ video: true }).then(s => { window.stream = s; got = 'yes' }, e => got = e.name); return 1"
    )
    asked = press(b, button, 8)
    r = b.until('return got', seconds)
    return r if asked else f'{r}, but no question'


def sharing(b):
    devices()
    r = share(b, 'Allow to Share Screen')
    check('nothing picked in the list', r == 'NotAllowedError' and not log(), (r, log()))
    devices(SCREEN, WINDOW)
    r = share(b, 'Don’t Allow')
    check('“Don’t Allow”: nothing is looked at', r == 'NotAllowedError' and not log(), (r, log()))
    r = share(b, 'Allow to Share Screen')
    s = b.ask('return stream.getVideoTracks()[0].getSettings().displaySurface') if r == 'yes' else ''
    check('a screen', r == 'yes' and s == 'monitor' and still() == ['1'], (r, s, log()))
    r = b.ask(LOOK)
    check(
        'its picture',
        isinstance(r, dict) and r['size'] == '1280x800' and r['rate'] > 12 and r['bars'][2][2] > r['bars'][0][2] + 60,
        r,
    )
    b.shot('sharing')
    b.ask('stream.getTracks().forEach(t => t.stop()); return 1')
    check('stopped by the page', free(5), still())
    r = share(b, 'Allow to Share Window')
    s = b.ask('return stream.getVideoTracks()[0].getSettings().displaySurface') if r == 'yes' else ''
    check('a window', r == 'yes' and s == 'window' and still() == ['2'], (r, s, log()))
    b.ask("window.over = 0; stream.getVideoTracks()[0].onended = () => over = 1; return 1")
    devices(SCREEN)
    check('the window is closed: the page hears it', b.until('return over', 8), still())
    check('and nothing is looked at', free(3), still())
    r = share(b, 'Allow to Share Screen')
    b.ask("location.href = 'about:blank'", 1)
    check('the page goes away', r == 'yes' and free(5), (r, still()))


def relay(b):  # both ends may only speak through a relay (TURN), as behind strict routers
    sys.path.insert(0, str(here / 'media'))
    import turn

    t = turn.Relay()
    SERVER = "{ urls: 'turn:127.0.0.1:%d?transport=%s', username: 'cider', credential: '%s' }"
    TALK = (
        "const how = { iceTransportPolicy: 'relay', iceServers: [%s] }; "
        + PAIR.replace('new RTCPeerConnection', 'new RTCPeerConnection(how)')
        + '''const heap = new Uint8Array(16384); let n = 0; const c = a.createDataChannel('talk'); const all = new Promise(r => b.ondatachannel = e => { e.channel.binaryType = 'arraybuffer'; e.channel.onmessage = m => { if ((n += m.data.byteLength) == 1 << 20) r('all') } });
c.onopen = () => { for (let i = 0; i < 64; i++) c.send(heap) }; await a.setLocalDescription(); await b.setRemoteDescription(a.localDescription); await b.setLocalDescription(); await a.setRemoteDescription(b.localDescription);
out.got = await Promise.race([all, new Promise(r => setTimeout(() => r('nothing'), %d))]); out.n = n; out.kinds = [...new Set(out.candidates.map(c => c.split(' ')[7]))]; delete out.candidates; a.close(); b.close(); return out'''
    )
    for how in 'udp', 'tcp':
        r = b.ask(TALK % (SERVER % (t.port, how, 'pass'), 15000), 25)
        check(
            f'through a relay over {how}',
            isinstance(r, dict) and r.get('got') == 'all' and r['kinds'] == ['relay'] and t.count[how] > 100,
            (r, t.count),
        )
    r = b.ask(TALK % (SERVER % (t.port, 'udp', 'wrong'), 3000), 25)
    check(
        'a wrong password gets no way through',
        isinstance(r, dict) and r.get('got') == 'nothing' and t.count['refused'] and not r['kinds'],
        (r, t.count),
    )


def window(b):  # the only part with Windows' own capture; it sees nothing but its own window
    import subprocess

    subprocess.run(
        ['cmd', '/c', str(here.parent / 'build.cmd'), 'screentest'], stdin=subprocess.DEVNULL, capture_output=True
    )
    r = subprocess.run([here.parent / 'build/screentest.exe'], capture_output=True, text=True, timeout=60).stdout.split(
        '\n'
    )
    if r[0] == 'can 0':
        return print('       this Windows cannot')

    def said(what):
        return next((l for l in r if l.startswith(what)), '')

    check(
        'Windows takes a window of another process as the owner of its list',
        said('owner').endswith(' 00000000'),
        said('owner'),
    )
    check(
        'pictures of a window',
        said('2 s').endswith('640x400, middle c8281e') and int(said('2 s').split()[2]) > 15,
        said('2 s'),
    )
    check('and when it has another size', said('larger').endswith('800x500, middle 1040d0'), said('larger'))
    check('closed: it ends', said('closed') == 'closed: ended', said('closed'))


def call(b):  # what a call with a camera is: both devices through a connection and back
    devices(CAMERA, MIC)
    check('allowed', ask_for(b, '{ audio: true, video: { width: 1280, height: 720 } }', 'Allow') == 'yes', log())
    r = b.ask(
        PAIR
        + """const streams = new Promise(r => { const s = []; b.ontrack = e => { s.push(e.track); if (s.length == 2) r(s) } }); for (const t of stream.getTracks()) a.addTrack(t, stream);
await a.setLocalDescription(); await b.setRemoteDescription(a.localDescription); await b.setLocalDescription(); await a.setRemoteDescription(b.localDescription); const tracks = await streams; window.stream = new MediaStream(tracks); out.heard = await hears(stream, 440); return out""",
        30,
    )
    check(
        'the microphone at the other end',
        isinstance(r, dict) and r.get('heard') and abs(r['heard'][0] - 440) < 30 and r['heard'][1] > -60,
        r,
    )
    print('       candidates:', isinstance(r, dict) and r.get('candidates'))
    time.sleep(3)
    r = b.ask(LOOK)
    q = b.ask('return await rate(pair[1])')
    check(
        'the camera at the other end',
        isinstance(r, dict) and r['rate'] > 12 and r['bars'][2][2] > r['bars'][0][2] + 60,
        (r, q),
    )
    b.shot('call')
    b.ask("location.href = 'about:blank'", 1)
    check('hung up: nothing is in use', free(5), still())


def leaving(b):  # two pages with the camera at once; what happens to it when one of them is closed, or dies
    import ctypes

    devices(CAMERA, MIC)
    second = home.replace('localhost', '127.0.0.1') + '?second'

    def ask(who, button, how='{ audio: true, video: true }'):
        return (
            b.ask(
                f"{who}window.got = null; navigator.mediaDevices.getUserMedia({how}).then(s => {{ window.stream = s; got = 'yes' }}, e => got = e.name); return 1"
            ),
            press(b, button, 6),
            b.until(who + 'return got', 8),
        )[2]

    def another():
        old = b.a.windows()
        b.ask("window.open('" + second + "', '_blank', 'noopener,width=700,height=500'); return 1")
        b.until(
            "//page ?second\nreturn window.pair === undefined && window.log && document.readyState == 'complete'", 20
        )
        return [h for h in b.a.windows() if h not in old]

    CALL = (
        PAIR.replace('window.pair = [a, b]', '(window.calls ||= []).push([a, b])')
        + '''const streams = new Promise(r => { const s = []; b.ontrack = e => { s.push(e.track); if (s.length == 2) r(s) } }); for (const t of stream.getTracks()) a.addTrack(t, stream);
await a.setLocalDescription(); await b.setRemoteDescription(a.localDescription); await b.setLocalDescription(); await a.setRemoteDescription(b.localDescription); await streams; return 1'''
    )

    def good(x):
        return isinstance(x, dict) and x['pictures'] > 12 and x['sound'] > 40

    def rates(who=''):
        return b.ask(who + 'return await Promise.all(calls.map(c => rate(c[1])))')

    check('one page has the camera', ask('', 'Allow') == 'yes', log())
    b.ask(CALL, 20)
    b.ask(CALL, 20)
    time.sleep(3)
    r = rates()
    check('two calls at once', isinstance(r, list) and len(r) == 2 and all(map(good, r)), r)
    b.ask("window.said = []; for (const t of stream.getTracks()) t.onmute = () => said.push(t.kind); return 1")
    w = another()
    check('a second page gets it', len(w) == 1 and ask('//page ?second\n', 'Allow') == 'yes', (w, log()))
    r = b.until('//page localhost\nreturn said.length == 2 && said', 6)
    check('and the first is silent from then on, as on a Mac: one page at a time', r, r)
    b.ask('//page ?second\n' + CALL, 20)
    time.sleep(3)
    r = rates('//page ?second\n')
    check('the second page\'s call', isinstance(r, list) and good(r[0]), r)
    user.PostMessageW(w[0], 0x10, 0, 0)
    end = time.time() + 5
    while w[0] in b.a.windows() and time.time() < end:
        time.sleep(0.05)
    b.ask('for (const c of calls) for (const p of c) p.close(); stream.getTracks().forEach(t => t.stop()); return 1')
    check('its window closed, the first page done: nothing is in use', w[0] not in b.a.windows() and free(5), still())
    w = another()
    check('a page with the camera', ask('//page ?second\n', 'Allow') == 'yes' and still(), log())
    user.PostMessageW(w[0], 0x10, 0, 0)
    check('its window is closed: nothing is in use', free(3), still())
    # all: WebKit keeps an empty one ready, and which is whose cannot be seen
    w = another()
    check('once more', ask('//page ?second\n', 'Allow') == 'yes' and still(), log())
    mine = [p for p in g['processes']() if p.startswith('WebContent')]
    for p in mine:
        h = g['k32'].OpenProcess(1, False, int(p.rsplit('-', 1)[1]))
        g['k32'].TerminateProcess(ctypes.c_void_p(h), 1)
    check('the page\'s process dies: nothing is in use', mine and free(5), (mine, still()))


def pages(b):  # two pages, each in a process and a window of its own
    H.box.clear()
    second = home.replace('localhost', '127.0.0.1') + '?second'
    b.ask("far(true); window.open('" + second + "', '_blank', 'noopener,width=700,height=500'); return 1")
    there = b.until("//page ?second\nreturn window.far && location.search", 20)
    check('a second page', there == '?second', there)
    # asked from here, because a page nobody has touched may make no sound
    b.ask('//page ?second\nfar(false); return 1')
    end = time.time() + 50
    while time.time() < end and not ('/box/one' in H.box and '/box/two' in H.box):
        time.sleep(0.1)
    one, two = (json.loads(H.box.get('/box/' + n, b'null')) or {} for n in ('one', 'two'))
    check(
        'text between two pages',
        one.get('said') == 'from the second' and two.get('said') == 'from the first',
        (one, two),
    )
    check(
        'sound between two pages',
        all(
            r.get('heard') and abs(r['heard'][0] - hz) < 40 and r['heard'][1] > -60
            for r, hz in ((one, 1000), (two, 600))
        ),
    )
    check('the picture', one.get('seen') and one['seen'][0][0] > 150 and one['seen'][1][2] > 150)
    check('8 MB of data', one.get('heap') == 8 << 20, f"{two.get('speed')} MB a second")


from window import at, client, user

parts = {
    'page': page,
    'pages': pages,
    'relay': relay,
    'capture': capture_,
    'choosing': choosing,
    'refused': refused,
    'sharing': sharing,
    'window': window,
    'call': call,
    'leaving': leaving,
}
if __name__ == '__main__':
    b = Browser(home)
    b.until('return document.title == "call" && document.readyState == "complete"', 60)
    for a in args or parts:
        if a.endswith('.js'):
            print(b.ask(pathlib.Path(a).read_text(encoding='utf8'), 60))
            continue
        parts[a](b)
    # WebKit starts another one without a word
    n = sum('GPUProcess::initializeGPUProcess' in l for l in b.a.lines)
    check('the process with the cameras never ended', n < 2, n)
    b.shot('end')
    b.stop()
    print(sum(ok), 'of', len(ok), 'passed')
    sys.exit(not all(ok))
