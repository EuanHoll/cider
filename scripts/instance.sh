#!/bin/bash
# Run a command against a separate copy of everything, so several people or agents can test at once.
# Usage (as root in the WSL distro): instance.sh <name> <display number> <worktree path> <command...>
# Inside, the usual paths (/root/.darling, /root/build, /root/safari-work, /tmp, the repository) are the copy's own.
# Every test must then run this way: Darling refuses to start while it sees another server for a prefix of the same name.
set -e
N=$1; NUM=$2; TREE=$3; shift 3; I=/root/instances/$N; MAIN=${SOW_MAIN:-/mnt/d/Git/safari-on-windows}
if [ ! -d $I/darling ]; then
  mkdir -p $I/{build,work,tmp}; rsync -a --exclude 'private/tmp/*' /root/.darling/ $I/darling/; rsync -a /root/build/ $I/build/; rsync -a /root/safari-work/ $I/work/
fi
export SOW_DISPLAY=:$NUM
exec unshare --mount --pid --fork --mount-proc --kill-child bash -c '
  I=$1; TREE=$2; MAIN=$3; shift 3; mount --make-rprivate /
  mount --bind $I/darling /root/.darling; mount --bind $I/build /root/build; mount --bind $I/work /root/safari-work; mount --bind "$TREE" "$MAIN"
  mount --bind $I/tmp /tmp; mkdir -p /tmp/.X11-unix; rm -f /tmp/.X*-lock /tmp/.X11-unix/*; cd "$MAIN"; "$@"' x $I "$TREE" "$MAIN" "$@"
