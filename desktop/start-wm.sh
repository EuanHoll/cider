#!/bin/bash
# Start the window manager on $DISPLAY unless one runs there.
HERE=$(cd "$(dirname "$0")" && pwd)
xprop -root _NET_SUPPORTING_WM_CHECK 2>/dev/null | grep -q 'window id' && exit
mkdir -p ~/.themes; ln -sfn "$HERE/themes/Mac" ~/.themes/Mac
# With the host name Darling gives its windows; openbox adds "(host)" to the titles of others.
setsid unshare -u sh -c 'hostname localhost; exec openbox --config-file "$0"' "$HERE/rc.xml" >/tmp/openbox$DISPLAY.log 2>&1 </dev/null &
for i in $(seq 30); do xprop -root _NET_SUPPORTING_WM_CHECK 2>/dev/null | grep -q 'window id' && break; sleep 0.1; done
