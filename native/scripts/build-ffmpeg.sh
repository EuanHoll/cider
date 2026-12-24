#!/bin/bash
# FFmpeg as Mac libraries for the native version, in the places of Darling's wrappers for Linux's FFmpeg
# (usr/lib/native). LGPL 2.1 or later: no GPL or non-free part is switched on. It holds no H.264, HEVC or AAC
# code; those three are handed to Windows' own decoders (media/ciderdec.c, src/media.cpp). AV1 is decoded by
# dav1d (BSD). Run inside WSL, after scripts/build-codecs.sh and get-root.sh:
#   wsl -d safari-on-windows -u root -- bash native/scripts/build-ffmpeg.sh
# Needs clang, lld, nasm and make (apt).
set -e
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
N=$(cd "$(dirname "$0")/.." && pwd)
W=${WORK:-/root/src/native-media}
OUT=$N/build/libs
mkdir -p "$W" "$OUT" "$N/tests/bin"
. "$N/../scripts/darling.sh"
DAV1D=${DAV1D:-/root/src/codecs/dav1d}
V=8.0.1
SUM=05ee0b03119b45c0bdb4df654b96802e909e0a752f72e4fe3794f487229e5a41
cd "$W"
[ -f ffmpeg-$V.tar.xz ] || curl -sSfL -o ffmpeg-$V.tar.xz https://ffmpeg.org/releases/ffmpeg-$V.tar.xz
echo "$SUM  ffmpeg-$V.tar.xz" | sha256sum -c --quiet
[ -d ffmpeg ] || { mkdir ffmpeg && tar xf ffmpeg-$V.tar.xz -C ffmpeg --strip-components=1; }
cd ffmpeg

# The three decoders that ask Windows.
cp "$N/media/ciderdec.c" "$N/media/media.h" libavcodec/
if ! grep -q cider libavcodec/allcodecs.c; then
    add='extern const FFCodec ff_h264_cider_decoder;\nextern const FFCodec ff_hevc_cider_decoder;'
    add=$add'\nextern const FFCodec ff_aac_cider_decoder;'
    sed -i "/^extern const FFCodec ff_h264_cuvid_decoder;/i $add" libavcodec/allcodecs.c
    # they are only there where Windows has the decoder
    sed -i '/^static const AVCodec \*find_codec(/i int ff_cider_has(enum AVCodecID id);' libavcodec/allcodecs.c
    absent='(p->wrapper_name \&\& !strcmp(p->wrapper_name, "cider") \&\& !ff_cider_has(p->id))'
    sed -i "/^static const AVCodec \*find_codec(/,/^}/s/if (!x(p))/if (!x(p) || $absent)/" libavcodec/allcodecs.c
    for c in H264 HEVC AAC; do
        echo "OBJS-\$(CONFIG_${c}_CIDER_DECODER) += ciderdec.o"
    done >>libavcodec/Makefile
fi

# Darling's VideoToolbox opens a decoder with one thread. dav1d then takes up to 8 for the parts of one picture,
# which delays none; 1080p60 needs it.
threads='if (threads <= 1) { s.n_threads = FFMIN(av_cpu_count(), 8); s.max_frame_delay = 1; }'
grep -q 'one picture' libavcodec/libdav1d.c ||
    sed -i "/^    s.max_frame_delay = (c->flags/a\\    $threads // threads for one picture, no delay" \
        libavcodec/libdav1d.c

C="-target x86_64-apple-macos12 -isysroot $SDK -w -fno-modules -DDARLING -I$SRC/basic-headers $ELFCALLS"
L="-target x86_64-apple-macos12 $LINK"
# configure finds dav1d with pkg-config only; this one knows nothing else.
cat >"$W/pkg-config" <<P
#!/bin/sh
case "\$*" in --version) echo 1.8; exit;; *dav1d*) ;; *) exit 1;; esac
case "\$*" in *--cflags*) echo "-I$DAV1D/include -I$DAV1D/out/include";; *--libs*) echo "$DAV1D/out/src/libdav1d.a";; esac
P
chmod +x "$W/pkg-config"
pcm=pcm_s16le,pcm_s16be,pcm_s24le,pcm_s24be,pcm_s32le,pcm_s32be,pcm_f32le,pcm_f32be,pcm_f64le,pcm_u8,pcm_s8
pcm=$pcm,pcm_alaw,pcm_mulaw
films=h264_cider,hevc_cider,aac_cider,libdav1d,vp8,vp9
sounds=mp1float,mp2float,mp3float,flac,vorbis,opus,alac,$pcm,adpcm_ima_wav,adpcm_ima_qt,adpcm_ms
if [ ! -f ffbuild/config.mak ] || [ "$0" -nt ffbuild/config.mak ]; then
    ./configure --enable-cross-compile --target-os=darwin --arch=x86_64 --cc=clang --host-cc=clang --ld=clang \
        --ar=llvm-ar --nm=llvm-nm --ranlib=llvm-ranlib --strip=true --pkg-config="$W/pkg-config" \
        --extra-cflags="$C" --extra-ldflags="$L" --extra-libs="$SYSTEM" --enable-static --disable-shared \
        --enable-pic --disable-programs --disable-doc --disable-debug --disable-autodetect --disable-everything \
        --disable-network --disable-avdevice --disable-avfilter --enable-libdav1d --enable-protocol=file \
        --enable-decoder=$films,$sounds --enable-encoder=$pcm,alac,flac \
        --enable-demuxer=mov,matroska,mp3,aac,wav,aiff,caf,flac,ogg,au,w64 \
        --enable-muxer=wav,caf,aiff,mov,mp4,ipod,flac,au \
        --enable-parser=mpegaudio,aac,opus,vorbis,flac,vp8,vp9,av1 \
        --enable-bsf=h264_mp4toannexb,hevc_mp4toannexb,aac_adtstoasc,vp9_superframe,vp9_superframe_split \
        >"$W/configure.log" 2>&1 || {
            tail -20 "$W/configure.log"
            tail -30 ffbuild/config.log
            exit 1
        }
fi
make -j$(nproc) >"$W/make.log" 2>&1 || {
    grep -n "error" "$W/make.log" | head -20
    tail -5 "$W/make.log"
    exit 1
}
# One library after another, as each needs the ones before it. Everything public or shared between them is
# exported, and the few private (ff_) things that one static library takes from another.
llvm-nm -u lib*/lib*.a 2>/dev/null | awk '$NF ~ /^_ff_/ {print $NF}' | sort -u >"$W/wanted"
done=()
for l in avutil swresample swscale avcodec avformat; do
    more=
    [ $l = avcodec ] && more="$DAV1D/out/src/libdav1d.a"
    llvm-nm -gU lib$l/lib$l.a 2>/dev/null | awk \
        '$3 ~ /^_(av_|avpriv_|avcodec|avformat|avio_|avutil|avsubtitle|swr_|swresample|sws_|swscale)/ {print $3}' |
        sort -u >"$W/$l.exp"
    llvm-nm -gU lib$l/lib$l.a 2>/dev/null | awk 'NF == 3 {print $3}' | sort -u | comm -12 - "$W/wanted" \
        >>"$W/$l.exp"
    # Darling asks its wrappers whether the Linux library is there.
    echo "int darling_${l}_available(void) { return 1; }
        int darling_${l}_available_for(const void *a, const void *b) { return 1; }" |
        clang $C -O2 -xc -c - -o "$W/$l.here.o"
    printf '_darling_%s_available\n_darling_%s_available_for\n' $l $l >>"$W/$l.exp"
    clang $L -dynamiclib -Wl,-dead_strip -Wl,-install_name,/usr/lib/native/lib$l.dylib \
        -Wl,-exported_symbols_list,"$W/$l.exp" -Wl,-force_load,lib$l/lib$l.a "$W/$l.here.o" $more ${done[@]} \
        $SYSTEM -o "$OUT/lib$l.dylib"
    done+=("$OUT/lib$l.dylib")
    echo "built lib$l.dylib ($(stat -c %s "$OUT/lib$l.dylib") bytes)"
done
[ -d "$N/root/usr/lib/native" ] && cp "${done[@]}" "$N/root/usr/lib/native/" && echo "copied to the root"
clang $C $L -I. "$N/tests/media/films.c" "${done[@]}" $SYSTEM -o "$N/tests/bin/films" && echo "built tests/bin/films"
