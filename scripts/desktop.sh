#!/bin/bash
# Show Safari on the Windows desktop: its own copy of the Darling prefix, on a VNC display that a browser window shows (see Safari.cmd).
# Usage (as root in the WSL distro): desktop.sh [--update] [url]
# --update takes over the newest build from the development prefix.
set -e
HERE=$(cd "$(dirname "$0")/.." && pwd); export PATH=/opt/darling/bin:$PATH
DEV=$HOME/.darling; export DPREFIX=$HOME/.darling-desktop DISPLAY=:8; RUN=$HOME/safari-desktop; PORT=6088; mkdir -p "$RUN"; rm -f "$RUN/state"; chmod 700 "$RUN"
if [ "$1" = --update ]; then UPDATE=1; shift; fi
command -v Xvnc >/dev/null && command -v websockify >/dev/null && command -v openbox >/dev/null && [ -d /usr/share/novnc ] || { apt-get update -q; apt-get install -yq --no-install-recommends tigervnc-standalone-server tigervnc-tools novnc websockify rsync openbox; } >"$RUN/install.log" 2>&1
darling shutdown >/dev/null 2>&1 || true
if [ -n "$UPDATE" ] || [ ! -d "$DPREFIX/Applications/Safari Technology Preview.app" ]; then
  darling shell /usr/bin/true; darling shutdown >/dev/null 2>&1 || true  # makes the prefix, or updates it after a new Darling
  # Everything but the profile (Users, preferences) follows the development prefix; that is copied only the first time.
  [ -d "$DPREFIX/Applications/Safari Technology Preview.app" ] && KEEP="--exclude=/Users --exclude=/private/var/root" || KEEP=
  rsync -a --delete --exclude='/private/tmp/*' --exclude='/private/var/run/*' --exclude='/.*.sock' --exclude=/.init.pid --exclude='/.darling-*' $KEEP "$DEV/" "$DPREFIX/"
fi
if [ ! -s "$RUN/password" ]; then head -c 6 /dev/urandom | base64 | tr '+/' 'ab' >"$RUN/password"; fi
vncpasswd -f <"$RUN/password" >"$RUN/passwd"; chmod 600 "$RUN"/pass*
# Only this computer can connect (loopback), and only with the password: any web page could otherwise reach the port.
ss -ltn | grep -q ':5908 ' || { setsid Xvnc :8 -geometry "${SIZE:-1600x1000}" -depth 24 -localhost=1 -interface 127.0.0.1 -rfbport 5908 -PasswordFile "$RUN/passwd" -SecurityTypes VncAuth -AlwaysShared >"$RUN/xvnc.log" 2>&1 </dev/null & }
ss -ltn | grep -q ":$PORT " || { setsid websockify --web /usr/share/novnc 127.0.0.1:$PORT 127.0.0.1:5908 >"$RUN/websockify.log" 2>&1 </dev/null & }
for i in $(seq 40); do ss -ltn | grep -q ":$PORT " && ss -ltn | grep -q ':5908 ' && break; sleep 0.1; done
bash "$HERE/desktop/start-wm.sh"
echo "http://localhost:$PORT/vnc.html#autoconnect=1&resize=scale&reconnect=1&show_dot=0&password=$(cat "$RUN/password")" >"$RUN/address"
APP="/Applications/Safari Technology Preview.app/Contents/MacOS/Safari Technology Preview"
setsid bash "$HERE/scripts/run-in-darling.sh" /bin/bash -c 'cd /private/tmp; exec "$@"' x "$APP" ${1:-https://example.com/} >"$RUN/safari.log" 2>&1 </dev/null & echo started >"$RUN/state"
wait $!  # until Safari quits; also keeps WSL from stopping the distro meanwhile
