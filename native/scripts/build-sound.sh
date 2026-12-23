#!/bin/bash
# libpulse.dylib, through which Darling's CoreAudio plays sound on Windows (media/pulse.c, src/sound.cpp). Run inside WSL after get-root.sh.
# It takes PulseAudio's header files (LGPL 2.1; types only) from Ubuntu's libpulse-dev package without installing that.
set -e; N=$(cd "$(dirname "$0")/.." && pwd); W=${WORK:-/root/src/native-media}/pulse; OUT=$N/build/libs; mkdir -p "$W" "$OUT"
R=${DARLING_ROOT:-/opt/darling/libexec/darling}; SRC=${DARLING_SRC:-/root/src/darling}; SDK=$SRC/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk
[ -d "$W/usr/include/pulse" ] || (cd "$W"; apt-get download libpulse-dev 2>/dev/null; dpkg-deb -x libpulse-dev_*.deb .)
clang -target x86_64-apple-macos12 -fuse-ld=lld -nostdlib -isysroot "$SDK" -Wl,-syslibroot,"$R" -Wl,-no_fixup_chains -O2 -w -fno-modules -DDARLING -I"$SRC/basic-headers" -I"$SRC/src/startup/mldr/elfcalls" -I"$W/usr/include" -dynamiclib \
    -Wl,-install_name,/usr/lib/native/libpulse.dylib "$N/media/pulse.c" "$R/usr/lib/libSystem.B.dylib" -o "$OUT/libpulse.dylib"
missing=$(comm -13 <(llvm-nm -gU "$OUT/libpulse.dylib" | awk '{print $3}' | sort -u) <(llvm-nm -u "$R/System/Library/Frameworks/CoreAudio.framework/Versions/A/CoreAudio" | awk '{print $NF}' | grep '^_pa_' | sort -u))
[ -z "$missing" ] || { echo "missing: $missing"; exit 1; }
echo "built libpulse.dylib"; [ -d "$N/root/usr/lib/native" ] && cp "$OUT/libpulse.dylib" "$N/root/usr/lib/native/" && echo "copied to the root"
mkdir -p "$N/tests/bin"; F=$R/System/Library/Frameworks
clang -target x86_64-apple-macos12 -fuse-ld=lld -nostdlib -isysroot "$SDK" -Wl,-syslibroot,"$R" -Wl,-no_fixup_chains -O1 -w -fblocks -fno-modules -DDARLING -I"$SRC/framework-include" -I"$SRC/src/external/corefoundation/include" -I"$SRC/basic-headers" \
    "$N/tests/media/tone.c" "$R/usr/lib/libSystem.B.dylib" "$F/AudioToolbox.framework/AudioToolbox" "$F/AudioUnit.framework/AudioUnit" -o "$N/tests/bin/tone" && echo "built tests/bin/tone"
