"""Compares two folders of Mac files on Windows: names, contents and links.
python tests/trees.py <folder> <folder> [folder inside both]
"""

import concurrent.futures
import ctypes
import hashlib
import os
import struct
import sys
from ctypes import wintypes as w

k = ctypes.WinDLL('kernel32', use_last_error=True)
k.CreateFileW.restype = w.HANDLE
k.CreateFileW.argtypes = [w.LPCWSTR, w.DWORD, w.DWORD, w.LPVOID, w.DWORD, w.DWORD, w.HANDLE]
k.DeviceIoControl.argtypes = [w.HANDLE, w.DWORD, w.LPVOID, w.DWORD, w.LPVOID, w.DWORD, w.LPDWORD, w.LPVOID]
k.CloseHandle.argtypes = [w.HANDLE]


def long(p):
    return '\\\\?\\' + os.path.abspath(p) if not p.startswith('\\\\') else p


def link(p):  # what a link points to; None if it is another kind of mark
    h = k.CreateFileW(p, 0x80, 7, None, 3, 0x02200000, None)
    b = ctypes.create_string_buffer(16384)
    n = w.DWORD()
    ok = k.DeviceIoControl(h, 0x900A8, None, 0, b, 16384, ctypes.byref(n), None)
    k.CloseHandle(h)
    tag, size, _, at, length = struct.unpack_from('<IHHHH', b.raw)
    # Windows' own kind, which WSL sometimes makes
    if ok and tag == 0xA000000C:
        return b.raw[20 + at : 20 + at + length].decode('utf-16le').replace('\\', '/')
    return b.raw[12 : 8 + size].decode() if ok and tag == 0xA000001D else f'mark {tag:x}'


def listing(top):
    top = long(top)
    out, files, dirs = {}, [], [top]
    while dirs:
        for e in os.scandir(dirs.pop()):
            s = e.stat(follow_symlinks=False)
            name = e.path[len(top) + 1 :].replace('\\', '/')
            if s.st_file_attributes & 0x400:
                out[name] = 'link to ' + link(e.path)
            elif s.st_file_attributes & 0x10:
                out[name] = 'folder'
                dirs.append(e.path)
            else:
                files.append((name, e.path))

    def sha(f):
        with open(f[1], 'rb') as x:
            return f[0], hashlib.file_digest(x, 'sha256').hexdigest()

    with concurrent.futures.ThreadPoolExecutor(6) as pool:
        out.update(pool.map(sha, files))
    return out


def compare(a, b):
    return [
        f'{n}: {a.get(n, "missing")} / {b.get(n, "missing")}'
        for n in sorted(a.keys() | b.keys())
        if a.get(n) != b.get(n)
    ]


if __name__ == '__main__':
    a, b = (listing(os.path.join(x, *sys.argv[3:4])) for x in sys.argv[1:3])
    d = compare(a, b)
    print(len(a), len(b), 'entries;', len(d), 'differences')
    print('\n'.join(d[:15]))
