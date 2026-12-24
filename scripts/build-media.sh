#!/bin/bash
# Compiles media/*.m into libsafari_media.dylib (docs/media.md), which compat/media.m loads when a process first
# needs AVFoundation or CoreMedia.
set -e
HERE=$(cd "$(dirname "$0")/.." && pwd)
. "$HERE/scripts/darling.sh"
P=${DPREFIX:-$HOME/.darling}
O=${MEDIA_OBJ:-${OBJ:-/root/build/compat}-media}
OUT=$P/usr/local/lib/libsafari_media.dylib
mkdir -p "$P/usr/local/lib"
own_objects $O "$HERE"
for o in $O/*.m.o; do
    [ -e "$HERE/media/$(basename "$o" .o)" ] || rm -f "$o" # its source is gone
done

FLAGS="-target x86_64-apple-macos11 -isysroot $SDK $HEADERS $ELFCALLS -fblocks -fno-objc-arc -O2 -g
    -ffile-prefix-map=$HERE=cider -w -fno-modules -DDARLING"
for f in "$HERE"/media/*.m; do
    { compile "$O/$(basename "$f").o" "$f" clang $FLAGS || touch $O/failed; } &
done
wait
[ ! -e $O/failed ] || {
    rm $O/failed
    exit 1
}

clang $LINK13 -Wl,-undefined,dynamic_lookup -dynamiclib -install_name /usr/local/lib/libsafari_media.dylib \
    $O/*.o $SYSTEM $R/usr/lib/libobjc.A.dylib \
    $(frameworks CoreFoundation Foundation AVFoundation CoreMedia CoreVideo VideoToolbox AudioToolbox CoreAudio) \
    $(frameworks QuartzCore CoreGraphics IOSurface) -o "$OUT"
echo "media library built"
