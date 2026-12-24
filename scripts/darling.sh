# Where Darling is, and what every script tells clang that compiles or links Mac programs. Read with "." by them.

SRC=${DARLING_SRC:-/root/src/darling}           # its source, for the headers (get-darling-source.sh)
R=${DARLING_ROOT:-/opt/darling/libexec/darling} # its install, for the libraries (install_darling.sh)
SDK=$SRC/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk

HEADERS="-I$SRC/src/external/corefoundation/include -I$SRC/framework-include -I$SRC/basic-headers"
ELFCALLS="-I$SRC/src/startup/mldr/elfcalls" # how a Mac library reaches one of the system's outside

# Our own libraries say that they are for macOS 13
LINK="-fuse-ld=lld -nostdlib -Wl,-syslibroot,$R -Wl,-no_fixup_chains"
LINK13="-target x86_64-apple-macos13 -Wl,-platform_version,macos,13.0,13.0 $LINK"
SYSTEM=$R/usr/lib/libSystem.B.dylib

# frameworks NAME...: the files to link with
frameworks() {
    local name
    for name; do echo "$R/System/Library/Frameworks/$name.framework/$name"; done
}

# own_objects FOLDER CHECKOUT: throws the objects of another checkout away, which are not this one's, however new
own_objects() {
    mkdir -p "$1"
    [ "$(cat "$1/from" 2>/dev/null)" = "$2" ] || {
        rm -f "$1"/*.o
        echo "$2" >"$1/from"
    }
}

# newer FILE OTHER...: FILE is newer than all the others
newer() {
    local file=$1 other
    shift
    for other; do [ "$file" -nt "$other" ] || return 1; done
}

# compile OBJECT SOURCE COMMAND...: unless the object is newer than all that it was made of last time
compile() {
    local object=$1 source=$2
    shift 2
    [ -e "$object.d" ] && newer "$object" "$source" $(sed 's/^[^:]*://; s/\\$//' "$object.d") && return
    "$@" -MMD -MF "$object.d" -c "$source" -o "$object"
}
