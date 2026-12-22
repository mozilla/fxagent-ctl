#!/usr/bin/env bash
# Offline check: a person's stop during Open PR ends the wrap-up before the push, or learns that it is too late.
source "$(dirname "$0")/session-check-head.sh"
k=agent-fc1; L="$tmp/log"
runtime_load() { :; }; errors_record() { echo "error $2" >> "$L"; }; _session_history_add() { :; }
_session_turn_kill() { echo kill >> "$L"; session_set "$1" turn_open 0; }
vm_exec() { case "$*" in *"rm -f"*) echo "rm handoff" >> "$L" ;; esac; return 0; }
_session_sh() { echo "handoff check: ok"; }
session_checkout() { mkdir -p "$2"; [ "${CANCEL_AT:-}" != checkout ] || session_set "$k" wrap_cancel 1; }; session_checkout_remove() { :; }
memory_collect_session() { :; }; _session_dirty_trees() { :; }; _checkout_gate_on() { return 1; }
_session_finish_notes() { :; }; _session_record_summary() { :; }; _thread_ok() { return 1; }
finish_push_and_pr() { echo "push, a stop says: $(session_interrupt "$k")" >> "$L"; echo https://github.com/o/r/pull/1; }
_real_turn="$(declare -f _session_turn)"
_session_turn() { session_set "$1" turn_open 1; [ "${CANCEL_AT:-}" != turn ] || session_set "$1" wrap_cancel 1; }
_session_turn_running() { [ "${CANCEL_AT:-}" = turn ]; }
sleep() { :; }
run() { : > "$L"; echo "{\"key\":\"$k\",\"state\":\"wrapping\",\"runtime\":\"claude\"}" > "$SESSION_DIR/$k.json"; : > "$SESSION_DIR/$k.finish.log"
  [ "${CANCEL_AT:-}" != start ] || session_set "$k" wrap_cancel 1
  _cmd_session_finish "$k" >/dev/null 2>&1; echo "$?|$(paste -sd, - < "$L")|$(session_get "$k" state)|$(session_get "$k" turn_open)|$(session_get "$k" last_error)"; }
check "a stop during the wrap-up turn: the turn ends, no push, no error" "1|kill,rm handoff|active|0|" "$(CANCEL_AT=turn run)"
check "a stop before the turn starts: no turn, no push" "1|rm handoff|active|0|" "$(CANCEL_AT=start run)"
check "a stop during the host's own checks: no push" "1|rm handoff|active|0|" "$(CANCEL_AT=checkout run)"
check "a stop during the push is too late: the PR opens, and the stop is spent" "0|push, a stop says: $k pushing,rm handoff|active|0||" "$(run)|$(session_get "$k" wrap_cancel)"

# The other side: the flag is set, and the answer waits for the job to settle.
session_set "$k" state wrapping wrap_pushing "" wrap_cancel ""
sleep() { session_set "$k" state active; }
check "an interrupt during a wrap-up sets the flag and waits for the job" "$k interrupted|1" "$(session_interrupt "$k")|$(session_get "$k" wrap_cancel)"
check "an interrupt with nothing running stays idle" "$k idle" "$(session_interrupt "$k")"

# The next turn tells the agent not to go on with the stopped wrap-up, once.
eval "$_real_turn"
_session_open() { return 0; }; _session_steer_unshown() { :; }; circleci_digests() { :; }; _session_pr_parts() { return 1; }
SENT="$tmp/sent" # _session_turn has a local tmp
runtime_send() { cat "$2" > "$SENT"; }
session_set "$k" claude_session_id fake-sid-0001
_session_turn "$k" "make it bold"
check "the next message says that the wrap-up was stopped" "1|1|" "$(grep -c 'a person stopped the last wrap-up' "$tmp/sent")|$(grep -c 'make it bold' "$tmp/sent")|$(session_get "$k" wrap_cancel)"
_session_turn "$k" "and larger"
check "only the next one" "and larger" "$(cat "$tmp/sent")"
[ "$fail" = 0 ] && echo "all checks pass"; exit "$fail"
