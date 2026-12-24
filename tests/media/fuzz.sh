#!/bin/bash
# Fuzz codecs/pictures.c: fuzz.sh [seconds=45] [processes=8]. Run build-codecs.sh and tests/media/make.sh first;
# everything stays in /root/src/codecs/fuzz.
set -eo pipefail
HERE=$(cd "$(dirname "$0")/../.." && pwd)
B=${CODECS_BUILD:-/root/src/codecs}
F=$B/fuzz
mkdir -p $F/obj $F/seeds $F/found
V=$(clang -dumpversion | cut -d. -f1)
# the sanitizers' libraries, unpacked here instead of installed
if [ ! -e $F/rt/include ]; then
    (
        cd $F
        apt-get download -q libclang-rt-$V-dev >/dev/null
        dpkg -x libclang-rt-$V-dev_*.deb deb
    )
    mkdir -p $F/rt
    ln -s "$(clang -print-resource-dir)/include" $F/rt/include
    ln -s "$(find $F/deb -type d -path "*clang/$V/lib")" $F/rt/lib
fi
CC="clang -resource-dir $F/rt -g -O1 -w -fsanitize=address,undefined,fuzzer-no-link -fno-sanitize=alignment,shift,function,signed-integer-overflow"
[ -e $B/dav1d/native/src/libdav1d.a ] || (
    cd $B/dav1d
    CC=clang meson setup native -Ddefault_library=static -Dbuildtype=release -Denable_tools=false \
        -Denable_tests=false -Dlogging=false >$F/dav1d.log && ninja -C native src/libdav1d.a >>$F/dav1d.log
)
# fresh every time: only reading the old one again would take the whole minute
rm -rf $F/corpus.new
mkdir -p $F/corpus.new
{
    for f in $B/webp/src/{dec,demux,dsp,utils}/*.c; do
        case $f in *neon* | *mips* | *msa* | *enc*) continue ;; *_sse41.c) x=-msse4.1 ;; *_avx2.c) x=-mavx2 ;;
        *) x= ;; esac
        echo "$F/obj/webp-$(basename $f).o -I$B/webp -DWEBP_HAVE_SSE2 -DWEBP_HAVE_SSE41 -DWEBP_HAVE_AVX2 $x $f"
    done
    for n in alpha avif colr colrconvert diag exif io mem obu properties rawdata read reformat \
        reformat_libsharpyuv reformat_libyuv scale stream utils codec_dav1d gainmap; do
        f=$B/avif/src/$n.c
        [ -e $f ] && echo \
            "$F/obj/avif-$n.o -I$B/avif/include -I$B/avif/third_party/libyuv/include -DAVIF_CODEC_DAV1D=1 -I$B/dav1d/include -I$B/dav1d/native/include $f"
    done
    for f in $B/avif/third_party/libyuv/source/*.c; do
        echo "$F/obj/yuv-$(basename $f).o -I$B/avif/third_party/libyuv/include -I$B/avif/include $f"
    done
    echo "$F/obj/pictures.o -I$B/webp/src -I$B/avif/include $HERE/codecs/pictures.c"
    echo "$F/obj/fuzz.o $HERE/tests/media/fuzz_pictures.c"
} | while read -r o rest; do
    [ "$o" -nt "${rest##* }" ] || echo "$o $rest"
done | CC="$CC" xargs -P "$(nproc)" -d '\n' -r -I{} bash -c 'set -- {}; o=$1; shift; $CC -c "$@" -o $o'
clang -resource-dir $F/rt -fsanitize=address,undefined,fuzzer $F/obj/*.o $B/dav1d/native/src/libdav1d.a \
    -lm -lpthread -ldl -o $F/fuzz
cp ${MEDIA:-/root/src/mediatest}/*.{webp,avif,gif,png,ico,bmp} $F/seeds/
cd $F/found
rm -f *
UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1 $F/fuzz -max_total_time=${1:-45} -jobs=${2:-8} \
    -workers=${2:-8} -max_len=60000 -timeout=20 -rss_limit_mb=2500 $F/corpus.new $F/seeds >/dev/null 2>&1 || true
grep -ahE "ERROR|runtime error|SUMMARY|#[0-6] .*pictures" fuzz-*.log | sort | uniq -c | sort -rn | head -40 || true
tail -qn1 fuzz-*.log
ls $F/found | grep -v log || echo "nothing found"
rm -f fuzz-*.log
