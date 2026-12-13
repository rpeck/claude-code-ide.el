#!/bin/bash
# Temporary: stress the status hook script under strace on Linux CI, to
# find how two writers hold its lock at once.  Skipped elsewhere.
[ "$(uname)" = Linux ] && [ -n "$CI" ] || { echo "skipped: not Linux CI"; exit 0; }
cd "$(dirname "$0")/.." || exit 1
sudo apt-get install -y strace >/dev/null 2>&1 || { echo "skipped: no strace"; exit 0; }
EMACS=${EMACS:-emacs}
"$EMACS" -batch -L . --eval "(progn (require 'claude-code-ide-session-status) (princ (claude-code-ide-session-status--script-text)))" > /tmp/hook.sh
echo "kernel: $(uname -r)  fs: $(stat -f -c %T "${RUNNER_TEMP:-/tmp}")  sh: $(readlink -f /bin/sh)  coreutils: $(rm --version | head -1)"
for run in $(seq 40); do
  D="${RUNNER_TEMP:-/tmp}/ev-$run"; mkdir -p "$D"
  strace -f -qq -e trace=mkdir,mkdirat,rmdir,unlink,unlinkat,rename,renameat,renameat2 -o "$D.st" \
    sh -c 'i=0; while [ $i -lt 20 ]; do echo "{}" | sh /tmp/hook.sh "$0" n1 Stop & i=$((i+1)); done; wait' "$D"
  n=$(ls "$D" | grep -c '^n1-')
  if [ "$n" != 20 ]; then
    echo "run $run: $n events, seq $(cat "$D/.n1.seq")"
    grep -E 'n1\.lock' "$D.st" | head -300
    exit 1
  fi
done
echo "no loss in 40 runs under strace"
# Without strace, the same loop
for run in $(seq 40); do
  D="${RUNNER_TEMP:-/tmp}/nv-$run"; mkdir -p "$D"
  sh -c 'i=0; while [ $i -lt 20 ]; do echo "{}" | sh /tmp/hook.sh "$0" n1 Stop & i=$((i+1)); done; wait' "$D"
  n=$(ls "$D" | grep -c '^n1-')
  [ "$n" = 20 ] || echo "plain run $run: $n events, seq $(cat "$D/.n1.seq")"
done
exit 0
