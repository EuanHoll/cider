"""Puts the site together: make.py <Cider Setup.exe> <folder>. The page gets the program's size and SHA-256; the
program itself is in the release on GitHub. card.png is the picture for links to it.
"""

import hashlib
import pathlib
import shutil
import sys

here = pathlib.Path(__file__).resolve().parent
setup, out = map(pathlib.Path, sys.argv[1:])
out.mkdir(parents=True, exist_ok=True)
data = setup.read_bytes()
assert data.endswith(b'CIDER PACKAGE 1\n'), 'not the whole program (native/setup/pack.cmd makes it)'
page = (here / 'index.html').read_text('utf8')
for a, b in (
    ('@FILE@', 'https://github.com/EuanHoll/cider/releases/download/v1.0/Cider-Setup.exe'),
    ('@SIZE@', f'{len(data) / 1e6:.0f}'),
    ('@SHA@', hashlib.sha256(data).hexdigest()),
):
    assert a in page
    page = page.replace(a, b)
(out / 'index.html').write_text(page, 'utf8', newline='\n')
for f in (
    'cider.svg',
    'safari.webp',
    'setup.webp',
    'card.png',
    'pixel.woff2',
    'text.woff2',
    'fonts.txt',
    'style.css',
    'page.js',
    'scene.js',
):
    shutil.copyfile(here / f, out / f)
