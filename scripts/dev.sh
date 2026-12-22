#!/bin/bash
# Rebuild the compat library and launch Safari, keeping output short. Usage: dev.sh [seconds] [url]; full log in /tmp/l.log
cd "$(dirname "$0")/.."; /opt/darling/bin/darling shutdown >/dev/null 2>&1; bash scripts/build-compat.sh >/tmp/cc.log 2>&1; grep -E 'error|built' /tmp/cc.log | head -30; grep -q built /tmp/cc.log || exit 1
[ -z "$STUBS" ] || bash scripts/build-stubs.sh | grep -E "FAILED|built" -A3
rm -f /root/.darling/private/tmp/msgSends-*; mkdir -p build
timeout $((${1:-15} + 60)) bash scripts/launch-test.sh ${1:-15} build/safari.png $2 >/tmp/l.log 2>&1 </dev/null
grep -vE 'objc\[|MESA|^registers|^ +r8|^ +\[0x|^\[rsp|^fault in|_syscall|_sigexc' /tmp/l.log | cut -c1-${COLS:-210} | head -${ROWS:-90}
