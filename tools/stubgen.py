"""Generate logging stub dylibs for system symbols Safari needs and Darling lacks.

usage: stubgen.py <darling root> <needs.json> <missing.json> <softlinks.json> <softframeworks.json> <prefix> <build dir>

Every stub function logs "[gap] name" to stderr on first call and returns 0.
A stub only gets Safari past the loader: it is a to-do marker, not an implementation.
Real implementations go in stubs/<library>.m, which is compiled into that library in place of the stubs it provides.
"""

import json
import os
import re
import shutil
import struct
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

root, needf, missf, softf, softfw, prefix, build = sys.argv[1:8]
need, miss = json.load(open(needf)), json.load(open(missf))
# Classes Safari looks up by name at runtime, so they appear in no import table. Found by running it.
for lib, names in json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'extra-stubs.json'))).items():
    miss['missing'].setdefault(lib, []).extend(names)
FUNCTIONS = {
    '_NSColorControlAccentIsGraphite',
    '__CFHostGetTopLevelDomain',
    '_ASCLockupViewSizeGetEstimatedSize',
    '_CPCopyBundleIdentifierAndTeamFromApplicationIdentifier',
    '_FCSafariHasWebSiteRestrictions',
}  # known functions, whatever their name looks like
FORCED = set()  # soft links are always constants, whatever their name looks like
for lib, names in json.load(open(softf)).items():
    miss['missing'].setdefault(lib, []).extend(names)
    FORCED.update(names)
CONST = re.compile(
    r'^_+(k[A-Z]|AC[A-Z]|AKA|AKP|APSEnv|ASC[AL]|CN[A-Z]|CKRe|CalculateKey|FBSScene|FCSafari|LAAuth|LAError'
    r'|MOSettings|UTType|SWCService|LSHandlerRank|SANDBOX_BUILD|DDBinder|PKUser|PKManager|NSURLErrorP'
    r'|\w*(Key|Notification|Domain|Identifier|AttributeName|IdentifierName|IsGraphite)$)'
)
# Safari tests optional classes and functions before use, but reads optional constants unchecked.
for lib, names in miss['optional'].items():
    names = [s for s in names if CONST.match(s) or s.endswith('Notification')]
    if names:
        miss['missing'].setdefault(lib, []).extend(names)
SPECIAL = {
    # WebKit is open source: WTF keeps its frozen config here and mprotects the page.
    '_os_script_config_storage': 'char os_script_config_storage[65536] __attribute__((aligned(16384)));',
}
PRELUDE = '''
#include <stdarg.h>
typedef struct objc_class *Class; typedef struct objc_object *id; typedef struct objc_selector *SEL;
typedef signed char BOOL;
extern int dprintf(int, const char *, ...); extern void *dlsym(void *, const char *);
extern const char *sel_getName(SEL); extern const char *class_getName(Class);
extern Class object_getClass(id); extern BOOL class_addMethod(Class, SEL, id (*)(id, SEL, ...), const char *);
__attribute__((objc_root_class)) @interface NSObject { Class isa; } @end
@interface NSString : NSObject @end
@interface NSView : NSObject @end
@interface NSViewController : NSObject @end
static void gap(const char *n, char *seen) { if (!*seen) { *seen = 1; dprintf(2, "[gap] %s\\n", n); } }
struct r2 { long a, b; };
#define FN(i, n) struct r2 f##i(void) __asm__(n); struct r2 f##i(void) { static char s; struct r2 z = {0, 0}; gap(n, &s); __asm__ volatile("xorps %%xmm0, %%xmm0; xorps %%xmm1, %%xmm1" ::: "xmm0", "xmm1"); return z; }
// Zero every register a result can come back in: an NSRange uses two, a rectangle's fields are floating point.
__attribute__((naked)) static id gapMethod(id self, SEL _cmd, ...) { __asm__("xorl %eax, %eax; xorl %edx, %edx; xorps %xmm0, %xmm0; xorps %xmm1, %xmm1; ret"); }
static BOOL gapResolve(Class c, SEL s, char kind) {
    const char *n = sel_getName(s);
    if (n[0] == '_' || n[0] == '.') return 0;
    dprintf(2, "[gap] %c[%s %s]\\n", kind, class_getName(c), n);
    // A completion handler must still be called: compat/completion.m knows how.
    static id (*(*completion)(SEL))(id, SEL, ...); if (!completion) completion = dlsym((void *)-2, "SOWCompletionMethod");
    id (*m)(id, SEL, ...) = completion ? completion(s) : 0;
    return class_addMethod(kind == '+' ? object_getClass((id)c) : c, s, m ? m : gapMethod, "@@:");
}
// Swift reads a type's size and copy functions from the word before its metadata, so an unknown type becomes a distinct empty
// tuple: it takes no space and copying it does nothing.
extern char emptyTuple[] __asm__("_$sytWV") __attribute__((weak_import));
struct type { void *functions; long kind, count; void *labels; long unused[4]; };
#define EMPTY_TYPE { emptyTuple, 0x301, 0, 0, {0} }
#define TYPE(i, n) __asm__(".globl " n "; " n " = _type" #i " + 8"); __attribute__((used)) struct type t##i __asm__("_type" #i) = EMPTY_TYPE;
#define ACCESSOR(i, n) static struct type t##i = EMPTY_TYPE; struct r2 f##i(void) __asm__(n); \
  struct r2 f##i(void) { static char s; gap(n, &s); struct r2 r = {(long)&t##i.kind, 0}; return r; }
// An async function that never finishes: it returns to the executor without resuming its caller.
#define ASYNC(i, n) __asm__(".data; .p2align 3; .globl " n "; " n ": .long _asyncNever - " n "; .long 64; .text"); \\
  __attribute__((used)) static const char *const a##i = "[gap async] " n;
__attribute__((used, naked)) static void asyncNever(void) __asm__("_asyncNever"); static void asyncNever(void) { __asm__("ret"); }
// For the hand-written implementations in stubs/: Swift functions called and provided from C.
#define SWIFT __attribute__((swiftcall))
#define INDIRECT __attribute__((swift_indirect_result))
#define CONTEXT __attribute__((swift_context))
#define IMPORT(result, name, symbol, args) extern SWIFT result name args __asm__("_" symbol);
#define PROVIDE(result, name, symbol, args) SWIFT result name args __asm__(symbol); SWIFT result name args
#define PROVIDE_C(result, name, symbol, args) result name args __asm__(symbol); result name args
static inline long swiftSize(long type) { return ((long **)type)[-1][8]; }
#define CLS(i, n, s) __attribute__((objc_runtime_name(n))) @interface C##i : s @end \\
  @implementation C##i \\
  + (BOOL)resolveInstanceMethod:(SEL)s { return gapResolve((Class)self, s, '-'); } \\
  + (BOOL)resolveClassMethod:(SEL)s { return gapResolve((Class)self, s, '+'); } @end
'''

# For the library inside libSystem: every process loads it before anything else, so no Objective-C and no dependencies.
PLAIN = (
    '''
extern int dprintf(int, const char *, ...);
'''
    + PRELUDE[PRELUDE.index('static void gap') : PRELUDE.index('// Zero every register')]
    + '''
#define PROVIDE(result, name, symbol, args) result name args __asm__(symbol); result name args
'''
)

VIEWS = {'NSScrollPocket'}  # views whose names do not say so; WebKit puts this one into its web view in full screen


def source(symbols, plain=False):
    out, classes = [PLAIN] if plain else [PRELUDE, 'NSString *const gap_marker = @"safari-on-windows stub";'], set()
    for i, s in enumerate(sorted(symbols)):
        m = re.match(r'_OBJC_(?:META)?CLASS_\$_(.+)', s)
        if m:
            if m[1] not in classes:
                classes.add(m[1])
                sup = (
                    'NSViewController'
                    if m[1].endswith('ViewController')
                    else 'NSView'
                    if m[1].endswith('View') or m[1] in VIEWS
                    else 'NSObject'
                )
                out.append(f'CLS({i}, "{m[1]}", {sup})')
        elif s in SPECIAL:
            out.append(SPECIAL[s])
        elif s.startswith('_OBJC_IVAR'):
            out.append(f'long v{i} __asm__("{s}") = 8;')
        elif s.startswith('_$s') and s.endswith('N') and not re.search(r'[MW]N$', s):
            out.append(f'TYPE({i}, "{s}")')
        elif s.startswith('_$s') and s.endswith('Ma'):
            out.append(f'ACCESSOR({i}, "{s}")')
        elif s.startswith('_$s') and s.endswith('Tu'):
            out.append(f'ASYNC({i}, "{s}")')
        elif s.startswith('_OBJC_EHTYPE') or (s.startswith('_$s') and re.search(r'(M[npcQV]|W[PC]|T[qblnu]|N)$', s)):
            out.append(f'long d{i}[64] __asm__("{s}") = {{0}};')
        elif (
            not s.startswith('_$s')
            and s not in FUNCTIONS
            and (CONST.match(s) or s in FORCED or s == '_ASAttributeContentVersion')
        ):
            out.append(f'NSString *const k{i} __asm__("{s}") = @"{s.lstrip("_")}";')
        else:
            out.append(f'FN({i}, "{s}")')
    return '\n'.join(out) + '\n'


F = root + '/System/Library/Frameworks/'
LINK = [
    root + '/usr/lib/libSystem.B.dylib',
    root + '/usr/lib/libobjc.A.dylib',
    F + 'CoreFoundation.framework/Versions/A/CoreFoundation',
    F + 'Foundation.framework/Versions/C/Foundation',
]

LOW = 'wrap-libSystem.B.dylib'  # plain C, no dependencies


def run(*cmd):
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode:
        raise RuntimeError(r.stderr[:400])


def mark_moved(path):
    """Change the last character of the library's own ID to '~' in place and return the new ID."""
    b = bytearray(open(path, 'rb').read())
    o = 32
    for _ in range(struct.unpack_from('<I', b, 16)[0]):
        cmd, size = struct.unpack_from('<II', b, o)
        if cmd == 0xD:
            at = o + struct.unpack_from('<I', b, o + 8)[0]
            end = b.index(0, at)
            b[end - 1] = ord('~')
            open(path, 'wb').write(b)
            return b[at:end].decode()
        o += size
    raise RuntimeError('no LC_ID_DYLIB')


STUBS = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'stubs')


def compile_stub(name, install, symbols, dest, original=None, link=()):
    """Build a stub dylib. With `original`, wrap that library: re-export all of it and add the missing symbols."""
    try:
        src, extra = f'{build}/{name}.m', list(link)
        own = f'{STUBS}/{re.sub("^(wrap|soft)-", "", name)}.m'
        own = open(own).read() if os.path.exists(own) else ''
        symbols = set(symbols) - set(re.findall(r'PROVIDE(?:_C)?\([^"]*"([^"]+)"', own))
        for c in re.findall(r'^@implementation (\w+)', own, re.M):
            symbols = {
                s
                for s in symbols
                if s not in ('_OBJC_CLASS_$_' + c, '_OBJC_METACLASS_$_' + c) and not s.startswith(f'_OBJC_IVAR_$_{c}.')
            }
        open(src, 'w').write(source(symbols, name == LOW) + own)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        if original:
            # Same-length name, so the ID always fits in the header; same folder, so bundle lookups still work.
            tmp = f'{build}/{name}.orig'
            run('llvm-lipo', original, '-thin', 'x86_64', '-output', tmp)
            moved = os.path.join(os.path.dirname(dest), os.path.basename(mark_moved(tmp)))
            shutil.copyfile(tmp, moved)
            extra = ['-Wl,-reexport_library,' + moved]
        libs = [l for l in LINK if os.path.realpath(l) != original and name != LOW]
        if ', NSView' in open(src).read():
            libs.append(F + 'AppKit.framework/Versions/C/AppKit')
        if os.path.lexists(dest):
            os.remove(dest)
        run(
            'clang',
            '-target',
            'x86_64-apple-macos13',
            '-w',
            '-O1',
            '-fno-builtin',
            '-nostdlib',
            '-dynamiclib',
            '-fuse-ld=lld',
            '-Wl,-platform_version,macos,13.0,13.0',
            '-Wl,-syslibroot,' + root,
            '-Wl,-no_fixup_chains',
            '-Wl,-undefined,dynamic_lookup',
            '-install_name',
            install,
            src,
            *extra,
            *libs,
            '-o',
            dest,
        )
        return name, len(symbols), None
    except RuntimeError as e:
        return name, len(symbols), str(e)


os.makedirs(build, exist_ok=True)
jobs = []
for lib, symbols in miss['missing'].items():
    if lib[0] != '/':
        print('not provided by Safari\'s own copy:', len(symbols), symbols[:5])
        continue
    # libSystem must stay the real one: dyld treats it specially. Extend a small library that it re-exports instead.
    install = '/usr/lib/system/libsystem_featureflags.dylib' if lib == '/usr/lib/libSystem.B.dylib' else lib
    original = os.path.realpath(root + install)
    jobs.append(
        (
            'wrap-' + os.path.basename(lib),
            install,
            set(symbols),
            prefix + original[len(os.path.realpath(root)) :],
            original,
        )
    )
for _, _, lib in miss['absent']:
    # Safari tests optional classes and functions before use, but reads optional constants unchecked.
    # WebKit's test for svm_load_model is the wrong way round: without the function it calls it, with it it does
    # without.
    symbols = set(need[lib][0]) | {
        s for s in need[lib][1] if CONST.match(s) or s.endswith('Notification') or s.startswith('_svm_')
    }
    if symbols or need[lib][2]:
        jobs.append((os.path.basename(lib), lib, symbols, prefix + lib))
# Frameworks Safari opens at runtime. dlsym on one also searches what it re-exports, so all share one library of
# symbols.
soft = json.load(open(softfw))
SOFT = '/usr/local/lib/libsafari_soft.dylib'
FUNCTIONS.update('_' + s for s in soft['functions'])
compile_stub(
    'soft', SOFT, {'_OBJC_CLASS_$_' + c for c in soft['classes']} | {'_' + s for s in soft['symbols']}, prefix + SOFT
)
planned = {j[1] for j in jobs}
for path in soft['libraries']:
    m = re.match(
        r'(/System/Library/(?:Private)?Frameworks/([^/]+)\.framework)/(?:\2|Versions/A/\2|Contents/MacOS/\2)$', path
    )
    if not m:
        continue
    install = f'{m[1]}/Versions/A/{m[2]}'
    if not os.path.isdir(root + m[1]) and install not in planned:
        planned.add(install)
        jobs.append(
            ('soft-' + m[2], install, set(), prefix + install, None, ['-Wl,-reexport_library,' + prefix + SOFT])
        )
    if not os.path.isdir(root + m[1]):
        link = prefix + m[1] + '/' + m[2]
        os.makedirs(prefix + m[1], exist_ok=True)
        if not os.path.lexists(link):
            os.symlink('Versions/A/' + m[2], link)
with ThreadPoolExecutor(8) as ex:
    res = list(ex.map(lambda j: compile_stub(*j), jobs))
bad = [r for r in res if r[2]]
for r in bad[:4]:
    print('FAILED', r[0], r[2])
print(f'{len(res) - len(bad)}/{len(res)} libraries built, {sum(r[1] for r in res if not r[2])} stubbed symbols')
sys.exit(bool(bad))
