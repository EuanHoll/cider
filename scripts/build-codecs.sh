#!/bin/bash
# Build libsow_codecs.dylib: the picture decoders Darling lacks (codecs/pictures.c on top of libwebp, dav1d and
# libavif, all BSD licensed).
# Usage (as root in the WSL distro): build-codecs.sh [--force]. Quick when nothing changed; needs nasm, meson,
# ninja-build.
set -eo pipefail
# without the Windows folders, which Meson would search
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
HERE=$(cd "$(dirname "$0")/.." && pwd)
. "$HERE/scripts/darling.sh"
P=${DPREFIX:-$HOME/.darling}
B=${CODECS_BUILD:-/root/src/codecs}
mkdir -p $B/dl "$P/usr/local/lib"
exec 9>$B/lock
flock 9
[ "$1" != --force ] || rm -rf $B/{webp,dav1d,avif}*
for c in nasm meson ninja; do
    command -v $c >/dev/null || {
        DEBIAN_FRONTEND=noninteractive apt-get install -yq --no-install-recommends nasm meson ninja-build \
            >/dev/null
        break
    }
done
WEBP=1.6.0 DAV1D=1.5.3 AVIF=1.3.0
fetch() { # name url sha256
    local f=$B/dl/$(basename $2)
    [ -e $B/$1 ] && return
    [ -s $f ] || curl -fsSL "$2" -o $f
    echo "$3  $f" | sha256sum -c --quiet || {
        rm $f
        echo "the download of $1 is damaged"
        exit 1
    }
    rm -rf $B/$1.new
    mkdir $B/$1.new
    tar -xf $f -C $B/$1.new --strip-components=1
    mv $B/$1.new $B/$1
}
fetch webp https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-$WEBP.tar.gz \
    e4ab7009bf0629fd11982d4c2aa83964cf244cffba7347ecd39019a9e38c4564 &
A=$!
fetch dav1d https://downloads.videolan.org/pub/videolan/dav1d/$DAV1D/dav1d-$DAV1D.tar.xz \
    732010aa5ef461fa93355ed2c6c5fedb48ddc4b74e697eaabe8907eaeb943011 &
A="$A $!"
fetch avif https://github.com/AOMediaCodec/libavif/archive/refs/tags/v$AVIF.tar.gz \
    0a545e953cc049bf5bcf4ee467306a2f113a75110edf59e61248873101cd26c1 &
A="$A $!"
for j in $A; do wait $j; done
CF="-target x86_64-apple-macos11 -isysroot $SDK -O2 -w -fno-stack-check -fvisibility=hidden"
if [ ! -e $B/dav1d/out/src/libdav1d.a ]; then
    q() { printf "'%s'," $*; }
    cat >$B/dav1d/cross.txt <<X
[binaries]
c = 'clang'
ar = 'llvm-ar'
strip = 'llvm-strip'
nasm = 'nasm'
[built-in options]
c_args = [$(q $CF)]
c_link_args = [$(q -target x86_64-apple-macos11 -isysroot $SDK -fuse-ld=lld -nostdlib -Wl,-undefined,dynamic_lookup $SYSTEM)]
[host_machine]
system = 'darwin'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
X
    (
        cd $B/dav1d
        rm -rf out
        meson setup out --cross-file cross.txt -Ddefault_library=static -Dbuildtype=release \
            -Denable_tools=false -Denable_tests=false -Dlogging=false && ninja -C out src/libdav1d.a
    ) >$B/dav1d.log 2>&1 || {
        tail -20 $B/dav1d.log
        exit 1
    }
fi
O=$B/obj
mkdir -p $O
{ # one line per file to compile: object, flags, source
    for f in $B/webp/src/{dec,demux,dsp,utils}/*.c; do
        case $f in
        *neon* | *mips* | *msa* | *enc*) continue ;;
        *_sse41.c) x=-msse4.1 ;;
        *_avx2.c) x=-mavx2 ;;
        *) x= ;;
        esac
        have="-DWEBP_USE_THREAD -DWEBP_HAVE_SSE2 -DWEBP_HAVE_SSE41 -DWEBP_HAVE_AVX2"
        echo "$O/webp-$(basename $f).o -I$B/webp $have $x $f"
    done
    for n in alpha avif colr colrconvert diag exif io mem obu properties rawdata read reformat \
        reformat_libsharpyuv reformat_libyuv scale stream utils codec_dav1d gainmap; do
        f=$B/avif/src/$n.c
        i="-I$B/avif/include -I$B/avif/third_party/libyuv/include -I$B/dav1d/include -I$B/dav1d/out/include"
        [ -e $f ] && echo "$O/avif-$n.o $i -DAVIF_CODEC_DAV1D=1 $f"
    done
    for f in $B/avif/third_party/libyuv/source/*.c; do
        echo "$O/yuv-$(basename $f).o -I$B/avif/third_party/libyuv/include -I$B/avif/include $f"
    done
    echo "$O/pictures.o -I$B/webp/src -I$B/avif/include -Wall $HERE/codecs/pictures.c"
} | while read -r o rest; do
    [ "$o" -nt "${rest##* }" ] || echo "$o $rest"
done | CF="$CF" xargs -P "$(nproc)" -d '\n' -r -I{} bash -c 'set -- {}; o=$1; shift; clang $CF -c "$@" -o $o' || {
    echo "a decoder did not compile"
    exit 1
}
clang $LINK13 -Wl,-dead_strip -dynamiclib -install_name /usr/local/lib/libsow_codecs.dylib $O/*.o \
    $B/dav1d/out/src/libdav1d.a $SYSTEM -o "$P/usr/local/lib/libsow_codecs.dylib"
echo "codecs built: $(stat -c %s "$P/usr/local/lib/libsow_codecs.dylib") bytes"
