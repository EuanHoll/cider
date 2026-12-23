#!/bin/bash
# Build libsow_text.dylib: HarfBuzz (MIT licence) and text/shape.c, for scripts such as Arabic and Hindi and for emoji in colour.
set -eo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd); SRC=${DARLING_SRC:-/root/src/darling}; D=/opt/darling/libexec/darling; P=${DPREFIX:-$HOME/.darling}
B=${TEXT_BUILD:-/root/src/text}; SDK=$SRC/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk; F=System/Library/Frameworks; V=15.2.0; mkdir -p $B "$P/usr/local/lib"; exec 9>$B/lock; flock 9
if [ ! -d $B/harfbuzz-$V ]; then
  curl -fsSL https://github.com/harfbuzz/harfbuzz/releases/download/$V/harfbuzz-$V.tar.xz -o $B/hb.tar.xz
  echo "e2ec49090744383cdbe7df808c1cedaafba06a97be8dc4211fe546ba585f12cb  $B/hb.tar.xz" | sha256sum -c --quiet || { rm $B/hb.tar.xz; echo "the download of HarfBuzz is damaged"; exit 1; }
  tar -xf $B/hb.tar.xz -C $B
fi
CF="-target x86_64-apple-macos11 -isysroot $SDK -O2 -w -fno-modules -fno-stack-check -fvisibility=hidden -DHB_NO_FEATURES_H -DHB_NO_MMAP -DHB_NO_SETLOCALE -I$B/harfbuzz-$V/src"
[ -e $B/hb.o ] || clang++ $CF -std=c++17 -nostdinc++ -isystem $SRC/src/external/libcxx/include -fno-exceptions -fno-rtti -fno-threadsafe-statics -DHB_NO_OPEN -c $B/harfbuzz-$V/src/harfbuzz.cc -o $B/hb.o
[ -e $B/raster.o ] || { printf '#include "%s"\n' hb-raster-{draw,image,paint}.cc > $B/raster.cc; clang++ $CF -std=c++17 -nostdinc++ -isystem $SRC/src/external/libcxx/include -fno-exceptions -fno-rtti -fno-threadsafe-statics -c $B/raster.cc -o $B/raster.o; }
clang $CF -fblocks -DDARLING -I$SRC/src/external/corefoundation/include -I$SRC/framework-include -I$SRC/basic-headers -c "$HERE/text/shape.c" -o $B/shape.o
clang -target x86_64-apple-macos13 -nostdlib -dynamiclib -fuse-ld=lld -Wl,-platform_version,macos,13.0,13.0 -Wl,-syslibroot,$D -Wl,-no_fixup_chains -Wl,-dead_strip -Wl,-exported_symbol,_sow_shape -Wl,-exported_symbol,_sow_script -Wl,-exported_symbol,_sow_color_glyph \
  -install_name /usr/local/lib/libsow_text.dylib $B/hb.o $B/raster.o $B/shape.o $D/usr/lib/libSystem.B.dylib $D/usr/lib/libc++.1.dylib $D/$F/CoreFoundation.framework/Versions/A/CoreFoundation $D/$F/CoreText.framework/Versions/A/CoreText -o "$P/usr/local/lib/libsow_text.dylib"
echo "text library built: $(stat -c %s "$P/usr/local/lib/libsow_text.dylib") bytes"
