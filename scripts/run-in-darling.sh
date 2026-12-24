#!/bin/bash
# Run a command inside Darling with Safari's bundled frameworks (stubs are installed by build-stubs.sh). Usage:
# run-in-darling.sh <cmd> [args]
export PATH=/opt/darling/bin:$PATH
A="/Applications/Safari Technology Preview.app/Contents"
exec env -u DYLD_EXTRA darling shell /usr/bin/env DYLD_FRAMEWORK_PATH="$A/Frameworks" \
    DYLD_LIBRARY_PATH="$A/Frameworks" \
    DYLD_INSERT_LIBRARIES=/usr/local/lib/libsafari_compat.dylib $DYLD_EXTRA \
    ${SOW_TRACE:+"SOW_TRACE=$SOW_TRACE"} ${SOW_THROWS:+SOW_THROWS=1} ${SOW_CALLS:+SOW_CALLS=1} \
    ${SOW_LOG:+SOW_LOG=1} ${SOW_DUMP:+"SOW_DUMP=$SOW_DUMP"} ${SOW_UI:+SOW_UI=1} \
    ${SOW_CONSTRAINTS:+SOW_CONSTRAINTS=1} ${SOW_DEPTH:+SOW_DEPTH=$SOW_DEPTH} \
    ${SOW_AFTER:+SOW_AFTER=$SOW_AFTER} "$@"
