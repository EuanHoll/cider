#!/bin/bash
# Compiles tests/*.c, *.cpp and *.m to x86-64 Mach-O programs in tests/bin (run inside WSL; cider does not need it).
cd "$(dirname "$0")/../tests"; mkdir -p bin
R=${DARLING_ROOT:-/opt/darling/libexec/darling}; SRC=${DARLING_SRC:-/root/src/darling}; F=System/Library/Frameworks
SDK=$SRC/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk
CC="clang -target x86_64-apple-macos12 -fuse-ld=lld -isysroot $SDK -I$SRC/src/external/corefoundation/include -I$SRC/framework-include -I$SRC/basic-headers -nostdlib -Wl,-syslibroot,$R -Wl,-no_fixup_chains -fblocks -O1 -w -fno-modules -DDARLING"
S=$R/usr/lib/libSystem.B.dylib
# ld64.lld cannot link static programs, so the dylinker load command is blanked afterwards (becomes LC_IDENT, ignored).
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
one() { f=$1; o=bin/${f%.*}
  case $f in
    */big.c) $CC -dynamiclib -install_name /usr/local/lib/libbig.dylib -o ${DPREFIX:?}/usr/local/lib/libbig.dylib $f $S ;;
    */live.m) $CC -dynamiclib -fno-objc-arc -install_name /usr/local/lib/liblive.dylib -o ${DPREFIX:?}/usr/local/lib/liblive.dylib $f $S $R/usr/lib/libobjc.A.dylib $R/$F/CoreFoundation.framework/Versions/A/CoreFoundation $R/$F/Foundation.framework/Versions/C/Foundation ;;
    raw.c) $CC -ffreestanding -fno-stack-protector -Wl,-e,_start -o $o $f && nodyld $o ;;
    clips.m) $CC -fno-objc-arc -o $o $f $S $R/usr/lib/libobjc.A.dylib $R/$F/CoreFoundation.framework/Versions/A/CoreFoundation $R/$F/Foundation.framework/Versions/C/Foundation $R/$F/CoreGraphics.framework/Versions/A/CoreGraphics ;;
    *.m) $CC -fno-objc-arc -o $o $f $S $R/usr/lib/libobjc.A.dylib $R/$F/CoreFoundation.framework/Versions/A/CoreFoundation $R/$F/Foundation.framework/Versions/C/Foundation ;;
    *.cpp) $CC -nostdinc++ -isystem $SDK/usr/include/c++/v1 -std=c++17 -o $o $f $S $R/usr/lib/libc++.1.dylib ;;
    *) $CC -o $o $f $S ;;
  esac && echo "built $o" || echo "FAILED $f"; }
for f in ${@:-*.c *.cpp *.m}; do [ -f "$f" ] && one $f & done; wait
