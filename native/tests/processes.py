"""What the processes of one Cider instance use.
python tests/processes.py INSTANCE [--each]
"""

import ctypes as c
import re
import sys

k = c.WinDLL('kernel32', use_last_error=True)
nt = c.WinDLL('ntdll')
k.OpenProcess.restype = k.OpenThread.restype = k.CreateToolhelp32Snapshot.restype = c.c_void_p


class Proc(c.Structure):
    _fields_ = [
        ('size', c.c_uint32),
        ('_', c.c_uint32),
        ('pid', c.c_uint32),
        ('heap', c.c_void_p),
        ('module', c.c_uint32),
        ('threads', c.c_uint32),
        ('parent', c.c_uint32),
        ('priority', c.c_long),
        ('flags', c.c_uint32),
        ('exe', c.c_wchar * 260),
    ]


class Thread(c.Structure):
    _fields_ = [
        ('size', c.c_uint32),
        ('_', c.c_uint32),
        ('tid', c.c_uint32),
        ('pid', c.c_uint32),
        ('base', c.c_long),
        ('delta', c.c_long),
        ('flags', c.c_uint32),
    ]


class Memory(c.Structure):
    _fields_ = [('size', c.c_uint32), ('faults', c.c_uint32)] + [
        (n, c.c_size_t)
        for n in (
            'peak',
            'working',
            'a',
            'b',
            'd',
            'e',
            'commit',
            'peak_commit',
            'private',
            'private_working',
            'shared_commit',
        )
    ]


class Text(c.Structure):
    _fields_ = [('length', c.c_uint16), ('most', c.c_uint16), ('text', c.c_wchar_p)]


def every(kind, flag, first, next_):
    s = c.c_void_p(k.CreateToolhelp32Snapshot(flag, 0))
    e = kind()
    e.size = c.sizeof(kind)
    more = first(s, c.byref(e))
    while more:
        yield kind.from_buffer_copy(e)
        more = next_(s, c.byref(e))
    k.CloseHandle(s)


def command(h):
    b = c.create_string_buffer(70000)
    return Text.from_buffer(b).text or '' if nt.NtQueryInformationProcess(h, 60, b, 70000, None) == 0 else ''


def processes(instance):
    """[pid, name, private MB, of that in RAM MB, handles, threads, cpu seconds]"""
    all_ = [p for p in every(Proc, 2, k.Process32FirstW, k.Process32NextW) if p.exe in ('cider.exe', 'ciderserver.exe')]
    h = {p.pid: c.c_void_p(k.OpenProcess(0x1400, 0, p.pid)) for p in all_}
    roots = {
        p.pid
        for p in all_
        if h[p.pid]
        and re.search(rf'(--instance {instance}|ciderserver {instance}(-[0-9a-f]{{8}})?) ', command(h[p.pid]) + ' ')
    }
    mine = {p.pid: p for p in all_ if p.pid in roots or p.parent in roots}
    names = {}
    for t in every(Thread, 4, k.Thread32First, k.Thread32Next):
        if t.pid in mine and t.pid not in names:
            x = c.c_void_p(k.OpenThread(0x800, 0, t.tid))
            d = c.c_wchar_p()
            if x and k.GetThreadDescription(x, c.byref(d)) >= 0 and d.value:
                names[t.pid] = d.value
            k.CloseHandle(x)
    out = []
    for pid, p in mine.items():
        m = Memory()
        m.size = c.sizeof(m)
        n = c.c_uint32()
        t = (c.c_uint64 * 4)()
        k.K32GetProcessMemoryInfo(h[pid], c.byref(m), m.size)
        k.GetProcessHandleCount(h[pid], c.byref(n))
        k.GetProcessTimes(h[pid], *(c.byref(t, 8 * i) for i in range(4)))
        out += [
            [
                pid,
                names.get(pid, p.exe),
                m.private >> 20,
                m.private_working >> 20,
                n.value,
                p.threads,
                (t[2] + t[3]) / 1e7,
            ]
        ]
    for x in h.values():
        k.CloseHandle(x)
    return out


def switches(pids):
    """how often a thread of these processes has begun to run so far; how long all of the PC's processors have
    been busy and idle, in seconds
    """
    size = 4 << 20
    while True:
        b = c.create_string_buffer(size)
        n = c.c_uint32()
        if nt.NtQuerySystemInformation(5, b, size, c.byref(n)) == 0:
            break
        size *= 2
    at = total = 0
    m = memoryview(b)

    def u32(o):
        return int.from_bytes(m[o : o + 4], 'little')

    while True:
        if u32(at + 0x50) in pids:
            total += sum(u32(at + 0x100 + i * 0x50 + 0x40) for i in range(u32(at + 4)))
        if not u32(at):
            break
        at += u32(at)
    t = (c.c_uint64 * 3)()
    k.GetSystemTimes(*(c.byref(t, 8 * i) for i in range(3)))
    return total, (t[1] + t[2] - t[0]) / 1e7, t[0] / 1e7


if __name__ == '__main__':
    t = processes(sys.argv[1])
    print(
        f'{len(t)} processes, private {sum(p[2] for p in t)} MB, of that in RAM {sum(p[3] for p in t)} MB, cpu {sum(p[6] for p in t):.1f} s'
    )
    if '--each' in sys.argv:
        print(
            '\n'.join(
                f'{p[0]:6} {p[1][:44]:44} {p[2]:5} MB  in RAM {p[3]:5} MB  handles {p[4]:5}  threads {p[5]:3}  cpu {p[6]:.1f} s'
                for p in sorted(t, key=lambda p: -p[2])
            )
        )
