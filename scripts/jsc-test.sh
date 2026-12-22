#!/bin/bash
# Run tests/jsc-smoke.js in Safari's own JavaScript engine and check the output.
HERE=$(cd "$(dirname "$0")/.." && pwd); P=${DPREFIX:-$HOME/.darling}; F="/Applications/Safari Technology Preview.app/Contents/Frameworks"
/opt/darling/bin/darling shell /usr/bin/true   # starting Darling empties its /tmp, so copy the test afterwards
cp "$HERE/tests/jsc-smoke.js" "$P/private/tmp/jsc-smoke.js"
OUT=$(timeout 20 bash "$HERE/scripts/run-in-darling.sh" "$F/JavaScriptCore.framework/Versions/A/Helpers/jsc" /private/tmp/jsc-smoke.js 2>&1 | grep -v '^objc\[')
echo "$OUT"
for want in 'fib(32)=2178309' '1,2,3 abx 2026' '1 January 1970'; do grep -qF "$want" <<<"$OUT" || { echo "FAIL: missing '$want'"; exit 1; }; done; echo PASS
