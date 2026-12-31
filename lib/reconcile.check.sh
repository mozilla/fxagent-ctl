#!/usr/bin/env bash
# Offline check that reconcile labels a PR done only after its full check set settles.
set -u
fail=0
check() { # check <name> <want> <got>
  if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"
  else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi
}

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
eval "$(sed -n '/^cmd_reconcile() {/,/^}/p' "$(dirname "$0")/../fxa-sandbox-ctl")"
PIPE_QUEUE_JQL=x PIPE_STATE_DIR="$tmp"
jira_inflight_keys() { echo FXA-1; }
pipeline_progress() { echo "$1 pr 1"; }
gh_pr_state() { echo "$1 1 OPEN $(cat "$tmp/rollup")"; }
gh_red_infra() { echo "extract(Bad credentials)"; }
_drain_red_behind() { [ -e "$tmp/redbase" ]; }
cmd_label() { echo "$1 $2" >>"$tmp/labels"; }
_jira_keys_for_jql() { :; }
pipeline_skip_prune() { cat >/dev/null; }

run() { : >"$tmp/labels"; echo "$1" >"$tmp/rollup"; cmd_reconcile >/dev/null 2>&1; cat "$tmp/labels"; }
check "thin green set is not done" "" "$(run 'ok=9 fail=0 running=0')"
check "full green set is done" "FXA-1 done" "$(run 'ok=19 fail=0 running=0')"
check "thin infra-red set is not done" "" "$(run 'ok=8 fail=1 running=0')"
check "full infra-red set is done" "FXA-1 done" "$(run 'ok=18 fail=1 running=0')"
# An inflight PR that is red because its base was red gets a branch update, not a label and not a judgment line.
touch "$tmp/redbase"; echo 'ok=18 fail=1 running=0' > "$tmp/rollup"; : > "$tmp/labels"
check "red on a red base: branch updated, no label, no RED line" "FXA-1 pr #1 was red on a red main; branch updated|0|" \
  "$(cmd_reconcile 2>&1 | cut -c1-49)|$(cmd_reconcile 2>&1 | grep -c ' RED ')|$(cat "$tmp/labels")"
echo 'ok=17 fail=1 running=1' > "$tmp/rollup"
check "checks still run: no update yet" "0" "$(cmd_reconcile 2>&1 | grep -c 'branch updated')"
rm -f "$tmp/redbase"

# A thin green set that stays so for 3 h is done: a gate that never reports must not keep it inflight.
rm -f "$tmp/FXA-1.green-at"
check "thin green the first time: not done, the clock starts" "|1" "$(run 'ok=13 fail=0 running=0')|$(ls "$tmp" | grep -c 'FXA-1.green-at')"
echo $(( $(date +%s) - 3 * 3600 - 1 )) > "$tmp/FXA-1.green-at"
check "thin green for 3 h: done, the clock is gone" "FXA-1 done|0" "$(run 'ok=13 fail=0 running=0')|$(ls "$tmp" | grep -c 'FXA-1.green-at')"
echo $(( $(date +%s) - 4 * 3600 )) > "$tmp/FXA-1.green-at"
check "a running check stops the clock" "|0" "$(run 'ok=13 fail=0 running=2')|$(ls "$tmp" | grep -c 'FXA-1.green-at')"
# A PR read that gives "none - -" (no PR, or gh failed) must not stop the keys after it.
( jira_inflight_keys() { printf '%s\n' FXA-1 FXA-2; }
  gh_pr_state() { case "$1" in FXA-1) echo "FXA-1 none - -" ;; *) echo "FXA-2 12 MERGED ok=20 fail=0 running=0" ;; esac; }
  : >"$tmp/labels"; out="$(cmd_reconcile 2>&1)"
  check "a 'none - -' read: that key says so, and the next key still merges" "yes|FXA-2 merged" \
    "$(grep -q 'FXA-1 pr none - (could not read the PR)' <<< "$out" && echo yes)|$(cat "$tmp/labels")"
  exit "$fail" ) || fail=1
# A ticket session has no VM under the ticket's branch: alive answers for it, and only a dead one is a dead runner.
( pipeline_progress() { echo "$1 watching 0s"; }; worktree_branch_for() { echo fxa-1; }; vm_is_running() { return 1; }
  cmd_alive() { return "$DEAD"; }
  check "a live ticket session is watching, not a dead runner" "FXA-1 watching 0s" "$(DEAD=0 cmd_reconcile 2>&1)"
  check "a dead ticket session is a dead runner" "FXA-1 dead-runner" "$(DEAD=1 cmd_reconcile 2>&1 | cut -c1-17)"
  exit "$fail" ) || fail=1
# launch-times with no known step yet must not exit 1: the controller records that as a crash.
eval "$(sed -n '/^_launch_times() {/,/^}/p' "$(dirname "$0")/../fxa-sandbox-ctl")"
pipeline_require() { :; }; pipeline_launch_log() { echo "$tmp/$1.launch.log"; }
printf '1.0\tRun kind: feedback\n' > "$tmp/FXA-1.launch.tsv"
check "launch-times with no known step says so" "no steps recorded yet for FXA-1|0" "$(set -eo pipefail; o="$(_launch_times FXA-1)"; echo "$o|$?")"
printf '65.2\tPR opened: https://example.com/1\n' >> "$tmp/FXA-1.launch.tsv"
check "launch-times prints a known step" "  1m05s  PR opened: https://example.com/1" "$(set -eo pipefail; _launch_times FXA-1)"
exit "$fail"
