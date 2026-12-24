#!/bin/bash
# libpulse.dylib, through which Darling's CoreAudio plays sound on Windows (media/pulse.c, src/sound.cpp). Run
# inside WSL after get-root.sh. It takes PulseAudio's header files (LGPL 2.1; types only) from Ubuntu's
# libpulse-dev package without installing that.
set -e
N=$(cd "$(dirname "$0")/.." && pwd)
W=${WORK:-/root/src/native-media}/pulse
OUT=$N/build/libs
mkdir -p "$W" "$OUT"
. "$N/../scripts/darling.sh"
[ -d "$W/usr/include/pulse" ] || (
    cd "$W"
    apt-get download libpulse-dev 2>/dev/null
    dpkg-deb -x libpulse-dev_*.deb .
)
CC="clang -target x86_64-apple-macos12 -isysroot $SDK $LINK -w -fno-modules -DDARLING"
$CC -O2 -I$SRC/basic-headers $ELFCALLS -I"$W/usr/include" -dynamiclib \
    -Wl,-install_name,/usr/lib/native/libpulse.dylib "$N/media/pulse.c" $SYSTEM -o "$OUT/libpulse.dylib"

# CoreAudio must find every function that it asks for
missing=$(comm -13 <(llvm-nm -gU "$OUT/libpulse.dylib" | awk '{print $3}' | sort -u) \
    <(llvm-nm -u $(frameworks CoreAudio) | awk '{print $NF}' | grep '^_pa_' | sort -u))
[ -z "$missing" ] || {
    echo "missing: $missing"
    exit 1
}
echo "built libpulse.dylib"
[ -d "$N/root/usr/lib/native" ] && cp "$OUT/libpulse.dylib" "$N/root/usr/lib/native/" && echo "copied to the root"

mkdir -p "$N/tests/bin"
$CC -O1 -fblocks $HEADERS "$N/tests/media/tone.c" $SYSTEM $(frameworks AudioToolbox AudioUnit) \
    -o "$N/tests/bin/tone" && echo "built tests/bin/tone"
