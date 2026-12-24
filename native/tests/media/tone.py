"""Runs tests/bin/tone silently and checks the recording.

python native/tests/media/tone.py [silent]   silent: through Windows' output, muted, nothing recorded
"""

import array
import glob
import math
import os
import pathlib
import subprocess
import sys
import tempfile

here = pathlib.Path(__file__).resolve().parent
exe = here.parents[1] / 'build' / 'cider.exe'


def heard(file):
    """(seconds, pitch, gaps, loudness) of a recording by src/sound.cpp: 32-bit float; a gap is 1 ms of nothing
    between sound
    """
    b = open(file, 'rb').read()
    channels, rate = b[22], int.from_bytes(b[24:28], 'little')
    a = array.array('f')
    b = b[68:]
    a.frombytes(b[: len(b) // 4 * 4])
    a = a[::channels]
    loud = [i for i, v in enumerate(a) if abs(v) > 0.003]
    if not loud:
        return 0, 0, 0, 0
    a = a[loud[0] : loud[-1] + 1]
    step = max(rate // 1000, 1)
    gaps = 0
    quiet = False
    for i in range(0, len(a) - step, step):
        q = max(map(abs, a[i : i + step])) < 0.0005
        gaps += q and not quiet
        quiet = q
    up = sum(1 for x, y in zip(a, a[1:]) if x < 0 <= y)
    return len(a) / rate, up * rate / len(a), gaps, math.sqrt(sum(v * v for v in a) / len(a))


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as t:
        env = dict(
            os.environ,
            CIDER_BACKGROUND='1',
            **({'CIDER_SOUND': 'silent'} if 'silent' in sys.argv else {'CIDER_SOUND_FILE': t + '\\s'}),
        )
        r = subprocess.run([exe, here.parent / 'bin' / 'tone'], env=env, capture_output=True, text=True, timeout=60)
        print(r.stdout + r.stderr[-1500:])
        ok = r.returncode == 0
        for f in glob.glob(t + '\\*.wav'):
            s, p, g, l = heard(f)
            print(f'{s:.2f} s, {p:.1f} Hz, {g} gaps, loudness {l:.3f}')
            ok &= s > 1.8 and abs(p - 440) < 2 and g == 0
        print('PASS' if ok else 'FAIL')
        sys.exit(not ok)
