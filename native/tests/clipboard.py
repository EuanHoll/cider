"""Copies text, formatted text, links and pictures between a Mac program and a Windows one.

The Mac program is appkit/test.m, the Windows one uses .NET's clipboard. Both run in a window station of their
own, which has its own clipboard: the user's is not touched.
python tests/clipboard.py
"""

import ctypes
import os
import pathlib
import subprocess
import sys
import tempfile
from ctypes import wintypes as w

here = pathlib.Path(__file__).resolve().parent
user, k32 = ctypes.WinDLL('user32', use_last_error=True), ctypes.WinDLL('kernel32', use_last_error=True)
for f in user.CreateWindowStationW, user.CreateDesktopW, user.GetProcessWindowStation:
    f.restype = w.HANDLE
user.SetProcessWindowStation.argtypes = [w.HANDLE]
user.GetUserObjectInformationW.argtypes = [w.HANDLE, ctypes.c_int, ctypes.c_void_p, w.DWORD, ctypes.c_void_p]


def information(h, what, size=512):
    b = ctypes.create_string_buffer(size)
    user.GetUserObjectInformationW(h, what, b, size, None)
    return b.raw


def elsewhere(command):  # runs it in a new window station and gives its exit code and output
    mine = user.GetProcessWindowStation()
    station = user.CreateWindowStationW(None, 0, 0x37F, None)
    assert station, ctypes.get_last_error()
    user.SetProcessWindowStation(station)
    desktop = user.CreateDesktopW('Default', None, None, 0, 0x1FF, None)
    user.SetProcessWindowStation(mine)
    assert desktop
    name = information(station, 2).decode('utf-16-le').split('\0')[0] + '\\Default'

    class Startup(ctypes.Structure):
        _fields_ = [
            ('cb', w.DWORD),
            ('r', w.LPWSTR),
            ('desktop', w.LPWSTR),
            ('title', w.LPWSTR),
            ('n', w.DWORD * 7),
            ('flags', w.DWORD),
            ('show', w.WORD),
            ('r2', w.WORD),
            ('p', ctypes.c_void_p),
            ('std', w.HANDLE * 3),
        ]

    class Process(ctypes.Structure):
        _fields_ = [('process', w.HANDLE), ('thread', w.HANDLE), ('pid', w.DWORD), ('tid', w.DWORD)]

    with tempfile.TemporaryFile() as out:
        import msvcrt

        h = msvcrt.get_osfhandle(out.fileno())
        os.set_handle_inheritable(h, True)
        s = Startup(cb=ctypes.sizeof(Startup), desktop=name, flags=0x100)
        s.std[1] = s.std[2] = h
        p = Process()
        if not k32.CreateProcessW(
            None,
            ctypes.create_unicode_buffer(subprocess.list2cmdline(command)),
            None,
            None,
            True,
            0x8000000,
            None,
            None,
            ctypes.byref(s),
            ctypes.byref(p),
        ):
            raise ctypes.WinError(ctypes.get_last_error())
        k32.WaitForSingleObject(w.HANDLE(p.process), 100000)
        code = w.DWORD()
        k32.GetExitCodeProcess(w.HANDLE(p.process), ctypes.byref(code))
        out.seek(0)
        return code.value, out.read().decode('utf8', 'replace')


if __name__ == '__main__' and sys.argv[1:] != ['inside']:
    before = user.GetClipboardSequenceNumber()
    code, text = elsewhere([sys.executable, '-X', 'utf8', __file__, 'inside'])
    print(text, end='')
    print(
        "the user's clipboard "
        + (
            'is as before'
            if user.GetClipboardSequenceNumber() == before
            else 'has changed meanwhile (not by this test, which cannot reach it)'
        )
    )
    sys.exit(code)
if __name__ == '__main__':
    # WSF_VISIBLE
    assert not information(user.GetProcessWindowStation(), 1)[8] & 1, 'this is the window station of the user'
    from window import App, build, check, checks

    # Not PowerShell, which hung on the PC this was written on
    folder = tempfile.mkdtemp(prefix='cider-board-')
    tool = folder + '\\board.exe'
    r = subprocess.run(
        [
            os.environ['WINDIR'] + r'\Microsoft.NET\Framework64\v4.0.30319\csc.exe',
            '/nologo',
            '/codepage:65001',
            '/r:System.Windows.Forms.dll',
            '/r:System.Drawing.dll',
            '/out:' + tool,
            str(here / 'clipboard.cs'),
        ],
        capture_output=True,
        text=True,
    )
    assert not r.returncode, r.stdout
    shell = subprocess.Popen([tool], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding='utf8')

    def windows(what, text=''):
        shell.stdin.write(f'{what}\t{text}\n')
        shell.stdin.flush()
        return shell.stdout.readline().rstrip('\n')

    windows('text', 'Windows é漢\\nline 2')
    a = App(build / 'appkit' / 'window', 'board')
    check('the Mac program starts', a.wait('^ready', seconds=25), a.lines)

    def to_mac(name, pattern, *what):
        n = len(a.lines)
        windows(*what)
        check(name, a.wait(pattern, n), a.lines[n:])

    def to_windows(name, what, expected, asked=None):
        n = len(a.lines)
        windows('text', 'give ' + what)
        a.wait('^board', n)
        r = ''
        began = __import__('time').time()
        for _ in range(50):
            if (r := windows(asked or what + '?')) == expected:
                break
            __import__('time').sleep(0.1)
        took = __import__('time').time() - began
        check(name, r == expected, r if r != expected else f'after {took:.1f} s' if took > 1 else '')

    check('text copied before it started', a.wait(r"^board text 'Windows é漢\|line 2'"), a.lines)
    to_mac('text to the Mac', "^board text 'second'", 'text', 'second')
    to_mac('formatted text to the Mac', "^board text 'fat' html '<meta charset=\"utf-8\"><b>fat</b>'", 'fat')
    to_mac('a picture to the Mac', r'picture 5x4 200 100 50', 'picture')
    to_mac('files from Explorer to the Mac', r'^files win.ini\|notepad.exe urls 2', 'files')
    to_windows('text from the Mac', 'text', 'Mac é 漢 😀/line 2')
    to_windows(
        'formatted text from the Mac',
        'html',
        'bold é|<html><body><!--StartFragment--><b>bold</b> é<!--EndFragment--></body></html>',
    )
    to_windows(
        'a link from the Mac',
        'link',
        'https://example.com/?a=1&b=2|<a href="https://example.com/?a=1&amp;b=2">A &lt;page></a>',
    )
    to_windows('a picture from the Mac', 'picture', 'False|3x2|ffff0000|ff0000ff|ff7f7fff')
    to_windows('and as PNG, with its transparency', 'picture', 'ffff0000|128', 'png?')
    a.p.kill()
    shell.kill()
    shell.wait()
    os.remove(tool)
    os.rmdir(folder)
    print(f'{sum(checks)} of {len(checks)} passed')
    sys.exit(not all(checks))
