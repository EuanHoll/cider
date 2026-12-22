#!/bin/bash
# Launch Safari in Darling on a virtual display; report windows, log and any crash backtrace.
# Usage (as root in the WSL distro): launch-test.sh [seconds=20] [screenshot.png] [url]
SECS=${1:-20}; SHOT=${2:-/tmp/safari.png}; URL=${3:-}
HERE=$(cd "$(dirname "$0")/.." && pwd); export PATH=/opt/darling/bin:$PATH DISPLAY=${SOW_DISPLAY:-:7}
P=${DPREFIX:-$HOME/.darling}; APP="/Applications/Safari Technology Preview.app/Contents/MacOS/Safari Technology Preview"
timeout 2 xdpyinfo >/dev/null 2>&1 || { setsid Xvfb $DISPLAY -screen 0 1600x1100x24 >/tmp/xvfb.log 2>&1 & sleep 0.5; }
bash "$HERE/desktop/start-wm.sh"
echo core.%p >/proc/sys/kernel/core_pattern  # in the crashed program's folder: Safari and its services run in /private/tmp
rm -f "$P"/private/tmp/core.*  # crashed XPC services dump here too
: >/tmp/safari.log  # appended to, so a test can add its own marks
timeout -k 2 $((SECS + 5)) bash "$HERE/scripts/run-in-darling.sh" /bin/bash -c 'cd /private/tmp; ulimit -c unlimited; exec "$@"' x "$APP" $URL >>/tmp/safari.log 2>&1 & W=$!
for ((i = 0; i < SECS; i++)); do
  sleep 1; kill -0 $W 2>/dev/null || break
  (( i % 4 == 3 )) && import -window root "$SHOT.tmp.png" && kill -0 $W 2>/dev/null && mv "$SHOT.tmp.png" "$SHOT"  # the last picture before a crash
done
echo "ran for ${i}s"; kill -0 $W 2>/dev/null && import -window root "$SHOT"; rm -f "$SHOT.tmp.png"; echo "== windows"; xwininfo -root -tree | grep -E '^ +0x' | head
echo "== processes"; ps -eo pid,etimes,rss,args | grep -E '/(Safari|WebKit)[^ ]*\.(app|framework)/' | grep -vE 'grep|timeout|darling shell|run-in' | cut -c1-170 | head
kill $W 2>/dev/null; wait $W 2>/dev/null
echo "== log ($(wc -l </tmp/safari.log) lines)"; grep -vE '^\[(gap|missing)\]' /tmp/safari.log | cut -c1-260 | head -${LINES_MAX:-30}
echo "== stubs hit"; grep -E '^\[(gap|missing)\]' /tmp/safari.log | sort | uniq -c | sort -rn | head -60
for c in "$P"/private/tmp/core.*; do [ -s "$c" ] || continue; echo "== crash $c"; timeout 40 python3 -I "$HERE/tools/corestack.py" "$c" "$P" /opt/darling/libexec/darling | cut -c1-230 | head -45; break; done
