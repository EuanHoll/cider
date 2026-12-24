#!/bin/bash
# Build and run fuzz_mp4.m in Darling: fuzz_mp4.sh [seconds=20] [processes=4]. Needs the media library and
# tests/media/make.sh; use it in your own instance.
set -e
HERE=$(cd "$(dirname "$0")/../.." && pwd)
. "$HERE/scripts/darling.sh"
P=${DPREFIX:-$HOME/.darling}
M=${MEDIA:-/root/src/mediatest}
T=$P/usr/local/fuzz
mkdir -p $T
cp $M/{h264,frag,turned,mute,hevc,av1}.mp4 $T/
clang -target x86_64-apple-macos11 -isysroot $SDK $HEADERS -fblocks -fno-objc-arc -O1 -g -w -fno-modules \
    -DDARLING -c "$HERE/tests/media/fuzz_mp4.m" -o $T/fuzz.o
clang $LINK13 -Wl,-undefined,dynamic_lookup -Wl,-w $T/fuzz.o $SYSTEM $R/usr/lib/libobjc.A.dylib \
    $(frameworks CoreFoundation Foundation AVFoundation) $P/usr/local/lib/libsafari_media.dylib -o $T/fuzz
# the server first, or the processes below race to start it
/opt/darling/bin/darling shell /usr/bin/true </dev/null
for i in $(seq ${2:-4}); do
    timeout $((${1:-20} + 40)) bash "$HERE/scripts/run-in-darling.sh" /usr/local/fuzz/fuzz $((RANDOM + i)) \
        ${1:-20} /usr/local/fuzz/{h264,frag,turned,mute,hevc,av1}.mp4 2>&1 </dev/null | grep \
            -avE "^\[(gap|missing)|objc\[" | tail -8 || echo "process $i said nothing" &
done
wait
