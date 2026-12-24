#!/bin/bash
# Compiles tests/media/*.m to tests/bin (run inside WSL; cider does not need it). Arguments: names, default all.
cd "$(dirname "$0")/../tests"
mkdir -p bin
. ../../scripts/darling.sh
CC="clang -target x86_64-apple-macos12 -isysroot $SDK $HEADERS $LINK -fblocks -fno-modules -O1 -w"
NAMES='Metal|IOSurface|OpenGL|AudioToolbox|AudioUnit|CoreAudio|CoreGraphics|CoreVideo|QuartzCore'
for f in ${@:-probe attack metal surface tone}; do
    case $f in
    probe | attack) set -- -dynamiclib -fno-builtin -fno-stack-protector \
        -Wl,-install_name,/usr/local/lib/lib$f.dylib -o bin/lib$f.dylib ;;
    *) set -- -o bin/$f ;;
    esac
    s=$(ls media/$f.[mc] $f.c 2>/dev/null | head -1)
    used=$(grep -oP "<\K($NAMES)(?=/)" $s | sort -u) # the frameworks whose headers it includes
    $CC "$@" $s $SYSTEM $R/usr/lib/libobjc.A.dylib $(frameworks CoreFoundation Foundation $used) &&
        echo "built $f" || echo "FAILED $f"
done
