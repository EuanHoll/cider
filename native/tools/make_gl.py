"""Writes libGL.dylib's source: python make_gl.py gl.xml names > libGL.c, with the names that Darling's
libGL.dylib exports. Each function puts its arguments into 8 bytes each and has cider call the driver's (Windows
passes every argument in one register or 8 bytes of stack, so cider needs no signatures). gl.xml: Khronos'
OpenGL registry, Apache 2.0.
"""

import re
import sys
import xml.etree.ElementTree as X

functions = {}
for c in X.parse(sys.argv[1]).getroot().find('commands'):

    def split(e):
        return re.sub(r'\b(const|struct)\b', '', ''.join(e.itertext())[: -len(e.findtext('name'))]).strip()

    functions[c.find('proto').findtext('name')] = split(c.find('proto')), [split(p) for p in c.findall('param')]


def kind(t):
    if '*' in t or t in ('GLsync', 'GLeglImageOES', 'GLeglClientBufferEXT', 'GLhandleARB'):
        return 'P'
    return {
        'GLfloat': 'float',
        'GLclampf': 'float',
        'GLdouble': 'double',
        'GLclampd': 'double',
        'GLboolean': 'unsigned char',
        'GLubyte': 'unsigned char',
        'GLbyte': 'signed char',
        'GLchar': 'char',
        'GLshort': 'short',
        'GLushort': 'unsigned short',
        'GLhalfNV': 'unsigned short',
        'GLint64': 'long long',
        'GLuint64': 'unsigned long long',
        'GLint64EXT': 'long long',
        'GLuint64EXT': 'unsigned long long',
        'GLintptr': 'long long',
        'GLsizeiptr': 'long long',
        'GLintptrARB': 'long long',
        'GLsizeiptrARB': 'long long',
        'GLvdpauSurfaceNV': 'long long',
        'GLint': 'int',
        'GLuint': 'int',
        'GLsizei': 'int',
        'GLenum': 'int',
        'GLbitfield': 'int',
        'GLfixed': 'int',
        'GLclampx': 'int',
        'void': 'void',
    }[t]


print('''#include "gl.h"
#include <elfcalls.h>
#include <stdint.h>
extern const struct elf_calls *_elfcalls;
typedef uint64_t u64; typedef void *P;
static u64 (*gl_call)(u64 what, const u64 *a, u64 n);
__attribute__((constructor)) static void find(void) { P lib = _elfcalls ? _elfcalls->dlopen("cider-gl") : 0; if (lib) gl_call = _elfcalls->dlsym(lib, "gl_call"); }
static u64 look(u64 *f, const char *name, const u64 *a, u64 n) { u64 s[4] = {(u64)name}; if (!gl_call || !(*f = gl_call(GL_FIND, s, 4))) return 0; return gl_call(*f, a, n); }
#define F(x) (((union { u64 u; float f; }){.f = x}).u)
#define D(x) (((union { u64 u; double d; }){.d = x}).u)
#define GO(name, n) static u64 f; return f ? gl_call(f, s, n) : look(&f, name, s, n)
#define SKIP(name) u64 name(void) { return 0; }''')
for name in open(sys.argv[2]).read().split():
    result, parameters = functions.get(name, (None, []))
    if name == 'glViewport':
        print(
            'void glViewport(int x, int y, int w, int h) { u64 s[4] = {x, y, w, h}; if (gl_call) gl_call(GL_SET_VIEWPORT, s, 4); }'
        )
        continue
    # Without a known signature, with a function of the Mac's for the driver to call, or with a float as the
    # result: does nothing.
    if result is None or any('PROC' in p for p in [result, *parameters]) or kind(result) == 'float':
        print(f'SKIP({name})')
        continue
    kinds = [kind(p) for p in parameters]
    r = {'void': 'u64', 'P': 'unsigned' if result == 'GLhandleARB' else 'P'}.get(kind(result), kind(result))
    r = 'u64' if r == 'unsigned' else r
    arguments = ', '.join(f'{k} a{i}' for i, k in enumerate(kinds)) or 'void'
    slots = (
        ', '.join({'float': f'F(a{i})', 'double': f'D(a{i})'}.get(k, f'(u64)a{i}') for i, k in enumerate(kinds)) or '0'
    )
    print(f'{r} {name}({arguments}) {{ u64 s[{max(4, len(kinds))}] = {{{slots}}}; GO("{name}", {len(kinds)}); }}')
