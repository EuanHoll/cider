"""Tests of the setup program (setup/).

python tests/setup.py bad | fuzz | damaged [image]    needs build/setup/setup-test.exe
python tests/setup.py all | window <SafariTechnologyPreview.dmg> [folder with the same Mac files]
                                                      needs the package too (setup/pack.cmd)

It works in build/test/setup, with a desktop, start menu and registry key of its own; windows stay behind the
others and never take the focus.
"""

import concurrent.futures
import gzip
import hashlib
import pathlib
import plistlib
import random
import struct
import subprocess
import sys
import tempfile
import zlib

here = pathlib.Path(__file__).resolve().parent
build = here.parent / 'build'
tool = build / 'setup' / 'setup-test.exe'
checks = []


def check(name, ok, more=''):
    checks.append(bool(ok))
    print(('ok    ' if ok else 'FAILED ') + name, '' if ok else more, flush=True)


def run(*a, seconds=60):
    r = subprocess.run(
        [str(tool), *map(str, a)], capture_output=True, text=True, encoding='utf8', errors='replace', timeout=seconds
    )
    return r.returncode, r.stdout.strip()


WRONG, DAMAGED, UNSUPPORTED, FULL = 10, 11, 12, 13

APP = './Applications/Safari Technology Preview.app/'


def odc(name, data=b'', mode=0o100644, size=None):
    n = name.encode() + b'\0'
    return (
        b'070707'
        + f'{0:06o}{1:06o}{mode:06o}{0:06o}{0:06o}{1:06o}{0:06o}{0:011o}{len(n):06o}{len(data) if size is None else size:011o}'.encode()
        + n
        + data
    )


# With the folders above it
def inside(name, d):
    return b''.join(odc('/'.join(name.split('/')[:i]), mode=0o40755) for i in range(4, name.count('/') + 1)) + odc(
        name, d
    )


def cpio(*e):
    return b''.join(e) + odc('TRAILER!!!')


def slice_(cpu=0x01000007):
    seg = struct.pack('<II16sQQQQiiII', 0x19, 72, b'__DATA_CONST', 0, 0, 0, 0, 3, 3, 0, 0x10)
    return struct.pack('<IIIIIIII', 0xFEEDFACF, cpu, 3, 2, 1, 72, 0, 0) + seg + bytes([cpu & 255]) * 100


def fat(*parts):
    head, at, body = struct.pack('>II', 0xCAFEBABE, len(parts)), 4096, b''
    for c, d in parts:
        head += struct.pack('>5I', c, 3, at + len(body), len(d), 12)
        body += d
    return head.ljust(4096, b'\0') + body


def xar(files):  # {path: data}, one folder deep, without a signature
    heap, items = b'\0' * 20, {}
    for p, d in files.items():
        items[p] = (len(heap), len(d), hashlib.sha1(d).hexdigest())
        heap += d

    def entry(p, n):
        return (
            '<file><name>%s</name><type>file</type><data><length>%d</length><offset>%d</offset><size>%d</size><archived-checksum style="sha1">%s</archived-checksum></data></file>'
            % (n, items[p][1], items[p][0], items[p][1], items[p][2])
        )

    toc = (
        '<?xml version="1.0"?><xar><toc><checksum style="sha1"><offset>0</offset><size>20</size></checksum><file><name>SafariPackage.pkg</name><type>directory</type>'
        + ''.join(entry(p, p.split('/')[1]) for p in items)
        + '</file></toc></xar>'
    )
    z = zlib.compress(toc.encode())
    return struct.pack('>IHHQQI', 0x78617221, 28, 1, len(z), len(toc), 1) + z + hashlib.sha1(z).digest() + heap[20:]


# A web archive as wget makes it, each record compressed by itself
def warc(*answers, first=b'WARC/1.0', packed=True):
    def record(kind, body):
        r = first + b'\r\nWARC-Type: ' + kind + b'\r\nContent-Length: %d\r\n\r\n' % len(body) + body + b'\r\n\r\n'
        return gzip.compress(r, 1) if packed else r

    return b''.join(
        [record(b'warcinfo', b'software: x\r\n')]
        + [
            record(b'request', b'GET /x HTTP/1.1\r\n\r\n')
            + record(b'response', b'HTTP/1.1 200 OK\r\nContent-Type: x\r\n\r\n' + a)
            for a in answers
        ]
    )


def bad(tmp):
    n = [0]

    def loose(name, data, want, text=''):
        n[0] += 1
        f = tmp / f'{n[0]}.bin'
        d = tmp / f'{n[0]}'
        f.write_bytes(data)
        d.mkdir()
        code, out = run('loose', f, d)
        outside = [p.name for p in tmp.iterdir() if not p.name.split('.')[0].isdigit()]
        check(name, code == want and text in out and not outside, (code, out, outside))
        return d

    good = odc(APP, mode=0o40755) + odc(APP + 'a', b'hello')
    d = loose('a small archive', cpio(good, odc(APP + 'l', b'a', 0o120755)), 0, '1 files')
    check('its content', (d / APP / 'a').read_bytes() == b'hello')
    loose('the same, compressed', gzip.compress(cpio(good)), 0)
    loose('a name with ..', cpio(good, odc(APP + '../../../../evil', b'x')), DAMAGED, 'outside')
    loose('a name with .. in the middle', cpio(good, odc(APP + 'b/../../../../../evil', b'x')), DAMAGED, 'outside')
    loose('files elsewhere are left out', cpio(good, odc('./evil', b'x'), odc('/evil', b'x'), odc('../evil', b'x')), 0)
    loose('a link that leads out', cpio(good, odc(APP + 'l', b'../../../x', 0o120755)), DAMAGED, 'leads out')
    loose('a link with a full path', cpio(good, odc(APP + 'l', b'/Windows', 0o120755)), DAMAGED, 'leads out')
    loose('a link that leads out later', cpio(good, odc(APP + 'l', b'a/../../../x', 0o120755)), DAMAGED, 'leads out')
    loose('a file through a link', cpio(good, odc(APP + 'd', b'a', 0o120755), odc(APP + 'd/f', b'x')), 14)
    d = loose('names that Windows forbids', cpio(good, odc(APP + 'a:b', b'stream?'), odc(APP + 'c\\d', b'x')), 0)
    names = sorted(__import__('os').listdir('\\\\?\\' + str(d / 'Applications' / 'Safari Technology Preview.app')))
    check('they become other letters', names == ['a', 'a\uf03ab', 'c\uf05cd'], names)
    for x in 'NUL', 'com1', 'end.', 'end ':
        loose(f'the name "{x}"', cpio(good, odc(APP + x, b'x')), DAMAGED, 'outside')
    loose('the same name twice', cpio(good, odc(APP + 'a', b'x')), 14)
    loose('a device', cpio(good, odc(APP + 'x', mode=0o20666)), DAMAGED)
    loose('a size beyond all limits', cpio(good, odc(APP + 'b', b'x', size=0o77777777777)), DAMAGED)
    loose('an archive that ends early', cpio(good, odc(APP + 'b', b'x' * 1000))[:-900], DAMAGED)
    loose(
        'compressed data that ends early',
        gzip.compress(cpio(good, odc(APP + 'b', random.Random(1).randbytes(5000))))[:-2000],
        DAMAGED,
    )
    loose('letters instead of numbers', cpio(good).replace(b'100644', b'10z644'), DAMAGED)
    program = APP + 'Contents/MacOS/Safari Technology Preview'
    d = loose(
        'a universal program',
        cpio(good, inside(program, fat((0x0100000C, slice_(0x0100000C)), (0x01000007, slice_())))),
        0,
        'runs',
    )
    got = (d / program).read_bytes()
    want = bytearray(slice_())
    want[32 + 68] = 0
    check('only its x86-64 part, unlocked', got == bytes(want), got[:110])
    loose(
        'a program for Apple processors only',
        cpio(good, inside(program, fat((0x0100000C, slice_(0x0100000C))))),
        0,
        '2 files\n',
    )
    loose('a program part outside the file', cpio(good, inside(program, fat((0x01000007, slice_()))[:4100])), DAMAGED)
    info = APP + 'Contents/XPCServices/x.y.xpc/Contents/Info.plist'
    start = {
        'A': [1, True, 'ü<&>'],
        'D': bytes(range(100)),
        'Z': {},
        'XPCService': {'EnvironmentVariables': {'K': 'v'}},
    }
    for f in plistlib.FMT_BINARY, plistlib.FMT_XML:
        d = loose('a service, ' + str(f), cpio(good, inside(info, plistlib.dumps(start, fmt=f, sort_keys=False))), 0)
        F = '/Applications/Safari Technology Preview.app/Contents/Frameworks'
        want = {
            **start,
            'XPCService': {
                'EnvironmentVariables': {
                    'K': 'v',
                    'DYLD_FRAMEWORK_PATH': F,
                    'DYLD_LIBRARY_PATH': F,
                    'DYLD_INSERT_LIBRARIES': '/usr/local/lib/libsafari_compat.dylib',
                    'SOW_SERVICE': 'x.y',
                }
            },
        }
        check('  the same as from Python', (d / info).read_bytes() == plistlib.dumps(want, sort_keys=False))
    files = {
        'SafariPackage.pkg/Payload': gzip.compress(cpio(good)),
        'SafariPackage.pkg/PackageInfo': b'<pkg-info identifier="com.apple.pkg.SafariTechPreview999"/>' + b' ' * 2000,
    }
    p = xar(files)
    loose('a package, signature not asked for', p, 0)
    f = tmp / '900.pkg'
    f.write_bytes(p)
    c, o = run('safari', f)
    check('the same without a signature', c == DAMAGED and 'no signature' in o, (c, o))
    i = p.index(b'SafariTechPreview999')
    f = tmp / '901.pkg'
    f.write_bytes(p[:i] + b'x' + p[i + 1 :])
    c, o = run('safari', f)
    check('and with a change', c == DAMAGED, (c, o))
    for name, data in (
        ('an empty file', b''),
        ('a text file', b'hello\n' * 500),
        ('a zip', b'PK\3\4' + bytes(2000)),
        ('only a koly mark', bytes(2000) + b'koly' + bytes(508)),
    ):
        f = tmp / '902.dmg'
        f.write_bytes(data)
        c, o = run('safari', f)
        check(name, c in (WRONG, DAMAGED), (c, o))
    page = b'<html>' * 300
    big = page * 3000
    text = warc(page, p, packed=False)
    for name, data, want, words in (
        ('a web archive with a package', warc(page, p), DAMAGED, 'no signature'),
        ('the same, not compressed', text, DAMAGED, 'no signature'),
        ('a package after a long page', warc(big, p, page), DAMAGED, 'no signature'),
        ('a web archive without a package', warc(page, big), WRONG, 'no Safari'),
        (
            'a web archive that ends early',
            warc(page, p + bytes(random.Random(2).randbytes(5000)))[:-3000],
            DAMAGED,
            'damaged',
        ),
        ('and one between two records', warc(page, packed=False), WRONG, 'no Safari'),
        ('another compressed file', gzip.compress(big), WRONG, 'no Safari'),
        (
            'an impossible length',
            text.replace(b'Content-Length: %d' % (len(p) + 38), b'Content-Length: 99999999999999999999'),
            DAMAGED,
            'damaged',
        ),
        (
            'a length beyond the end',
            text.replace(b'Content-Length: %d' % (len(p) + 38), b'Content-Length: 1999999999'),
            DAMAGED,
            'damaged',
        ),
        ('a line without end', gzip.compress(b'WARC/' + b'x' * (4 << 20)), DAMAGED, 'damaged'),
        ('letters as length', text.replace(b'Content-Length: ', b'Content-Length: x'), DAMAGED, 'damaged'),
    ):
        f = tmp / '905.warc.gz'
        f.write_bytes(data)
        c, o = run('safari', f)
        check(name, c == want and words in o, (c, o))
    c, o = run('full', 'x')
    check('the text for a full disk', c == FULL and 'full' in o, (c, o))
    deep = b'<plist>' + b'<array>' * 5000 + b'</array>' * 5000 + b'</plist>'
    f = tmp / '903'
    f.write_bytes(deep)
    c, o = run('plist', f, tmp / '904')
    check('a very deep list', c == DAMAGED, (c, o))
    objects = b''.join([b'\xa2' + bytes([i + 1, i + 1]) for i in range(60)]) + b'\x50'
    offs = bytes(8 + 3 * i for i in range(61))
    b = b'bplist00' + objects
    b += offs + bytes(6) + b'\1\1' + struct.pack('>QQQ', 61, 0, len(b))
    f.write_bytes(b)
    c, o = run('plist', f, tmp / '904')
    check('a list that grows without end', c == DAMAGED, (c, o))


def damaged(tmp, dmg):  # Apple's real image, changed
    # Or the Internet Archive's file
    data = dmg.read_bytes()
    k = data[-512:]
    xml = struct.unpack('>Q', k[216:224])[0] if k[:4] == b'koly' else len(data) - 600000

    def one(j):
        name, b = j
        f = tmp / (name.replace(' ', '-') + '.dmg')
        f.write_bytes(b)
        d = tmp / name.replace(' ', '-')
        d.mkdir()
        r = run('tree', f, d)
        f.unlink()
        return name, r, list(d.iterdir())

    def flip(at, n=1):
        b = bytearray(data)
        b[at : at + n] = bytes(x ^ 0x10 for x in b[at : at + n])
        return bytes(b)

    jobs = [
        ('half of it', data[: len(data) // 2]),
        ('without its end', data[: -600 if k[:4] == b'koly' else -600000]),
        ('a changed table', flip(xml + 3000, 400)),
        ('a changed bit early', flip(300000)),
        ('a changed bit in the middle', flip(len(data) // 2)),
        ('a changed bit late', flip(xml - 100000)),
    ]
    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        for name, (c, o), left in pool.map(one, jobs):
            check('the real image, ' + name, c in (WRONG, DAMAGED) and not left, (c, o, left))


def fuzz(tmp, dmg=None):
    good = cpio(odc(APP, mode=0o40755), odc(APP + 'a', b'hello'), odc(APP + 'l', b'a', 0o120755))
    files = {
        'plist': plistlib.dumps({'a': [1, 'x', {'b': b'123', 'c': 'ü€'}], 'd': True}, fmt=plistlib.FMT_BINARY),
        'cpio': good,
        'xar': xar({'SafariPackage.pkg/Payload': good, 'SafariPackage.pkg/PackageInfo': b'<x/>'}),
    }
    jobs = []
    for n, d in files.items():
        (tmp / n).write_bytes(d)
        jobs.append((n, tmp / n))
    (tmp / 'gz').write_bytes(gzip.compress(good))
    jobs.append(('gz', tmp / 'gz'))
    (tmp / 'warc').write_bytes(warc(b'<html>' * 300, files['xar'], packed=False))
    jobs.append(('warc', tmp / 'warc'))
    (tmp / 'warc.gz').write_bytes(warc(b'<html>' * 300, files['xar']))
    jobs.append(('warc', tmp / 'warc.gz'))
    (tmp / 'x').write_bytes(plistlib.dumps({'a': [1, 'x'], 'd': b'12345'}))
    jobs.append(('plist', tmp / 'x'))
    jobs += [('dmg', f) for f in (build / 'test' / 'fixtures').glob('*.dmg')]
    if dmg and dmg.suffix == '.dmg':
        jobs.append(('apfs', dmg))
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        for (k, f), (c, o) in zip(jobs, pool.map(lambda j: run('fuzz', *j, 8), jobs)):
            check(f'changed copies, {k} {f.name}: {o}', c == 0, (c, o))


def finish():
    print(f'{sum(checks)} of {len(checks)} passed')
    sys.exit(not all(checks))


if __name__ == '__main__':
    what = sys.argv[1] if len(sys.argv) > 1 else ''
    dmg = pathlib.Path(sys.argv[2]) if len(sys.argv) > 2 else None
    if what not in ('bad', 'fuzz', 'damaged', 'window', 'all'):
        sys.exit(__doc__)
    if what in ('all', 'window'):
        import setup_window

        setup_window.run(dmg, sys.argv[3] if len(sys.argv) > 3 else None, check)
    base = build / 'test' / 'tmp'
    base.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=base) as t:
        t = pathlib.Path(t)
        for f, a in ((bad, ()), (fuzz, (dmg,)), (damaged, (dmg,))):
            if what == 'all' or f.__name__ == what:
                d = t / f.__name__
                d.mkdir()
                f(d, *a)
    finish()
