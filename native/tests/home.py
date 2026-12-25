"""Where Safari keeps the user's files: the Mac home folder in native/root."""

import os
import pathlib

# As user_name() in src/files_names.cpp makes it: "My PC-1" is mypc1
name = ''.join(c for c in os.environ['USERNAME'] if c.isascii() and c.isalnum()).lower()
if not name or name[0].isdigit() or name == 'root':
    name = 'user'
library = pathlib.Path(__file__).resolve().parent.parent / 'root/Users' / name / 'Library'
