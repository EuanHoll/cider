#!/bin/bash
# Compiles the parts of Apple's open-source XNU kernel that darlingserver uses ("duct tape": Mach ports,
# messages, MIG servers, psynch, semaphores) into a Windows library: build/xnu/xnu.lib. Run inside WSL; only the
# build needs it. XNU assumes a 64-bit `long`, which Windows compilers do not have; clang's "cygnus" target
# does, and still makes ordinary Windows object files with the Windows calling convention, so the library links
# into cider.exe directly. Sources (fetched, not in git): darlingserver (GPLv3, XNU parts APSL) and migcom
# (APSL).
set -e
OUT=$(cd "$(dirname "$0")/.." && pwd)/build/xnu
W=${WORK:-/root/native}
SRC=${DARLING_SRC:-/root/src/darling}
get() {
    [ -d $W/$1/.git ] || {
        mkdir -p $W/$1
        git -C $W/$1 init -q
        git -C $W/$1 fetch -q --depth 1 https://github.com/darlinghq/$2.git $3
        git -C $W/$1 checkout -q FETCH_HEAD
    }
}
get darlingserver darlingserver 3a74662d59e447a26efa0be149d4badc4cf72501
# a message between two waits for a port set woke nobody; ports for a program that started before launchd's
# services; what a shut-in program may send; a port set whose news nobody read stayed silent
for P in darlingserver later-ports message-filter port-set-told; do
    P=$(cd "$(dirname "$0")/../patches" && pwd)/$P.patch
    git -C $W/darlingserver apply --reverse --check $P 2>/dev/null || git -C $W/darlingserver apply $P
done
# (bootstrap_cmds has links to ../../Developer, so it sits at the same depth as in Darling's tree)
mkdir -p $W/tree/src/external
ln -sfn $SRC/Developer $W/tree/Developer
get tree/src/external/bootstrap_cmds darling-bootstrap_cmds 1e4960bc6d77b2ee6799894f8df743e6f1ecd3e7
D=$W/darlingserver
T=$D/duct-tape
M=$W/tree/src/external/bootstrap_cmds
G=$W/xnu-build
mkdir -p $OUT $G/{obj,include/darlingserver,internal-include/darlingserver}

# migcom, the interface compiler (bison and flex are unpacked next to it, not installed)
if [ ! -x $G/migcom ]; then
    P=$W/tools
    mkdir -p $P
    (
        cd $P
        [ -x usr/bin/bison ] || {
            apt-get download bison flex m4 libsigsegv2 2>/dev/null
            for d in *.deb; do
                dpkg -x $d .
            done
        }
    )
    export LD_LIBRARY_PATH=$P/usr/lib/x86_64-linux-gnu BISON_PKGDATADIR=$P/usr/share/bison M4=$P/usr/bin/m4
    $P/usr/bin/bison -o $G/parser.c --defines=$G/parser.h $M/migcom.tproj/parser.y
    $P/usr/bin/flex -o $G/lexer.c $M/migcom.tproj/lexxer.l
    (
        cd $M
        clang -std=c99 -w -Wno-implicit-function-declaration -DDARLING -D__private_extern__= \
            -D__LITTLE_ENDIAN__=1 -Du_int=unsigned -D__int64_t=int64_t -D__int32_t=int32_t \
            -D__darwin_natural_t=unsigned -D__uint32_t=uint32_t -D__uint16_t=uint16_t -D__uint64_t=uint64_t \
            -D_BSD_I386__TYPES_H_ '-DMIG_VERSION="1.0"' \
            -I$SRC/basic-headers -Idarling/include -Imigcom.tproj -I$G -Idarling/include/mach $(ls \
                migcom.tproj/*.c | grep -v handler.c) darling/src/xtracemig.c $G/parser.c $G/lexer.c -o $G/migcom
    )
fi
python3 $D/scripts/generate-rpc-wrappers.py $G/include/darlingserver/rpc.h \
    $G/internal-include/darlingserver/rpc.internal.h $G/rpc.c '"rpc.h"'
printf '#define LINUX_SIGRTMIN 34\n#define LINUX_SIGRTMAX 64\n' >$G/include/rtsig.h

# definitions, .defs files and source files as in darlingserver's own CMakeLists.txt
python3 - $T/CMakeLists.txt $G <<'P'
import re, sys
s = re.sub(r'(?m)#.*$', '', open(sys.argv[1]).read()); g = sys.argv[2]
open(g + '/defs', 'w').write(' '.join('-D' + d for d in re.search(r'add_compile_definitions\((.*?)\)', s, re.S)[1].split()))
open(g + '/migs', 'w').write('\n'.join(dict.fromkeys(d for d in re.findall(r'\bmig\((.*?)\)', s) if 'default_pager' not in d)) + '\n')
src = re.sub(r'\$<IF:.*rtclock\.c>', 'xnu/osfmk/i386/rtclock.c', re.search(r'add_library\(darlingserver_duct_tape STATIC(.*?)\n\)', s, re.S)[1])
open(g + '/sources', 'w').write('\n'.join(x.replace('${CMAKE_CURRENT_BINARY_DIR}', g) for x in src.split()) + '\n')
P
cd $T
INC="-Idefines -Ixnu/osfmk -Ixnu/bsd -Ixnu/libkern -Ixnu/osfmk/libsa -Ixnu/pexpert -Ixnu/iokit -Ixnu/EXTERNAL_HEADERS -Ixnu -I$G/xnu/osfmk -I$G/include"
export INC G T D M SRC DEFS="$(cat $G/defs)" MIGCOM=$G/migcom MIGCC=clang
one_mig() {
    d=$1
    o=$G/${d%.defs}
    mkdir -p $(dirname $o)
    case $d in *UNDReply*) u=User v=Server ;; *) u=_user v=_server ;; esac
    [ -s $o$v.c ] || bash $M/migcom.tproj/mig.sh -arch x86_64 -target x86_64-apple-macos13 -n -user $o$u.c \
        -header $o.h -server $o$v.c -sheader $o$v.h -xtracemig $o.xtrace $DEFS $INC $T/$d || echo "MIG FAILED $d"
}
export -f one_mig
export W
xargs -P16 -I{} bash -c 'one_mig {}' <$G/migs
# What the code expects from a C library and from Linux is in src/xnu_env.cpp, under names of its own. (clang
# must not treat malloc as built in: it would turn malloc + memset into a call to the real calloc, whose memory
# xnu_free can't free.)
for x in malloc calloc realloc free aligned_alloc open close read dup mmap munmap ftruncate memfd_create \
    clock_gettime getrandom sysinfo sysconf \
    get_nprocs get_nprocs_conf getenv printf vprintf puts putchar fflush stdout snprintf vsnprintf abort \
    syscall; do
    echo "#pragma redefine_extname $x xnu_$x"
done >$G/renames.h
echo '#ifndef __cplusplus
void *malloc(unsigned long), *calloc(unsigned long, unsigned long), *realloc(void *, unsigned long);
#endif' >>$G/renames.h # some files call these without declaring them
one_cc() {
    f=$1
    o=$G/obj/$(echo ${f#$G/} | tr -d . | tr '/+' '__').o
    X="-I$D/internal-include"
    case $f in pthread/*) X="-Ipthread" ;; *.cpp) X="-std=c++17 -emit-llvm" ;; esac
    [ $o -nt $f ] && return 0
    clang --target=x86_64-pc-windows-cygnus -fno-builtin-malloc -fno-builtin-calloc \
        -O2 -g -gcodeview -w -Wimplicit-function-declaration -fblocks -fms-extensions -fno-stack-protector \
        -Wno-error=int-conversion -Wno-error=implicit-function-declaration -Wno-error=incompatible-pointer-types \
        -include $G/renames.h -fno-builtin-printf -D__linux__ $DEFS -D__NDR_convert__=1 -Iinternal-include \
        -I$G/internal-include -I$D/include -Iinclude -I$SRC/src/libsimple/include $INC $X \
        -idirafter /usr/include/x86_64-linux-gnu -idirafter /usr/include -c $f -o $o 2>$o.err || {
            rm -f $o
            echo "FAILED $f"
        }
    # clang's cygnus C++ objects describe merged template functions in a way link.exe rejects: make those
    # functions local.
    case $f in *.cpp) [ -s $o ] && L=$(dirname $(readlink -f $(which clang))) &&
        $L/llvm-nm --defined-only $o | awk '$(NF-1)=="T"{print $NF}' >$G/cxx-api &&
        $L/opt -passes='internalize,globaldce' -internalize-public-api-file=$G/cxx-api $o -o $o.bc &&
        clang --target=x86_64-pc-windows-cygnus -w -O2 -c $o.bc -o $o ;; esac
}
export -f one_cc
xargs -P16 -I{} bash -c 'one_cc {}' <$G/sources | sort
# for src/duct_tape.h
mkdir -p $OUT/include
cp -r $D/duct-tape/include/darlingserver $SRC/src/libsimple/include/libsimple $OUT/include/
rm -f $OUT/xnu.lib
llvm-lib /nologo /out:$OUT/xnu.lib $G/obj/*.o
ls -la $OUT/xnu.lib
