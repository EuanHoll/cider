#!/bin/bash
# Compiles tests/*.c, *.cpp and *.m to x86-64 Mach-O programs in tests/bin (run inside WSL; cider does not need
# it).
cd "$(dirname "$0")/../tests"
mkdir -p bin
. ../../scripts/darling.sh
CC="clang -target x86_64-apple-macos12 -isysroot $SDK $HEADERS $LINK -fblocks -O1 -w -fno-modules -DDARLING"
OBJC="-fno-objc-arc $SYSTEM $R/usr/lib/libobjc.A.dylib $(frameworks CoreFoundation Foundation)"
# ld64.lld cannot link static programs, so the dylinker load command is blanked afterwards (becomes LC_IDENT,
# ignored).
nodyld() { python3 - "$1" <<'P'
import struct,sys
b=bytearray(open(sys.argv[1],'rb').read()); p=32
for _ in range(struct.unpack_from('<I',b,16)[0]):
    c,n=struct.unpack_from('<II',b,p)
    if c==0xe: struct.pack_into('<I',b,p,8)
    p+=n
open(sys.argv[1],'wb').write(b)
P
}
one() {
    f=$1
    o=bin/${f%.*}
    case $f in
    # libraries that a test puts into the root for so long
    */big.c) $CC -dynamiclib -install_name /usr/local/lib/libbig.dylib -o ${DPREFIX:?}/usr/local/lib/libbig.dylib \
        $f $SYSTEM ;;
    */live.m) $CC -dynamiclib -install_name /usr/local/lib/liblive.dylib \
        -o ${DPREFIX:?}/usr/local/lib/liblive.dylib $f $OBJC ;;
    raw.c) $CC -ffreestanding -fno-stack-protector -Wl,-e,_start -o $o $f && nodyld $o ;;
    clips.m) $CC -o $o $f $OBJC $(frameworks CoreGraphics) ;;
    *.m) $CC -o $o $f $OBJC ;;
    *.cpp) $CC -nostdinc++ -isystem $SDK/usr/include/c++/v1 -std=c++17 -o $o $f $SYSTEM $R/usr/lib/libc++.1.dylib ;;
    *) $CC -o $o $f $SYSTEM ;;
    esac && echo "built $o" || echo "FAILED $f"
}
# build-media-tests.sh makes the first, the others are not Mac programs
[ $# -gt 0 ] || set -- $(ls *.c *.cpp *.m | grep -vxE "attack.c|linear.cpp|standin.cpp")
for f; do [ -f "$f" ] && one $f & done
wait
