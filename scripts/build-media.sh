#!/bin/bash
# Compile media/*.m into libsafari_media.dylib (docs/media.md), which compat/media.m loads when a process first needs AVFoundation or CoreMedia.
set -e
HERE=$(cd "$(dirname "$0")/.." && pwd); SRC=${DARLING_SRC:-/root/src/darling}; D=/opt/darling/libexec/darling; P=${DPREFIX:-$HOME/.darling}
SDK=$SRC/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk; F=$D/System/Library/Frameworks; O=${MEDIA_OBJ:-${OBJ:-/root/build/compat}-media}; OUT=$P/usr/local/lib/libsafari_media.dylib; mkdir -p $O "$P/usr/local/lib"
[ "$(cat $O/from 2>/dev/null)" = "$HERE" ] || { rm -f $O/*.o; echo "$HERE" > $O/from; }       # objects of another checkout are not this one's, however new
CF="-target x86_64-apple-macos11 -isysroot $SDK -I$SRC/src/external/corefoundation/include -I$SRC/framework-include -I$SRC/basic-headers -I$SRC/src/startup/mldr/elfcalls -fblocks -fno-objc-arc -O2 -g -w -fno-modules -DDARLING"
for f in "$HERE"/media/*.m; do o=$O/$(basename "$f").o; { [ "$o" -nt "$f" -a "$o" -nt "$HERE/media/media.h" -a "$o" -nt "$HERE/media/mp4.h" -a "$o" -nt "$HERE/media/protected.h" -a "$o" -nt "$HERE/media/microphone.h" -a "$o" -nt "$HERE/media/pictures.h" -a "$o" -nt "$HERE/native/media/film.h" -a "$o" -nt "$HERE/native/media/media.h" ] || clang $CF -c "$f" -o "$o" || touch $O/failed; } & done; wait
[ ! -e $O/failed ] || { rm $O/failed; exit 1; }
clang -target x86_64-apple-macos13 -nostdlib -dynamiclib -fuse-ld=lld -Wl,-platform_version,macos,13.0,13.0 -Wl,-syslibroot,$D -Wl,-no_fixup_chains -Wl,-undefined,dynamic_lookup \
  -install_name /usr/local/lib/libsafari_media.dylib $O/*.o $D/usr/lib/libSystem.B.dylib $D/usr/lib/libobjc.A.dylib $F/CoreFoundation.framework/Versions/A/CoreFoundation $F/Foundation.framework/Versions/C/Foundation \
  $F/AVFoundation.framework/Versions/A/AVFoundation $F/CoreMedia.framework/Versions/A/CoreMedia $F/CoreVideo.framework/Versions/A/CoreVideo $F/VideoToolbox.framework/Versions/A/VideoToolbox \
  $F/AudioToolbox.framework/Versions/A/AudioToolbox $F/CoreAudio.framework/Versions/A/CoreAudio $F/QuartzCore.framework/Versions/A/QuartzCore $F/CoreGraphics.framework/Versions/A/CoreGraphics $F/IOSurface.framework/Versions/A/IOSurface -o "$OUT"
echo "media library built"
