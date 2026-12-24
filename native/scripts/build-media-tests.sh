#!/bin/bash
# Compiles tests/media/*.m to tests/bin (run inside WSL; cider does not need it). Arguments: names, default all.
cd "$(dirname "$0")/../tests"; mkdir -p bin
R=${DARLING_ROOT:-/opt/darling/libexec/darling}; SRC=${DARLING_SRC:-/root/src/darling}; F=System/Library/Frameworks; SDK=$SRC/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk
CC="clang -target x86_64-apple-macos12 -fuse-ld=lld -isysroot $SDK -I$SRC/framework-include -I$SRC/src/external/corefoundation/include -nostdlib -Wl,-syslibroot,$R -Wl,-no_fixup_chains -fblocks -fno-modules -O1 -w"
fw() { for i in "$@"; do echo "$R/$F/$i.framework/$i"; done; }
for f in ${@:-probe attack metal surface tone}; do
  case $f in probe|attack) set -- -dynamiclib -fno-builtin -fno-stack-protector -Wl,-install_name,/usr/local/lib/lib$f.dylib -o bin/lib$f.dylib;; *) set -- -o bin/$f;; esac
  s=$(ls media/$f.[mc] $f.c 2>/dev/null | head -1); $CC "$@" $s $R/usr/lib/libSystem.B.dylib $R/usr/lib/libobjc.A.dylib $(fw CoreFoundation Foundation $(sed -n 's/.*<\(Metal\|IOSurface\|OpenGL\|AudioToolbox\|AudioUnit\|CoreAudio\|CoreGraphics\|CoreVideo\|QuartzCore\)\/.*/\1/p' $s | sort -u)) && echo "built $f" || echo "FAILED $f"
done
