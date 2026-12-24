#!/bin/bash
# Compiles compat/*.m into libsafari_compat.dylib, using the headers in a Darling source tree.
set -e
HERE=$(cd "$(dirname "$0")/.." && pwd)
. "$HERE/scripts/darling.sh"
P=${DPREFIX:-$HOME/.darling}
O=${OBJ:-/root/build/compat}
OUT=$P/usr/local/lib/libsafari_compat.dylib
mkdir -p "$P/usr/local/lib"
own_objects $O "$HERE"
for o in $O/*.m.o; do
    [ -e "$HERE/compat/$(basename "$o" .o)" ] || rm -f "$o" # its source is gone
done

FLAGS="-target x86_64-apple-macos11 -isysroot $SDK $HEADERS -I$SRC/src/external/IOKitUser/darling/include
    $ELFCALLS -I$HERE/compat -fblocks -fno-objc-arc -O1 -g -ffile-prefix-map=$HERE=cider -w -fno-modules -DDARLING"

one() { # source
    local o=$O/$(basename "$1").o js
    for js in $(grep -oP '\.incbin \\"\K[\w.]+' "$1"); do # scripts for pages, which the assembler takes in
        newer "$o" "$HERE/compat/$js" || rm -f "$o"
    done
    compile "$o" "$1" clang $FLAGS || touch $O/failed
}
for f in "$HERE"/compat/*.m; do one "$f" & done
{ bash "$HERE/scripts/build-layout.sh" $O || touch $O/failed; } &
wait
[ ! -e $O/failed ] || {
    rm $O/failed
    exit 1
}

clang $LINK13 -Wl,-undefined,dynamic_lookup -dynamiclib -install_name /usr/local/lib/libsafari_compat.dylib \
    $O/*.o $SYSTEM $R/usr/lib/{libobjc.A,libc++.1,libc++abi}.dylib \
    $(frameworks CoreFoundation Foundation AppKit Network) $R/usr/lib/libnetwork.dylib \
    $(frameworks CoreAudio VideoToolbox CoreMedia CoreVideo CoreGraphics ImageIO IOSurface) \
    $R/System/Library/PrivateFrameworks/ViewBridge.framework/ViewBridge \
    $(frameworks CoreText SwiftUI) $R/usr/lib/swift/libswiftCore.dylib -o "$OUT"
echo "compat library built"
bash "$HERE/scripts/build-media.sh"
