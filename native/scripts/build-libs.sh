#!/bin/bash
# AppKit draws text and pictures with FreeType, fontconfig, libpng, libjpeg, libtiff and giflib. In Darling
# these are the Linux system's own libraries behind small wrappers; Windows has none, so they are built here as
# Mac libraries and take the wrappers' places in usr/lib/native. Run inside WSL once, after get-root.sh:
#   wsl -d safari-on-windows -u root -- bash native/scripts/build-libs.sh
# Sources (licences): FreeType (FTL or GPLv2), fontconfig, libpng, libtiff, giflib, Brotli (all MIT-like),
# libjpeg-turbo (IJG, BSD).
set -e
# without the Windows folders, which CMake would search
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
HERE=$(cd "$(dirname "$0")/.." && pwd)
W=${WORK:-/root/native-window}
OUT=$HERE/build/libs
mkdir -p "$W/src" "$W/lib" "$OUT"
. "$HERE/../scripts/darling.sh"
FLAGS="-target x86_64-apple-macos12 -isysroot $SDK -O2 -w -fno-modules -DDARLING"
FLAGS="$FLAGS -I$SRC/basic-headers -I$SRC/src/external/zlib/zlib"
cd "$W/src"

get() { # folder, address, SHA-256
    [ ! -d "$1" ] || return 0
    curl -sSfL --retry 2 "$2" -o "$1.tar" && echo "$3  $1.tar" | sha256sum -c --quiet && tar xf "$1.tar" || {
        rm -rf "$1.tar" "$1"
        echo "FAILED: the download of $1"
        return 1
    }
    rm "$1.tar"
}
P=
get freetype-2.14.1 https://download.savannah.gnu.org/releases/freetype/freetype-2.14.1.tar.xz \
    32427e8c471ac095853212a37aef816c60b42052d4d9e48230bab3bdf2936ccc &
P="$P $!"
get fontconfig-2.16.0 https://www.freedesktop.org/software/fontconfig/release/fontconfig-2.16.0.tar.xz \
    6a33dc555cc9ba8b10caf7695878ef134eeb36d0af366041f639b1da9b6ed220 &
P="$P $!"
# WOFF2, the usual form of web fonts
get brotli-1.1.0 https://github.com/google/brotli/archive/refs/tags/v1.1.0.tar.gz \
    e720a6ca29428b803f4ad165371771f5398faba397edf6778837a18599ea13ff &
P="$P $!"
get libpng-1.6.50 https://download.sourceforge.net/libpng/libpng-1.6.50.tar.xz \
    4df396518620a7aa3651443e87d1b2862e4e88cad135a8b93423e01706232307 &
P="$P $!"
get libjpeg-turbo-2.1.5.1 \
    https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/2.1.5.1/libjpeg-turbo-2.1.5.1.tar.gz \
    2fdc3feb6e9deb17adec9bafa3321419aa19f8f4e5dea7bf8486844ca22207bf &
P="$P $!"
get tiff-4.7.0 https://download.osgeo.org/libtiff/tiff-4.7.0.tar.xz \
    273a0a73b1f0bed640afee4a5df0337357ced5b53d3d5d1c405b936501f71017 &
P="$P $!"
# only the header; the library is Darling's
get expat-2.6.4 https://github.com/libexpat/libexpat/releases/download/R_2_6_4/expat-2.6.4.tar.xz \
    a695629dae047055b37d50a0ff4776d1d45d0a4c842cf4ccee158441f55ff7ee &
P="$P $!"
get giflib-5.2.2 \
    https://snapshot.debian.org/archive/debian/20261201T000000Z/pool/main/g/giflib/giflib_5.2.2.orig.tar.gz \
    be7ffbd057cadebe2aa144542fd90c6838c6a083b5e8a9048b8ee3b66b29d5fb &
P="$P $!"
for p in $P; do wait $p; done

# CMake finds out about the Mac side by compiling and linking against Darling's libSystem.
cat >"$W/mac.cmake" <<T
set(CMAKE_SYSTEM_NAME Darwin)
set(CMAKE_SYSTEM_PROCESSOR x86_64)
set(CMAKE_C_COMPILER clang)
set(CMAKE_CXX_COMPILER clang++)
set(CMAKE_OSX_SYSROOT "$SDK")
set(CMAKE_OSX_DEPLOYMENT_TARGET 12 CACHE STRING "")
set(CMAKE_AR llvm-ar CACHE FILEPATH "")
set(CMAKE_RANLIB llvm-ranlib CACHE FILEPATH "")
set(CMAKE_INSTALL_NAME_TOOL true CACHE FILEPATH "")
set(CMAKE_C_FLAGS_INIT "$FLAGS")
set(CMAKE_CXX_FLAGS_INIT "$FLAGS")
set(CMAKE_EXE_LINKER_FLAGS_INIT "$LINK")
set(CMAKE_C_STANDARD_LIBRARIES "$SYSTEM")
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
T
cm() { # name, source folder, target, options...: a static library
    local n=$1 s=$2 t=$3
    shift 3
    {
        cmake -S "$s" -B "$W/$n" -G Ninja -DCMAKE_TOOLCHAIN_FILE="$W/mac.cmake" -DCMAKE_BUILD_TYPE=Release \
            -DBUILD_SHARED_LIBS=OFF "$@" && ninja -C "$W/$n" "$t"
    } >"$W/$n.log" 2>&1 || {
        tail -20 "$W/$n.log"
        echo "FAILED $n"
        return 1
    }
}
dylib() { # wrapper's name, static library or objects, more...
    local n=$1 a=$2
    shift 2
    [[ $a == *.a ]] && a="-Wl,-force_load,$a"
    clang $FLAGS $LINK -dynamiclib -install_name /usr/lib/native/lib$n.dylib $a "$@" "$R/usr/lib/libz.1.dylib" \
        "$SYSTEM" -o "$OUT/lib$n.dylib" && echo "built lib$n.dylib"
}
Z="-DZLIB_INCLUDE_DIR=$SRC/src/external/zlib/zlib -DZLIB_LIBRARY=$R/usr/lib/libz.1.dylib"

png() {
    cm png libpng-1.6.50 png_static -DPNG_SHARED=OFF -DPNG_TESTS=OFF -DPNG_TOOLS=OFF \
        -DPNG_HARDWARE_OPTIMIZATIONS=OFF $Z && dylib png "$W/png/libpng16.a"
}
jpeg() {
    cm jpeg libjpeg-turbo-2.1.5.1 jpeg-static -DENABLE_SHARED=OFF -DWITH_SIMD=OFF -DWITH_JPEG8=ON \
        -DWITH_TURBOJPEG=OFF -DCMAKE_POLICY_VERSION_MINIMUM=3.5 && dylib jpeg "$W/jpeg/libjpeg.a"
}
gif() {
    cd giflib-5.2.2
    clang $FLAGS -dynamiclib $LINK -install_name /usr/lib/native/libgif.dylib dgif_lib.c egif_lib.c gifalloc.c \
        gif_err.c gif_hash.c openbsd-reallocarray.c "$SYSTEM" -o "$OUT/libgif.dylib" && echo "built libgif.dylib"
}
tiff() {
    cm tiff tiff-4.7.0 tiff -Dtiff-opengl=OFF -Dtiff-tools=OFF -Dtiff-tests=OFF -Dtiff-docs=OFF \
        -Dtiff-contrib=OFF -Dcxx=OFF -Djpeg=OFF -Dold-jpeg=OFF -Djbig=OFF -Dlerc=OFF -Dlzma=OFF -Dzstd=OFF \
        -Dwebp=OFF -Dlibdeflate=OFF $Z && dylib tiff "$W/tiff/libtiff/libtiff.a"
}
freetype() {
    cm brotli brotli-1.1.0 brotlidec -DBROTLI_DISABLE_TESTS=ON -DBROTLI_BUNDLED_MODE=ON \
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5 || return 1
    cm freetype freetype-2.14.1 freetype -DFT_DISABLE_HARFBUZZ=ON -DFT_DISABLE_BROTLI=OFF \
        -DFT_REQUIRE_BROTLI=ON -DBROTLIDEC_INCLUDE_DIRS="$W/src/brotli-1.1.0/c/include" \
        -DBROTLIDEC_LIBRARIES="$W/brotli/libbrotlidec.a" -DFT_DISABLE_BZIP2=ON -DFT_REQUIRE_PNG=ON \
        -DFT_REQUIRE_ZLIB=ON $Z \
        -DPNG_PNG_INCLUDE_DIR="$W/src/libpng-1.6.50" -DPNG_LIBRARY="$W/png/libpng16.a" \
        -DCMAKE_C_FLAGS="$FLAGS -I$W/png -I$W/src/libpng-1.6.50" &&
        dylib FreeType "$W/freetype/libfreetype.a" "$W/brotli/libbrotlidec.a" "$W/brotli/libbrotlicommon.a" \
            "$OUT/libpng.dylib"
}
# its own build needs gperf and tools made for the target; the few generated files are made here
fontconfig() {
    cd fontconfig-2.16.0
    local g=$W/fontconfig
    mkdir -p $g
    python3 fc-case/fc-case.py fc-case/CaseFolding.txt --template fc-case/fccase.tmpl.h --output fc-case/fccase.h
    python3 fc-lang/fc-lang.py $(cd fc-lang && ls *.orth) --template fc-lang/fclang.tmpl.h \
        --output fc-lang/fclang.h --directory fc-lang
    echo '#include <stdint.h>' >$g/fcstdint.h
    for a in fcalias fcaliastail fcftalias fcftaliastail; do
        : >$g/$a.h
    done
    cat >$g/fcobjshash.h <<'H'
#include <string.h>
struct FcObjectTypeInfo { const char *name; int id; };
static const struct FcObjectTypeInfo fc_names[] = {
#define FC_OBJECT(NAME, Type, Cmp) { FC_##NAME, FC_##NAME##_OBJECT },
#include "fcobjs.h"
#undef FC_OBJECT
};
static const struct FcObjectTypeInfo *FcObjectTypeLookup(const char *s, size_t n) {
    for (unsigned i = 0; i < sizeof fc_names / sizeof *fc_names; i++) if (!strncmp(fc_names[i].name, s, n) && !fc_names[i].name[n]) return &fc_names[i];
    return 0;
}
H
    cat >$g/config.h <<'H'
#define HAVE_DIRENT_H 1
#define HAVE_FCNTL_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRING_H 1
#define HAVE_UNISTD_H 1
#define HAVE_SYS_PARAM_H 1
#define HAVE_SYS_MOUNT_H 1
#define HAVE_STDATOMIC_PRIMITIVES 1
#define HAVE_INTEL_ATOMIC_PRIMITIVES 1
#define HAVE_PTHREAD 1
#define HAVE_MMAP 1
#define HAVE_MKSTEMP 1
#define HAVE_MKOSTEMP 0
#define HAVE_LSTAT 1
#define HAVE_LINK 1
#define HAVE_RANDOM 1
#define HAVE_RAND_R 1
#define HAVE_LRAND48 1
#define HAVE_STRUCT_DIRENT_D_TYPE 1
#define HAVE_STRERROR 1
#define HAVE_STRERROR_R 1
#define HAVE_READLINK 1
#define HAVE_FT_GET_BDF_PROPERTY 0
#define HAVE_FT_GET_PS_FONT_INFO 1
#define HAVE_FT_HAS_PS_GLYPH_NAMES 1
#define HAVE_FT_GET_X11_FONT_FORMAT 1
#define HAVE_FT_DONE_MM_VAR 1
#define FLEXIBLE_ARRAY_MEMBER
#define ALIGNOF_DOUBLE 8
#define ALIGNOF_VOID_P 8
#define SIZEOF_VOID_P 8
#define FC_GPERF_SIZE_T size_t
#define USE_ICONV 0
#define GETTEXT_PACKAGE "fontconfig"
#define PACKAGE "fontconfig"
#define PACKAGE_VERSION "2.16.0"
#define FC_DEFAULT_FONTS "<dir>/System/Library/Fonts</dir>"
#define FC_CACHEDIR "/private/var/tmp/fontconfig"
#define FC_FONTPATH ""
#define FC_TEMPLATEDIR "/private/etc/fonts/conf.d"
#define CONFIGDIR "/private/etc/fonts/conf.d"
#define FONTCONFIG_PATH "/private/etc/fonts"
H
    local o=() f
    for f in cache cfg charset compat dbg default dir format freetype fs hash init lang list match matrix name \
        objs pat ptrlist range serialize stat str weight xml atomic; do
        clang $FLAGS -std=gnu11 -DHAVE_CONFIG_H -I$g -I. -Isrc -I"$W/src/freetype-2.14.1/include" \
            -I"$W/src/expat-2.6.4/lib" -c src/fc$f.c -o $g/fc$f.o &
        o+=($g/fc$f.o)
    done
    clang $FLAGS -std=gnu11 -DHAVE_CONFIG_H -I$g -I. -Isrc -I"$W/src/freetype-2.14.1/include" -c src/ftglue.c \
        -o $g/ftglue.o
    wait
    dylib fontconfig $g/ftglue.o ${o[@]} "$OUT/libFreeType.dylib" "$R/usr/lib/libexpat.1.dylib"
}
if [ $# -gt 0 ]; then
    for f; do
        (
            cd "$W/src"
            $f
        )
    done
else
    (png && freetype && fontconfig) &
    jpeg &
    gif &
    tiff &
    wait
fi
