#!/bin/bash
# Build Darling's SwiftUI (OpenSwiftUI) and its four libraries so that they are quick: Darling compiles them
# with -Onone and their C++ without any -O, and looks every value of a view up in one long list
# (build-swiftui.patch). Same install names, same exports.
# Usage (as root in the WSL distro):
#   build-swiftui.sh            download what is missing and build, result in $W/out
#   build-swiftui.sh install    use the result in Darling's prefix; PREFIX=native/root for cider.exe
#   build-swiftui.sh remove     go back to the installed one
# 4 GB in $W, about 10 minutes; safe to repeat. MODE=batch compiles file by file instead of whole-module.
set -e
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
HERE=$(cd "$(dirname "$0")" && pwd)
W=${SWIFTUI_WORK:-/root/swiftui-fast}
SRC=${DARLING_SRC:-/root/src/darling}
D=/opt/darling/libexec/darling
PREFIX=${PREFIX:-/root/.darling}
MODE=${MODE:-wmo}
OUT=$W/out
TC=swift-6.3.3-RELEASE
export LD_LIBRARY_PATH=$W/lib
F=System/Library/Frameworks/SwiftUI.framework
LIBS="Logging OpenObservation OpenAttributeGraph OpenRenderBox"

# build-stubs.sh keeps the real SwiftUI as "SwiftU~" next to a small library with Safari's missing names; that
# is the one to replace.
files() {
    echo "$PREFIX/$F/Versions/A/SwiftU~"
    for l in $LIBS; do
        echo $PREFIX/usr/lib/lib$l.dylib
    done
}
case $1 in
install)
    [ -e "$PREFIX/$F/Versions/A/SwiftU~" ] || {
        echo "run build-stubs.sh first"
        exit 1
    }
    files | while read -r f; do
        [ ! -e "$f" ] || [ -e "$f.slow" ] || mv "$f" "$f.slow"
        cp "$OUT/$(basename "$f")" "$f.new"
        mv "$f.new" "$f"
    done
    exit
    ;;
remove)
    files | while read -r f; do [ ! -e "$f.slow" ] || mv -f "$f.slow" "$f"; done
    exit
    ;;
?*)
    echo "unknown: $1"
    exit 1
    ;;
esac

# --- the toolchain and the sources at the commits Darling pins
mkdir -p $W/{dl,top/src/external,build,out,lib}
cd $W
if [ ! -x tc/usr/bin/swiftc ]; then
    # signed by swift.org
    A=$TC-ubuntu24.04.tar.gz
    SUM=da8272a5fddccd65b1529ed0e52e04526e2eadd4237d58d6220efeb973c6cd19
    [ -s dl/$A ] || curl -fsSL --retry 2 https://download.swift.org/${TC,,}/ubuntu2404/$TC/$A -o dl/$A
    echo "$SUM  dl/$A" | sha256sum -c --quiet || {
        rm dl/$A
        echo "the download of Swift is damaged"
        exit 1
    }
    mkdir -p tc
    tar xzf dl/$A -C tc --strip-components=1 --exclude='*lldb*' --exclude='*swift_static*' --exclude='*wasm*' \
        --exclude='*embedded*' --exclude='*/usr/share/*'
    rm dl/$A
fi
# swiftc wants ncurses; keep it out of the system
[ -e lib/libncurses.so.6 ] || (
    cd dl
    apt-get download -q libncurses6
    dpkg -x libncurses6_*.deb nc
    cp -a nc/usr/lib/*/lib*.so* ../lib/
)
ln -sfn $SRC/Developer top/Developer
for d in $SRC/src/*; do [ ${d##*/} = external ] || ln -sfn $d top/src/; done
for d in $SRC/src/external/*; do
    [ -e top/src/external/${d##*/}/.git ] && [ ! -L top/src/external/${d##*/} ] || ln -sfn $d top/src/external/
done
for r in swift OpenSwiftUI OpenAttributeGraph OpenRenderBox OpenObservation OpenCoreGraphics OpenCombine \
    swift-log swift-runtime-headers swift-foundation swift-cmark swift-system; do
    h=$(git -C $SRC rev-parse HEAD:src/external/$r)
    d=top/src/external/$r
    [ "$(git -C $d rev-parse HEAD 2>/dev/null)" = $h ] && [ ! -L $d ] && continue
    rm -f $d 2>/dev/null || :
    git init -q $d
    u=https://github.com/darlinghq/$r
    case $r in swift) u=https://github.com/darlinghq/darling-swift ;; swift-system)
        u=https://github.com/apple/swift-system
        ;;
    esac
    GIT_LFS_SKIP_SMUDGE=1 git -C $d fetch -q --depth 1 $u $h
    GIT_LFS_SKIP_SMUDGE=1 git -C $d checkout -q FETCH_HEAD
done

# OpenAttributeGraph looked every attribute up in one long list; the patch gives it a table (see there)
o=top/src/external/OpenAttributeGraph
git -C $o diff | cmp -s - "$HERE/build-swiftui.patch" || {
    git -C $o checkout -q HEAD -- .
    git -C $o apply "$HERE/build-swiftui.patch"
}

# --- Darling's own recipe, optimised, without the parts SwiftUI does not need
X=top/src/external/swift
r=overlays/OpenSwiftUI/openswiftui.cmake
git -C $X show HEAD:CMakeLists.txt | sed \
    -e '/^include(prebuilt_install/d; /include(swift-demangle/d; /include(overlays\/\(AssetKit\|CryptoKit\|AppleArchive\|OSLog\)\//d' \
    \
    -e '/# ArgumentParserInternal.framework/,/# DeviceSpecSupport.framework/d; /^# Newer SDKs split/,$d' \
    >$X/CMakeLists.txt
git -C $X show HEAD:$r | sed \
    -e 's/-Onone/-O/g; s/COMMAND "${osui_clang}"/& -O2 -DNDEBUG/; /^include("${OPENSWIFTUI_DIR}\/tests.cmake")/,$d' \
    >$X/$r
mkdir -p cmake
echo >cmake/darling_lib.cmake
echo >cmake/InstallSymlink.cmake
cat >cmake/CMakeLists.txt <<'C'
cmake_minimum_required(VERSION 3.20)
project(swiftui_fast C CXX)
list(APPEND CMAKE_MODULE_PATH ${CMAKE_SOURCE_DIR})
set(DARLING_TOP_DIRECTORY ${W}/top)
set(DARLING_ARCHS_64BIT x86_64)
set(BUILD_TARGET_64BIT TRUE)
include(${SRC}/cmake/swift_toolchain.cmake)
include(${SRC}/cmake/darling_swift.cmake)
# Only the objects are made here, the script links them against the installed libraries: a library is the list of its objects.
file(WRITE ${CMAKE_BINARY_DIR}/none.c "")
function(add_darling_library name)
	add_library(${name} STATIC EXCLUDE_FROM_ALL ${CMAKE_BINARY_DIR}/none.c)
	list(REMOVE_ITEM ARGN SHARED)
	set_property(GLOBAL PROPERTY objects_${name} ${ARGN})
endfunction()
function(reexport)
endfunction()
function(InstallSymlink)
endfunction()
# The overlays are only needed as modules to import, which is much quicker than compiling them.
function(_darling_swift_compile name out)
	cmake_parse_arguments(C "" "OBJECT;MODULE;COMMENT" "SOURCES;COMMON;DEPENDS" ${ARGN})
	set(dir ${CMAKE_CURRENT_BINARY_DIR}/swift-objects/${name})
	file(MAKE_DIRECTORY ${dir})
	list(JOIN C_SOURCES "\"\n\"" lines)
	_darling_swift_write_if_different(${dir}/sources.rsp "\"${lines}\"\n")
	if (NOT name MATCHES "^(Logging|OpenObservation|OpenAttributeGraph|OpenAttributeGraphShims|OpenRenderBox|OpenRenderBoxShims|SwiftUI)\\.")
		list(REMOVE_ITEM C_COMMON -Xfrontend)
		add_custom_command(OUTPUT ${C_MODULE} DEPENDS ${C_SOURCES} ${C_DEPENDS} COMMENT "Module ${name}" VERBATIM
			COMMAND ${SWIFT_COMPILER} -frontend -emit-module @${dir}/sources.rsp -suppress-warnings ${C_COMMON} -plugin-path ${SWIFT_TOOLCHAIN_USR}/lib/swift/host/plugins -o ${C_MODULE})
		set(${out} ${C_MODULE} PARENT_SCOPE)
		return()
	endif()
	foreach(m AppKit Combine CoreText QuartzCore Symbols UniformTypeIdentifiers) # imported, but Darling's recipe orders only the libraries
		list(APPEND C_DEPENDS ${DARLING_SWIFT_MODULE_DIR}/x86_64/${m}.swiftmodule)
	endforeach()
	set(objects)
	set(map)
	set(i 0)
	foreach(src IN LISTS C_SOURCES)
		list(APPEND objects ${dir}/${i}.o)
		list(APPEND map "\"${src}\": {\"object\": \"${dir}/${i}.o\"}")
		math(EXPR i "${i} + 1")
	endforeach()
	list(JOIN map ",\n" map)
	_darling_swift_write_if_different(${dir}/map.json "{\n${map}\n}\n")
	set(how -wmo -num-threads ${DARLING_SWIFT_JOBS})
	if (MODE STREQUAL batch)
		set(how -no-whole-module-optimization -enable-batch-mode -j ${DARLING_SWIFT_JOBS})
	endif()
	add_custom_command(OUTPUT ${objects} ${C_MODULE} DEPENDS ${C_SOURCES} ${C_DEPENDS} COMMENT "${C_COMMENT}" VERBATIM
		COMMAND ${SWIFT_COMPILER} -c ${how} -output-file-map ${dir}/map.json @${dir}/sources.rsp -suppress-warnings ${C_COMMON} -emit-module -emit-module-path ${C_MODULE})
	set(${out} ${objects} PARENT_SCOPE)
endfunction()
set(DARLING_BUILD_OPENSWIFTUI ON CACHE STRING "")
add_subdirectory(${W}/top/src/external/swift swift)
foreach(name swiftSwiftUI OpenSwiftUILogging OpenSwiftUIObservation OpenSwiftUIAttributeGraph OpenSwiftUIRenderBox)
	get_property(objects GLOBAL PROPERTY objects_${name})
	list(JOIN objects "\n" lines)
	file(WRITE ${CMAKE_BINARY_DIR}/${name}.objects "${lines}\n")
	list(APPEND all ${objects})
endforeach()
set_property(GLOBAL PROPERTY all_objects ${all})
C
# (the objects are known in that directory only, so the target is made there)
cat >>$X/CMakeLists.txt <<'C'
foreach(name swiftSwiftUI OpenSwiftUILogging OpenSwiftUIObservation OpenSwiftUIAttributeGraph OpenSwiftUIRenderBox)
	get_property(objects GLOBAL PROPERTY objects_${name})
	list(APPEND all ${objects})
endforeach()
add_custom_target(objects DEPENDS ${all})
C
cmake -G Ninja -S cmake -B build/$MODE -DW=$W -DSRC=$SRC -DMODE=$MODE -DSWIFT_TOOLCHAIN=$W/tc \
    -DDARLING_SWIFT_JOBS=${JOBS:-$(nproc)} \
    -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ -Wno-dev >build/$MODE.log || {
        tail -40 build/$MODE.log
        exit 1
    }
nice ninja -C build/$MODE objects

# --- link as Darling does
sw() { for l; do echo $D/usr/lib/swift/libswift$l.dylib; done; }
fw() { for l; do echo $D/System/Library/Frameworks/$l.framework/$l; done; }
ld() { # target, install name, output name, more arguments
    local t=$1 n=$2 o=$3
    shift 3
    clang -target x86_64-apple-macos26 -nostdlib -dynamiclib -fuse-ld=lld \
        -Wl,-platform_version,macos,26.0,11.0 -Wl,-syslibroot,$D -Wl,-no_fixup_chains \
        -Wl,-ignore_auto_link -install_name $n -Wl,-compatibility_version,1.0.0 -Wl,-adhoc_codesign \
        @build/$MODE/$t.objects "$@" -o $OUT/$o
}
common="$(sw Core _Concurrency Synchronization Darwin Dispatch ObjectiveC CoreFoundation CoreGraphics Foundation XPC CoreText QuartzCore UniformTypeIdentifiers) $(fw Combine CoreFoundation CoreGraphics Foundation QuartzCore)"
common="$common $D/usr/lib/libobjc.A.dylib $D/usr/lib/libc++.1.dylib $D/usr/lib/libc++abi.dylib $D/usr/lib/libz.1.dylib $D/usr/lib/libSystem.B.dylib"
ld OpenSwiftUILogging /usr/lib/libLogging.dylib libLogging.dylib $common
ld OpenSwiftUIObservation /usr/lib/libOpenObservation.dylib libOpenObservation.dylib $common
ld OpenSwiftUIAttributeGraph /usr/lib/libOpenAttributeGraph.dylib libOpenAttributeGraph.dylib $common
ld OpenSwiftUIRenderBox /usr/lib/libOpenRenderBox.dylib libOpenRenderBox.dylib $common
# Not with -flat_namespace, as Darling does: each program then looks for 24000 names in each of its 460
# libraries, a quarter of a second. -interposable: calls within it can still be replaced; compat/swiftui.m does
# that, and Safari crashes at the first suggestion without it
ld swiftSwiftUI /$F/Versions/A/SwiftU~ SwiftU~ -Wl,-interposable -Wl,-undefined,dynamic_lookup \
    -Wl,-weak_library,$(fw Combine) \
    $(sw Core Observation _Concurrency _StringProcessing AppKit CoreFoundation CoreGraphics CoreText Darwin \
        Dispatch Foundation ObjectiveC UniformTypeIdentifiers os) \
    $(fw CoreGraphics CoreText QuartzCore UniformTypeIdentifiers Security AppKit) -Wl,-weak_library,$(fw Symbols) \
    $OUT/lib{Logging,OpenObservation,OpenAttributeGraph,OpenRenderBox}.dylib $D/usr/lib/libobjc.A.dylib \
    $D/usr/lib/libSystem.B.dylib
python3 $HERE/own-names.py $OUT/SwiftU~

# --- no name that the installed ones export may be missing. Inlined C++ helpers (weak, never imported by
# anything) are only counted.
bad=0
for l in SwiftUI $LIBS; do
    old=$D/usr/lib/lib$l.dylib
    new=$OUT/lib$l.dylib
    [ $l = SwiftUI ] && {
        old=$D/$F/Versions/A/SwiftUI
        new=$OUT/SwiftU~
    }
    for x in old new; do llvm-nm -gjU ${!x} | LC_ALL=C sort -u >build/$l.$x; done
    LC_ALL=C comm -23 build/$l.old build/$l.new >build/$l.missing
    n=$(grep -vc '^__Z' build/$l.missing || :)
    bad=$((bad + n))
    echo \
        "$l: $(stat -Lc %s $old) -> $(stat -c %s $new) bytes, $(wc -l <build/$l.old) exports, missing $n and $(grep -c '^__Z' build/$l.missing || :) C++ helpers"
done
[ $bad = 0 ] || {
    echo "see $W/build/*.missing"
    exit 1
}
