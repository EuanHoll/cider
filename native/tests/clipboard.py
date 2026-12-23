"""Copies text, formatted text, links and pictures between a Mac program (appkit/test.m) and a Windows one (.NET's clipboard).
python tests/clipboard.py   Both run in a window station of their own, which has its own clipboard: the user's is not touched."""
import ctypes, os, pathlib, subprocess, sys, tempfile
from ctypes import wintypes as w
here = pathlib.Path(__file__).resolve().parent; user, k32 = ctypes.WinDLL('user32', use_last_error=True), ctypes.WinDLL('kernel32', use_last_error=True)
for f in user.CreateWindowStationW, user.CreateDesktopW, user.GetProcessWindowStation: f.restype = w.HANDLE
user.SetProcessWindowStation.argtypes = [w.HANDLE]; user.GetUserObjectInformationW.argtypes = [w.HANDLE, ctypes.c_int, ctypes.c_void_p, w.DWORD, ctypes.c_void_p]
def information(h, what, size=512): b = ctypes.create_string_buffer(size); user.GetUserObjectInformationW(h, what, b, size, None); return b.raw

def elsewhere(command):                                 # runs it in a new window station and gives its exit code and output
    mine = user.GetProcessWindowStation(); station = user.CreateWindowStationW(None, 0, 0x37f, None); assert station, ctypes.get_last_error()
    user.SetProcessWindowStation(station); desktop = user.CreateDesktopW('Default', None, None, 0, 0x1ff, None); user.SetProcessWindowStation(mine); assert desktop
    name = information(station, 2).decode('utf-16-le').split('\0')[0] + '\\Default'
    class Startup(ctypes.Structure): _fields_ = [('cb', w.DWORD), ('r', w.LPWSTR), ('desktop', w.LPWSTR), ('title', w.LPWSTR), ('n', w.DWORD * 7), ('flags', w.DWORD), ('show', w.WORD), ('r2', w.WORD), ('p', ctypes.c_void_p), ('std', w.HANDLE * 3)]
    class Process(ctypes.Structure): _fields_ = [('process', w.HANDLE), ('thread', w.HANDLE), ('pid', w.DWORD), ('tid', w.DWORD)]
    with tempfile.TemporaryFile() as out:
        import msvcrt; h = msvcrt.get_osfhandle(out.fileno()); os.set_handle_inheritable(h, True); s = Startup(cb=ctypes.sizeof(Startup), desktop=name, flags=0x100); s.std[1] = s.std[2] = h; p = Process()
        if not k32.CreateProcessW(None, ctypes.create_unicode_buffer(subprocess.list2cmdline(command)), None, None, True, 0x8000000, None, None, ctypes.byref(s), ctypes.byref(p)): raise ctypes.WinError(ctypes.get_last_error())
        k32.WaitForSingleObject(w.HANDLE(p.process), 100000); code = w.DWORD(); k32.GetExitCodeProcess(w.HANDLE(p.process), ctypes.byref(code)); out.seek(0); return code.value, out.read().decode('utf8', 'replace')

if __name__ == '__main__' and sys.argv[1:] != ['inside']:
    before = user.GetClipboardSequenceNumber(); code, text = elsewhere([sys.executable, '-X', 'utf8', __file__, 'inside']); print(text, end='')
    print("the user's clipboard " + ('is as before' if user.GetClipboardSequenceNumber() == before else 'has changed meanwhile (not by this test, which cannot reach it)')); sys.exit(code)
if __name__ == '__main__':
    assert not information(user.GetProcessWindowStation(), 1)[8] & 1, 'this is the window station of the user'      # WSF_VISIBLE
    from window import App, build, check, checks
    shell = subprocess.Popen(['powershell', '-NoProfile', '-STA', '-Command', '-'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, encoding='utf8')
    def windows(code):                                  # .NET's answer, in one line
        shell.stdin.write(f"try {{ {code} }} catch {{ \"$_\" }}; 'done'\n"); shell.stdin.flush(); r = []
        while (l := shell.stdout.readline()) and l.strip() != 'done': r.append(l.strip())
        return '|'.join(r)
    windows('[Console]::OutputEncoding = [Text.Encoding]::UTF8; Add-Type -AssemblyName System.Windows.Forms, System.Drawing; $C = [Windows.Forms.Clipboard]')
    windows("$C::SetText('Windows ' + [char]0xe9 + [char]0x6f22 + \"`r`nline 2\")")
    a = App(build / 'appkit' / 'window', 'board'); check('the Mac program starts', a.wait('^ready', seconds=25), a.lines)
    def to_mac(name, code, pattern): n = len(a.lines); windows(code); check(name, a.wait(pattern, n), a.lines[n:])
    def to_windows(name, what, code, expected):
        n = len(a.lines); windows(f"$C::SetText('give {what}')"); a.wait('^board', n); r = ''
        for _ in range(20):
            if (r := windows(code)) == expected: break
            __import__('time').sleep(.1)
        check(name, r == expected, r)
    check('text copied before it started', a.wait(r"^board text 'Windows é漢\|line 2'"), a.lines)
    to_mac('text to the Mac', "$C::SetText('second')", "^board text 'second'")
    to_mac('formatted text to the Mac', r"""$d = New-Object Windows.Forms.DataObject; $d.SetText('fat'); $h = '<html><body><!--StartFragment--><b>fat</b><!--EndFragment--></body></html>'; $o = 'Version:0.9{0}StartHTML:0000000105{0}EndHTML:{1:d10}{0}StartFragment:0000000137{0}EndFragment:0000000147{0}' -f "`r`n", (105 + $h.Length); $d.SetData('HTML Format', $o + $h); $C::SetDataObject($d, $true)""", "^board text 'fat' html '<meta charset=\"utf-8\"><b>fat</b>'")
    to_mac('a picture to the Mac', "$b = New-Object Drawing.Bitmap 5, 4; $b.SetPixel(1, 0, [Drawing.Color]::FromArgb(255, 200, 100, 50)); $C::SetImage($b)", r'picture 5x4 200 100 50')
    to_windows('text from the Mac', 'text', "$C::GetText() -replace \"`r`n\", '/'", 'Mac é 漢 😀/line 2')
    # HTML is UTF-8 on the clipboard; this .NET reads it in the old code page, which the test undoes
    to_windows('formatted text from the Mac', 'html', "$C::GetText(); $h = [Text.Encoding]::UTF8.GetString([Text.Encoding]::Default.GetBytes($C::GetText('Html'))); $h.Substring($h.IndexOf('<html>'))", 'bold é|<html><body><!--StartFragment--><b>bold</b> é<!--EndFragment--></body></html>')
    to_windows('a link from the Mac', 'link', "$C::GetText(); $h = $C::GetText('Html'); [regex]::Match($h, '<a .*</a>').Value", 'https://example.com/?a=1&b=2|<a href="https://example.com/?a=1&amp;b=2">A &lt;page></a>')
    to_windows('a picture from the Mac', 'picture', "$i = $C::GetImage(); $C::ContainsText(); \"$($i.Width)x$($i.Height)\"; $b = New-Object Drawing.Bitmap $i; $b.GetPixel(1, 0).Name; $b.GetPixel(0, 1).Name; $b.GetPixel(2, 1).Name", 'False|3x2|ffff0000|ff0000ff|ff7f7fff')
    to_windows('and as PNG, with its transparency', 'picture', "$b = New-Object Drawing.Bitmap $C::GetDataObject().GetData('PNG'); $b.GetPixel(1, 0).Name; $b.GetPixel(2, 1).A", 'ffff0000|128')
    a.p.kill(); shell.kill(); print(f'{sum(checks)} of {len(checks)} passed'); sys.exit(not all(checks))
