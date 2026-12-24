"""Shows where a Mac program ran out of stack: Windows cannot tell the program itself, as that takes stack too.
python tools/overflow.py PID
Waits as a debugger; when a thread faults without room below its stack pointer, it
gets a new stack and an impossible address to go on at, so that cider prints its crash report with the calls
that led there.
"""

import ctypes as c
import sys
from ctypes import wintypes as w

k = c.WinDLL('kernel32', use_last_error=True)
k.OpenProcess.restype = k.OpenThread.restype = w.HANDLE
k.VirtualAllocEx.restype = c.c_uint64
k.VirtualAllocEx.argtypes = [w.HANDLE, c.c_void_p, c.c_size_t, w.DWORD, w.DWORD]
for f in (k.GetThreadContext, k.SetThreadContext):
    f.argtypes = [w.HANDLE, c.c_void_p]
k.VirtualQueryEx.argtypes = [w.HANDLE, c.c_void_p, c.c_void_p, c.c_size_t]
k.CloseHandle.argtypes = [w.HANDLE]
pid = int(sys.argv[1])
process = k.OpenProcess(0x1FFFFF, 0, pid)
event = (c.c_uint8 * 256)()
caught = 0
if not k.DebugActiveProcess(pid):
    sys.exit(f'cannot attach: {c.get_last_error()}')
k.DebugSetProcessKillOnExit(0)


def at(o, t):
    return t.from_buffer(event, o).value


while k.WaitForDebugEvent(event, 0xFFFFFFFF):
    kind, tid, go = at(0, c.c_uint32), at(8, c.c_uint32), 0x10002
    if kind == 1:  # an exception: code at 16, whether for the first time after the record (152 bytes)
        code, first = at(16, c.c_uint32), at(168, c.c_uint32)
        go = 0x10002 if code == 0x80000003 else 0x80010001
        if code == 0xC0000005 and first:
            raw = (c.c_uint8 * (1232 + 16))()
            base = (c.addressof(raw) + 15) & ~15
            h = k.OpenThread(0x1FFFFF, 0, tid)
            c.c_uint32.from_address(base + 0x30).value = 0x10000B
            k.GetThreadContext(h, base)
            rsp = c.c_uint64.from_address(base + 0x98)
            m = (c.c_uint64 * 6)()
            k.VirtualQueryEx(process, rsp.value - 6000, m, 48)
            state, protect = c.c_uint32.from_buffer(m, 32).value, c.c_uint32.from_buffer(m, 36).value
            if state != 0x1000 or protect & 1 or protect & 0x100:
                caught += 1
                print(
                    f'thread {tid} has no stack left at {rsp.value:x}, rip {c.c_uint64.from_address(base + 0xF8).value:x}',
                    flush=True,
                )
                rsp.value = k.VirtualAllocEx(process, None, 1 << 20, 0x3000, 4) + (1 << 20) - 0x100
                c.c_uint64.from_address(base + 0xF8).value = 0x10
                k.SetThreadContext(h, base)
                go = 0x10002
            k.CloseHandle(h)
        elif not first or code not in (0xC0000005, 0x80000003, 0x406D1388, 0xE06D7363):
            print(
                f'thread {tid}: {code:x} at {at(32, c.c_uint64):x}, {at(48, c.c_uint64):x} {at(56, c.c_uint64):x}, {"first" if first else "second"} chance',
                flush=True,
            )
    k.ContinueDebugEvent(pid, tid, go)
    if kind == 5:
        print(f'ended with {at(16, c.c_uint32):x}')
        break
