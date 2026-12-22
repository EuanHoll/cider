#!/bin/bash
# Stop Darling for the prefix ($DPREFIX or ~/.darling) and wait until its server is really gone: a start that comes too soon is refused.
export PATH=/opt/darling/bin:$PATH; P=${DPREFIX:-$HOME/.darling}
servers() { for p in $(pgrep -f "^darlingserver $P "); do [ "$(readlink /proc/$p/ns/pid)" = "$(readlink /proc/self/ns/pid)" ] && echo $p; done; }  # not those of instance.sh
darling shutdown >/dev/null 2>&1
for i in $(seq 50); do [ -z "$(servers)" ] && exit; sleep 0.1; done
kill -9 $(servers); sleep 0.3
