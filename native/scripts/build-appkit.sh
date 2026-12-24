#!/bin/bash
# Builds the Mac side of the windows (appkit/) and the window test, and puts them with the libraries of
# build-libs.sh and fonts into the root folder cider uses. Run inside WSL, after get-root.sh and build-libs.sh.
# Arguments: cg appkit gl test stubs root (default: all).
cd "$(dirname "$0")/.."
. ../scripts/darling.sh
T=$PWD/root
mkdir -p build/appkit

# Cocotron is Darling's AppKit and CoreGraphics, whose private headers the backends need
C=$SRC/src/external/cocotron
FLAGS="-target x86_64-apple-macos12 -isysroot $SDK -I$SRC/src/external/corefoundation/include
    -I$C/AppKit/private-include -I$C/AppKit -I$C/CoreGraphics/include -I$C/CoreGraphics -I$C/AppKit/include
    -I$C/Onyx2D/include -I$C -I$SRC/framework-private-include $HEADERS $ELFCALLS
    -fblocks -O1 -w -fno-modules -fno-objc-arc -DDARLING -DQD_NO_CURSOR_TYPEDEF"
CC="clang $FLAGS $LINK -include math.h -include stdlib.h"
LIBS="$SYSTEM $R/usr/lib/libobjc.A.dylib $(frameworks CoreFoundation Foundation CoreGraphics)"

cg() {
    $CC -bundle -o build/appkit/CoreGraphics appkit/{CoreGraphics,CoreGraphicsWindow,Clipboard}.m appkit/win.c \
        $LIBS $(frameworks CoreServices)
}
appkit() {
    $CC -bundle -o build/appkit/AppKit appkit/{AppKit,AppKitWindow,TitleBar,FilePanels,Explorer,Dragging}.m \
        appkit/win.c $LIBS $(frameworks AppKit OpenGL) $R/System/Library/PrivateFrameworks/Onyx2D.framework/Onyx2D
}
test() {
    $CC -o build/appkit/window appkit/test.m $LIBS $(frameworks AppKit) &&
        $CC -o build/appkit/web appkit/web.m $LIBS $(frameworks AppKit WebKit)
}

# native NAME SOURCE...: a library that takes the place of Darling's wrapper for a Linux library
native() {
    clang $FLAGS $LINK -dynamiclib -Igl -Wno-int-conversion \
        "-Wl,-install_name,/usr/lib/native/lib$1.dylib" -o "build/libs/lib$1.dylib" "${@:2}" $SYSTEM
}
# names NAME: what Darling's wrapper exports
names() { llvm-nm -gU "$R/usr/lib/native/lib$1.dylib" | awk '{print substr($3, 2)}'; }

# OpenGL and EGL, which hand their calls to cider (src/gl.cpp). gl.xml: Khronos' list of OpenGL's functions.
gl() {
    local registry=https://raw.githubusercontent.com/KhronosGroup/OpenGL-Registry
    local commit=1cdd228e34966dd6b95bd203e9f84faba0f371a1
    [ -f build/appkit/gl.xml ] || curl -sSfL -o build/appkit/gl.xml $registry/$commit/xml/gl.xml || return 1
    names GL >build/appkit/gl.names &&
        python3 tools/make_gl.py build/appkit/gl.xml build/appkit/gl.names >build/appkit/libGL.c &&
        native GL build/appkit/libGL.c && native EGL gl/egl.c
}

# Linux libraries that Windows does not have, as if they found no bus: every function returns 0.
stubs() {
    {
        echo .text
        names dbus | awk '{print ".globl _" $1 "\n_" $1 ":"}'
        echo 'xorl %eax, %eax; ret'
    } >build/appkit/dbus.s
    native dbus build/appkit/dbus.s
}

root() {
    put() {
        local d="$T/System/Library/Frameworks/$1/Resources/Backends"
        mkdir -p "$d/Windows.backend/Contents/MacOS" &&
            cp "build/appkit/$2" "$d/Windows.backend/Contents/MacOS/Windows" &&
            cp "appkit/$2.plist" "$d/Windows.backend/Contents/Info.plist" &&
            rm -rf "$d/X11.backend" "$d/Wayland.backend"
    }
    put CoreGraphics.framework/Versions/A CoreGraphics && put AppKit.framework/Versions/C AppKit &&
        cp build/libs/*.dylib "$T/usr/lib/native/" || return 1
    mkdir -p "$T/System/Library/Fonts" "$T/private/etc/fonts/conf.d" &&
        cp appkit/fonts.conf "$T/private/etc/fonts/" &&
        cp -rn /usr/share/fonts/{truetype/{dejavu,liberation},opentype/inter} "$T/System/Library/Fonts/" \
            2>/dev/null
    true
}

one() {
    "$1" >"build/appkit/$1.log" 2>&1 && echo "built $1" || {
        echo "FAILED $1"
        head -n 40 "build/appkit/$1.log"
    }
}
[ $# -gt 0 ] || set -- cg appkit gl test stubs root
for i; do
    if [ "$i" = root ]; then
        wait # for all that it copies
        one root
    else
        one "$i" &
    fi
done
wait
