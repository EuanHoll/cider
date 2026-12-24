"""The keys that change text, in fields of a web page.
python native/tests/editing.py
"""

import pathlib
import sys
import time

here = pathlib.Path(__file__).resolve().parent
sys.argv = ['stream.py', '--instance', 'editing']
f = here / 'media/stream.py'
g = {'__file__': str(f), '__name__': 'stream'}
exec(compile(f.read_text(encoding='utf8'), str(f), 'exec'), g)
Browser, user, client = g['Browser'], g['user'], g['client']
fields = ['type=text', 'type=email', 'type=password', 'type=search', 'type=tel', 'textarea', 'contenteditable']
ok = []
b = Browser(
    g['ours'](
        ''.join(f'<input {k} style="width:300px;height:22px;display:block;margin:6px">' for k in fields[:5])
        + '<textarea style="width:300px;height:60px"></textarea><div contenteditable style="width:300px;height:60px;border:1px solid"></div>'
    )
)
b.until('return document.readyState == "complete" && document.querySelector("textarea") && 1')
time.sleep(1)
h = b.a.windows()[0]
z = user.GetDpiForWindow(h) / 96
CTRL, ALT, SHIFT = 0x11, 0x12, 0x10
BACK, DEL, LEFT, RIGHT, HOME, END, F5, ENTER = 8, 46, 37, 39, 36, 35, 0x74, 13


def key(*c):
    def far(x):
        return (x in (LEFT, RIGHT, DEL, HOME, END)) << 24

    for x in c:
        user.PostMessageW(
            h, 0x104 if ALT in c else 0x100, x, 1 | user.MapVirtualKeyW(x, 0) << 16 | far(x) | (ALT in c) << 29
        )
    for x in reversed(c):
        user.PostMessageW(h, 0x101, x, 0xC0000001 - (1 << 32) | user.MapVirtualKeyW(x, 0) << 16 | far(x))
    time.sleep(0.05)


def text(t):
    for c in t:
        key(32 if c == ' ' else ord(c.upper()))


for i, k in enumerate(fields):
    E = f'const e = [...document.querySelectorAll("input,textarea,div[contenteditable]")][{i}]; '
    bad = []
    many = k in ('textarea', 'contenteditable')
    r = b.ask(E + 'const r = e.getBoundingClientRect(); return [r.x + r.width / 2, r.y + 11, innerHeight]')
    p = int(client(h)[3] - (r[2] - r[1]) * z) << 16 | int(r[0] * z)
    for m, w in ((0x200, 0), (0x201, 1), (0x202, 0)):
        user.PostMessageW(h, m, w, p)
        time.sleep(0.05)
    time.sleep(0.3)

    def step(name, want, *keys):
        for q in keys:
            if isinstance(q, str):
                text(q)
            else:
                key(*q)
        end = time.time() + 1.5
        while (
            time.time() < end
            and (got := b.ask(E + 'return (e.value ?? e.innerText).replaceAll("\\u00a0", " ").replace(/\\n$/, "")'))
            != want
        ):
            time.sleep(0.05)
        if got != want:
            bad.append(f'{name}: {got!r}, not {want!r}')

    step('letters', 'abcd', 'abcd')
    step('Backspace', 'abc', (BACK,))
    step('twice more', 'a', (BACK,), (BACK,))
    step('Left and Delete', '', (LEFT,), (DEL,))
    step('Backspace in an empty field', '', (BACK,))
    step('Home', 'xyz', 'yz', (HOME,), 'x')
    step('End', 'xyzw', (END,), 'w')
    step('Shift+Left and Backspace', 'xy', (SHIFT, LEFT), (SHIFT, LEFT), (BACK,))
    step('all and Backspace', '', (CTRL, ord('A')), (BACK,))
    if k != 'type=password' and k != 'type=email':
        step('Alt+Backspace, a word', 'one ', 'one two', (ALT, BACK))
        step('Ctrl+Backspace, a word', 'one ', 'two', (CTRL, BACK))
        step('and the next', '', (CTRL, BACK))
        step('all again', '', 'x', (CTRL, ord('A')), (BACK,))
    if k == 'type=text' or many:
        step('Ctrl+Left and Ctrl+Right, by words', 'one xtwo', 'one two', (CTRL, LEFT), 'x')
        step('Ctrl+Delete, a word', 'one x', (CTRL, DEL))
        step('Shift+Home', 'y', (SHIFT, HOME), 'y')
        step('Ctrl+Home and Ctrl+Right', 'yz ab', ' ab', (CTRL, HOME), (CTRL, RIGHT), 'z')
        step('Ctrl+End', 'yz abc', (CTRL, END), 'c')
        step('Ctrl+Shift+Left', 'yz ', (CTRL, SHIFT, LEFT), (BACK,))
        step('all once more', '', (CTRL, ord('A')), (BACK,))
    if many:
        step('Enter and Backspace', 'ab', 'a', (ENTER,), (BACK,), 'b')
    ok.append(not bad)
    print('FAILED' if bad else 'ok    ', k, '; '.join(bad), flush=True)
url = b.ask('return location.href')
key(CTRL, ord('L'))
time.sleep(0.6)
for c in url + 'onexy':
    user.PostMessageW(h, 0x102, ord(c), 1)
    time.sleep(0.01)
time.sleep(0.5)
key(BACK)
key(BACK)
time.sleep(0.5)
key(ENTER)
time.sleep(2.5)
r = b.ask('return location.href')
ok.append(r == url + 'one')
print('ok    ' if ok[-1] else 'FAILED', 'Backspace in the address field', r if not ok[-1] else '')
key(CTRL, ord('L'))
time.sleep(0.6)
for c in url + 'one-two':
    user.PostMessageW(h, 0x102, ord(c), 1)
    time.sleep(0.01)
time.sleep(0.5)
key(CTRL, BACK)
time.sleep(0.5)
key(ENTER)
time.sleep(2.5)
r = b.ask('return location.href')
ok.append(r in (url + 'one-', url))
print('ok    ' if ok[-1] else 'FAILED', 'Ctrl+Backspace in the address field', r)


# pages: Alt with the arrows goes back and forward, F5 loads again, End and Home go to the ends of a page without
# a field
def page(what, want):
    end = time.time() + 5
    while time.time() < end and (got := b.ask(what)) != want:
        time.sleep(0.1)
    return got == want


b.ask(
    'const d = document.body; d.replaceChildren(); d.style.height = "4000px"; history.pushState(1, "", "?second"); document.activeElement.blur(); return 1'
)
time.sleep(0.5)
at = 'return location.search'
far = 'return scrollY > 1000'
for name, k, what, want in (
    ('End, a page', (END,), far, True),
    ('Home, a page', (HOME,), far, False),
    ('Alt+Left', (ALT, LEFT), at, ''),
    ('Alt+Right', (ALT, RIGHT), at, '?second'),
):
    key(*k)
    ok.append(page(what, want))
    print('ok    ' if ok[-1] else 'FAILED', name)
b.ask('window.before = 1; return 1')
key(F5)
ok.append(page('return !window.before && document.readyState', 'complete'))
print('ok    ' if ok[-1] else 'FAILED', 'F5')
# An address typed over a page's question must not answer it. (A test never gets the real place, whatever the answer.)
b.ask(
    'window.place = 0; navigator.geolocation.getCurrentPosition(() => place = "told", e => place = e.code == 1 ? "refused" : "allowed"); return 1'
)
end = time.time() + 5
while time.time() < end and len(b.a.windows()) < 2:
    time.sleep(0.05)
time.sleep(0.5)
asked = len(b.a.windows())
key(CTRL, ord('L'))
time.sleep(0.3)
text('abc')
key(ENTER)
time.sleep(0.7)
still = len(b.a.windows())
key(27)
ok.append((asked, still) == (2, 2) and page('return place', 'refused'))
print('ok    ' if ok[-1] else 'FAILED', 'typing over a question of the page does not allow it', asked, still)
b.stop()
print(sum(ok), 'of', len(ok), 'passed')
sys.exit(not all(ok))
