"""What kinds of Windows handles the Mac programs of this checkout hold.
python native/tests/media/handles.py [part of a program's name]
"""

import collections
import ctypes
import struct
import sys
from ctypes import wintypes as w

nt, k32 = ctypes.windll.ntdll, ctypes.windll.kernel32
k32.OpenProcess.restype = w.HANDLE
k32.GetCurrentProcess.restype = w.HANDLE
names = {}


def kinds(pid):
    p = w.HANDLE(k32.OpenProcess(0x400 | 0x40, False, pid))
    size = 1 << 20
    got = w.ULONG()
    while True:
        b = ctypes.create_string_buffer(size)
        s = nt.NtQueryInformationProcess(p, 51, b, size, ctypes.byref(got)) & 0xFFFFFFFF
        if s != 0xC0000004:
            break
        size = got.value + (1 << 16)
    if s:
        return {}
    n = struct.unpack_from('<Q', b, 0)[0]
    found = collections.Counter()
    for i in range(n):
        h, _, _, access, kind, _, _ = struct.unpack_from('<QQQIIII', b, 16 + i * 40)
        if kind not in names:
            d = w.HANDLE()
            if k32.DuplicateHandle(p, w.HANDLE(h), w.HANDLE(k32.GetCurrentProcess()), ctypes.byref(d), 0, False, 2):
                t = ctypes.create_string_buffer(4096)
                if not nt.NtQueryObject(d, 2, t, 4096, None):
                    names[kind] = ctypes.wstring_at(
                        struct.unpack_from('<Q', t, 8)[0], struct.unpack_from('<H', t, 0)[0] // 2
                    )
                k32.CloseHandle(d)
        found[names.get(kind, kind)] += 1
    k32.CloseHandle(p)
    return found


if __name__ == '__main__':
    want = sys.argv[1] if len(sys.argv) > 1 else ''
    sys.argv[1:] = []
    from stream import processes

    for n in processes():
        if want in n:
            print(n, dict(kinds(int(n.rsplit('-', 1)[1])).most_common(8)))
