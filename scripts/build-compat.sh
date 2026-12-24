#!/bin/bash
# Compile compat/*.m into libsafari_compat.dylib, using the headers in a Darling source tree.
set -e
HERE=$(cd "$(dirname "$0")/.." && pwd); SRC=${DARLING_SRC:-/root/src/darling}; D=/opt/darling/libexec/darling; P=${DPREFIX:-$HOME/.darling}
SDK=$SRC/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk; F=System/Library/Frameworks; O=${OBJ:-/root/build/compat}; mkdir -p $O "$P/usr/local/lib"
[ "$(cat $O/from 2>/dev/null)" = "$HERE" ] || { rm -f $O/*.o; echo "$HERE" > $O/from; }       # objects of another checkout are not this one's, however new
CF="-target x86_64-apple-macos11 -isysroot $SDK -I$SRC/src/external/corefoundation/include -I$SRC/src/external/IOKitUser/darling/include -I$SRC/framework-include -I$SRC/basic-headers -I$SRC/src/startup/mldr/elfcalls -I$HERE/compat -fblocks -fno-objc-arc -O1 -g -w -fno-modules -DDARLING"
for o in $O/*.m.o; do [ -e "$HERE/compat/$(basename "$o" .o)" ] || rm -f "$o"; done   # sources that are gone
[ $O/protectedfilms.m.o -nt "$HERE/compat/playready.js" -a $O/protectedfilms.m.o -nt "$HERE/compat/filmlog.js" ] || rm -f $O/protectedfilms.m.o
[ $O/useragent.m.o -nt "$HERE/compat/filmtry.js" ] || rm -f $O/useragent.m.o
[ $O/moresymbols.m.o -nt "$HERE/compat/moresymbols.inc" ] || rm -f $O/moresymbols.m.o
for f in $(grep -l 'media/media\.h' "$HERE"/compat/*.m); do o=$O/$(basename "$f").o; [ "$o" -nt "$HERE/native/media/media.h" ] || rm -f "$o"; done
for f in $(grep -l 'src/window\.h' "$HERE"/compat/*.m); do o=$O/$(basename "$f").o; [ "$o" -nt "$HERE/native/src/window.h" ] || rm -f "$o"; done   # its numbers
for f in "$HERE"/compat/*.m; do o=$O/$(basename "$f").o; { [ "$o" -nt "$f" ] || clang $CF -c "$f" -o "$o" || touch $O/failed; } & done; { bash "$HERE/scripts/build-layout.sh" $O || touch $O/failed; } & wait
[ ! -e $O/failed ] || { rm $O/failed; exit 1; }
clang -target x86_64-apple-macos13 -nostdlib -dynamiclib -fuse-ld=lld -Wl,-platform_version,macos,13.0,13.0 -Wl,-syslibroot,$D -Wl,-no_fixup_chains \
  -Wl,-undefined,dynamic_lookup -install_name /usr/local/lib/libsafari_compat.dylib $O/*.o $D/usr/lib/libSystem.B.dylib $D/usr/lib/libobjc.A.dylib $D/usr/lib/libc++.1.dylib $D/usr/lib/libc++abi.dylib \
  $D/$F/CoreFoundation.framework/Versions/A/CoreFoundation $D/$F/Foundation.framework/Versions/C/Foundation $D/$F/AppKit.framework/Versions/C/AppKit $D/$F/Network.framework/Versions/A/Network $D/usr/lib/libnetwork.dylib $D/$F/CoreAudio.framework/Versions/A/CoreAudio $D/$F/VideoToolbox.framework/Versions/A/VideoToolbox $D/$F/CoreMedia.framework/Versions/A/CoreMedia $D/$F/CoreVideo.framework/Versions/A/CoreVideo \
  $D/$F/CoreGraphics.framework/Versions/A/CoreGraphics $D/$F/ImageIO.framework/Versions/A/ImageIO $D/$F/IOSurface.framework/Versions/A/IOSurface \
  $D/System/Library/PrivateFrameworks/ViewBridge.framework/Versions/A/ViewBridge \
  $D/$F/CoreText.framework/Versions/A/CoreText $D/$F/SwiftUI.framework/Versions/A/SwiftUI $D/usr/lib/swift/libswiftCore.dylib -o "$P/usr/local/lib/libsafari_compat.dylib"
echo "compat library built"
bash "$HERE/scripts/build-media.sh"
