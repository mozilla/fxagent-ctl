#!/bin/bash
# vm.sh rollback: root holds the sync lock around the script, the script's stderr still shows, and a held lock stops it.
set -uo pipefail
command -v flock >/dev/null || { echo "skip: no flock here (the manager VM has it)"; exit 0; }
here="$(cd "$(dirname "$0")" && pwd)"; t="$(mktemp -d "${TMPDIR:-/tmp}/rollback-lock.XXXXXX")"; trap 'rm -rf "$t"' EXIT
cmd="$(grep -o 'flock -E 75 .* sudo -u fxa -H bash -s' "$here/vm.sh" | sed "s#/run/fxa-sync.lock#$t/lock#; s#-w 600#-w 1#; s#sudo -u fxa -H ##")"
[ -n "$cmd" ] || { echo "FAIL rollback lock: no lock in vm.sh rollback"; exit 1; }
: > "$t/lock"
err="$(echo 'echo in-the-lock >&2' | $cmd 2>&1)"
[ "$err" = in-the-lock ] && echo "ok   rollback lock: the script runs, and its stderr shows" || { echo "FAIL rollback lock: got '$err'"; exit 1; }
( exec 9< "$t/lock"; flock 9; sleep 3 ) & sleep 1
out="$(echo 'echo ran' | $cmd 2>&1)"; rc=$?
[ "$rc|$out" = "75|" ] && echo "ok   rollback lock: a running sync stops it, with nothing run" || { echo "FAIL rollback lock: rc $rc, '$out'"; exit 1; }
wait
