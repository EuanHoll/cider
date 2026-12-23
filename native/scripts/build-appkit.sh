#!/bin/bash
# Builds the Mac side of the windows (appkit/) and the window test, and puts them with the libraries of build-libs.sh and fonts into
# the root folder cider uses. Run inside WSL, after get-root.sh and build-libs.sh. Arguments: cg appkit gl test stubs root (default: all).
cd "$(dirname "$0")/.."; N=$PWD; T=$N/root; export N T; mkdir -p build/appkit
export R=${DARLING_ROOT:-/opt/darling/libexec/darling} SRC=${DARLING_SRC:-/root/src/darling} F=System/Library/Frameworks
C=$SRC/src/external/cocotron; SDK=$SRC/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk
fw() { for i in "$@"; do echo "$R/$F/$i.framework/$i"; done; }
CC="clang -target x86_64-apple-macos12 -fuse-ld=lld -isysroot $SDK -I$SRC/src/external/corefoundation/include -I$C/AppKit/private-include -I$C/AppKit -I$C/CoreGraphics/include -I$C/CoreGraphics -I$C/AppKit/include -I$C/Onyx2D/include -I$C -I$SRC/framework-private-include -I$SRC/framework-include -I$SRC/basic-headers -I$SRC/src/startup/mldr/elfcalls -nostdlib -Wl,-syslibroot,$R -Wl,-no_fixup_chains -fblocks -O1 -w -fno-modules -fno-objc-arc -DDARLING -DQD_NO_CURSOR_TYPEDEF -include math.h -include stdlib.h"
LIBS="$R/usr/lib/libSystem.B.dylib $R/usr/lib/libobjc.A.dylib $(fw CoreFoundation Foundation CoreGraphics)"
cg() { $CC -bundle -o build/appkit/CoreGraphics appkit/CoreGraphics.m appkit/win.c $LIBS $(fw CoreServices); }
appkit() { $CC -bundle -o build/appkit/AppKit appkit/AppKit.m appkit/win.c $LIBS $(fw AppKit OpenGL) $R/System/Library/PrivateFrameworks/Onyx2D.framework/Onyx2D; }
test() { $CC -o build/appkit/window appkit/test.m $LIBS $(fw AppKit) && $CC -o build/appkit/web appkit/web.m $LIBS $(fw AppKit WebKit); }
native() { ${CC%% -include*} -dynamiclib -Igl -Wno-int-conversion "-Wl,-install_name,/usr/lib/native/lib$1.dylib" -o "build/libs/lib$1.dylib" "${@:2}" "$R/usr/lib/libSystem.B.dylib"; }
names() { llvm-nm -gU "$R/usr/lib/native/lib$1.dylib" | awk '{print substr($3, 2)}'; }
# OpenGL and EGL, which hand their calls to cider (src/gl.cpp). gl.xml: Khronos' list of OpenGL's functions.
gl() {
    [ -f build/appkit/gl.xml ] || curl -sSfL -o build/appkit/gl.xml https://raw.githubusercontent.com/KhronosGroup/OpenGL-Registry/main/xml/gl.xml || return 1
    names GL > build/appkit/gl.names && python3 tools/make_gl.py build/appkit/gl.xml build/appkit/gl.names > build/appkit/libGL.c && native GL build/appkit/libGL.c && native EGL gl/egl.c
}
# Linux libraries that Windows does not have, as if they found no bus: every function returns 0.
stubs() {
    for i in dbus; do
        { echo .text; names $i | awk '{print ".globl _" $1 "\n_" $1 ":"}'; echo 'xorl %eax, %eax; ret'; } > build/appkit/$i.s; native $i build/appkit/$i.s || return 1
    done
}
root() {
    put() { local d="$T/$F/$1/Resources/Backends"; mkdir -p "$d/Windows.backend/Contents/MacOS" && cp "build/appkit/$2" "$d/Windows.backend/Contents/MacOS/Windows" && cp "appkit/$2.plist" "$d/Windows.backend/Contents/Info.plist" && rm -rf "$d/X11.backend" "$d/Wayland.backend"; }
    put CoreGraphics.framework/Versions/A CoreGraphics && put AppKit.framework/Versions/C AppKit && cp build/libs/*.dylib "$T/usr/lib/native/" || return 1
    mkdir -p "$T/System/Library/Fonts" "$T/private/etc/fonts/conf.d" && cp appkit/fonts.conf "$T/private/etc/fonts/" && cp -rn /usr/share/fonts/{truetype/{dejavu,liberation},opentype/inter} "$T/System/Library/Fonts/" 2>/dev/null; true
}
one() { "$1" > "build/appkit/$1.log" 2>&1 && echo "built $1" || { echo "FAILED $1"; head -n 40 "build/appkit/$1.log"; }; }
for i in $(for a in "${@:-cg appkit gl test stubs root}"; do echo $a; done); do if [ "$i" = root ]; then wait; one root; else one "$i" & fi; done; wait
