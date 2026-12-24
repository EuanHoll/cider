"""Asks running Mac programs of this checkout for the call stacks of all their threads.

They must have been started with CIDER_DUMP=0 in the environment. The stacks appear where the program's
messages go.
python native/tests/stacks.py part-of-the-name-or-process-number
"""

import ctypes
import sys
from ctypes import wintypes as w


def ask(want):
    k = ctypes.windll.kernel32
    k.OpenEventW.restype = w.HANDLE
    sys.path.insert(0, __file__.replace('stacks.py', 'media'))
    keep, sys.argv = sys.argv, sys.argv[:1]
    from stream import processes

    sys.argv = keep
    for n in processes():
        if want in n:
            h = w.HANDLE(k.OpenEventW(2, False, 'Local\\cider-dump-' + n.rsplit('-', 1)[1]))
            print(n, 'asked' if h and k.SetEvent(h) else 'does not listen')


if __name__ == '__main__':
    ask(sys.argv[1])
