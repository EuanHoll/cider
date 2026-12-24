"""Turn the Framework7 icons (MIT, github.com/framework7io/framework7-icons) into the symbol file
compat/symbols.m reads. Usage: symbols.py <package.tgz> <symbols.txt>. One line per icon: name, fill rule (E
even-odd, N non-zero), path in a 56 x 56 box, y down.
"""

import re
import sys
import tarfile

out = []
with tarfile.open(sys.argv[1]) as t:
    for m in sorted(t, key=lambda m: m.name):
        if not re.fullmatch(r'package/svg/\w+\.svg', m.name):
            continue
        svg = t.extractfile(m).read().decode()
        path = re.search(r'\sd="([^"]*)"', svg)
        if not path:
            continue
        move = re.search(r'translate\(\s*([-\d.]+)[ ,]*([-\d.]*)', svg)
        offset = [float(v or 0) for v in move.groups()] if move else [0, 0]
        words, axis = [], 0
        for w in re.findall(r'[MLCZz]|-?(?:\d+\.?\d*|\.\d+)(?:e-?\d+)?', path[1]):
            if w.isalpha():
                words.append(w.upper())
                axis = 0
            else:
                words.append(f'{float(w) + offset[axis]:.2f}'.rstrip('0').rstrip('.'))
                axis ^= 1
        out.append(f"{m.name[12:-4]} {'E' if 'evenodd' in svg else 'N'} {' '.join(words)}\n")
    licence = t.extractfile('package/LICENSE').read().decode()
with open(sys.argv[2], 'w', newline='\n') as f:
    f.writelines('# ' + l + '\n' for l in licence.splitlines())
    f.writelines(out)
print(len(out), 'symbols')
