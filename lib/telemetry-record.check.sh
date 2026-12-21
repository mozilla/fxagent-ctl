#!/usr/bin/env bash
# Offline check that telemetry_record writes no row when no transcript exists.
#   bash lib/telemetry-record.check.sh
set -u
fail=0
check() { # check <name> <want> <got>
  if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"
  else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi
}

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
source "$(dirname "$0")/telemetry.sh"
pipeline_require() { :; }
worktree_branch_for() { printf '%s\n' "$1" | tr '[:upper:]' '[:lower:]'; }
_telemetry_worktree_for_key() { return 1; }         # no slot holds the branch
agent_ssh_exec() { return 1; }                       # the runner is gone
pipeline_launch_log() { printf '%s/%s.launch.log\n' "$tmp" "$1"; }
telemetry_costs() { :; }
PIPE_RUNS_FILE="$tmp/agent-runs.jsonl" PIPE_COSTS_FILE="$tmp/agent-costs.json" FXA_WORKTREE_BASE=main PIPE_STATE_DIR="$tmp/state"
echo "Run kind: fix" > "$(pipeline_launch_log FXA-1)"

telemetry_record FXA-1 >/dev/null 2>&1
check "no transcript returns 1" "1" "$?"
check "no transcript writes no row" "0" "$(cat "$PIPE_RUNS_FILE" 2>/dev/null | wc -l | tr -d ' ')"
check "and keeps no archive" "0" "$(ls "$tmp/state/transcripts" 2>/dev/null | wc -l | tr -d ' ')"

# A slot transcript still records exactly one priced row.
mkdir -p "$tmp/slot"
echo '{"type":"assistant","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":1000000,"output_tokens":0}}}' \
  > "$tmp/slot/.fxa-auto-session.jsonl"
_telemetry_worktree_for_key() { echo "$tmp/slot"; }
telemetry_record FXA-1 >/dev/null 2>&1
check "transcript writes one row" "1" "$(wc -l < "$PIPE_RUNS_FILE" | tr -d ' ')"
check "transcript row is priced" "5" "$(jq -r '.cost_usd' "$PIPE_RUNS_FILE")"
a="$(ls "$tmp/state/transcripts" 2>/dev/null | grep -E '^FXA-1-[0-9]{8}T[0-9]{6}Z\.claude\.tgz$' | head -1)"
check "the recorded run's transcript is archived as KEY-<UTC time>.claude.tgz" "m1" \
  "$([ -n "$a" ] && tar -xzOf "$tmp/state/transcripts/$a" .fxa-auto-session.jsonl | jq -r .message.id)"

# A relaunch reads the same transcript under a new launch time: no second row.
echo "Launched at: 1790000999" > "$(pipeline_launch_log FXA-1)"
telemetry_record FXA-1 >/dev/null 2>&1
check "the same run relaunched writes no second row" "1" "$(wc -l < "$PIPE_RUNS_FILE" | tr -d ' ')"
check "and keeps no second archive" "1" "$(ls "$tmp/state/transcripts" | grep -c '^FXA-1-')"
touch -t 202001010000 "$tmp/state/transcripts/FXA-0-20200101T000000Z.claude.tgz"

# 1-hour cache writes cost 2x input, model by model: 1M 1-hour tokens on opus-5-5 (input $4) are $8.
mkdir -p "$tmp/slot2"
echo '{"type":"assistant","message":{"id":"m2","model":"claude-opus-5-5","usage":{"input_tokens":0,"output_tokens":1,"cache_creation_input_tokens":1000000,"cache_creation":{"ephemeral_1h_input_tokens":1000000}}}}' > "$tmp/slot2/.fxa-auto-session.jsonl"
_telemetry_worktree_for_key() { echo "$tmp/slot2"; }; echo "Run kind: fix" > "$(pipeline_launch_log FXA-2)"
telemetry_record FXA-2 >/dev/null 2>&1
check "an archive older than 30 days is pruned when the next run is kept" "no|1" \
  "$([ -e "$tmp/state/transcripts/FXA-0-20200101T000000Z.claude.tgz" ] && echo yes || echo no)|$(ls "$tmp/state/transcripts" | grep -c '^FXA-2-')"
check "a session transcript's 1-hour cache writes are priced at 2x input" "8" "$(jq -r 'select(.issue == "FXA-2") | .cost_usd' "$PIPE_RUNS_FILE")"
# A 1-hour count above the write count (a bad transcript) is clamped to it: 1M writes, 2M "1-hour", still $8.
mkdir -p "$tmp/slot3"
echo '{"type":"assistant","message":{"id":"m3","model":"claude-opus-5-5","usage":{"input_tokens":0,"output_tokens":1,"cache_creation_input_tokens":1000000,"cache_creation":{"ephemeral_1h_input_tokens":2000000}}}}' > "$tmp/slot3/.fxa-auto-session.jsonl"
_telemetry_worktree_for_key() { echo "$tmp/slot3"; }; echo "Run kind: fix" > "$(pipeline_launch_log FXA-3)"
telemetry_record FXA-3 >/dev/null 2>&1
check "a 1-hour count above the write count is clamped to it" "8" "$(jq -r 'select(.issue == "FXA-3") | .cost_usd' "$PIPE_RUNS_FILE")"
# The single-rate path (a stream with no result event, so no per-model map) clamps the same way: still $8.
mkdir -p "$tmp/slot4"
echo '{"type":"assistant","message":{"id":"m4","model":"claude-opus-5-5","usage":{"input_tokens":0,"output_tokens":1,"cache_creation_input_tokens":1000000,"cache_creation":{"ephemeral_1h_input_tokens":2000000}}}}' > "$tmp/slot4/.fxa-auto-claude.jsonl"
_telemetry_worktree_for_key() { echo "$tmp/slot4"; }; echo "Run kind: fix" > "$(pipeline_launch_log FXA-4)"
telemetry_record FXA-4 >/dev/null 2>&1
check "the single-rate path clamps the 1-hour count too" "8" "$(jq -r 'select(.issue == "FXA-4") | .cost_usd' "$PIPE_RUNS_FILE")"
# The stream's result event: the 1-hour count comes from the assistant messages, per model.
printf '%s\n' '{"type":"assistant","message":{"id":"x1","model":"claude-opus-5-5","usage":{"input_tokens":0,"cache_creation":{"ephemeral_1h_input_tokens":700}}}}' \
  '{"type":"assistant","message":{"id":"x1","model":"claude-opus-5-5","usage":{"input_tokens":0,"cache_creation":{"ephemeral_1h_input_tokens":700}}}}' \
  '{"type":"result","num_turns":1,"modelUsage":{"claude-opus-5-5":{"inputTokens":0,"outputTokens":1,"cacheCreationInputTokens":900,"cacheReadInputTokens":0,"costUSD":1}}}' > "$tmp/stream.jsonl"
check "a result event keeps each model's 1-hour cache writes, once per message" "700|700|result" "$(jq -s "$_TELEMETRY_LOCAL" "$tmp/stream.jsonl" | jq -r '"\(.models["claude-opus-5-5"].cache_write_1h)|\(.cache_write_1h)|\(.source)"')"
check "prices: sonnet-5-5 cache reads are half of sonnet-5, haiku-5-5 has a row" "0.10|0.20|0.10 0.50 0.125 0.01" \
  "$(_telemetry_price_for claude-sonnet-5-5 | awk '{print $4}')|$(_telemetry_price_for claude-sonnet-5 | awk '{print $4}')|$(_telemetry_price_for claude-haiku-5-5 | tr -s ' ')"
check "prices: the 5.6 models do not take the 5.0 rates" "4.00 20.00 5.00 0.20|2.00 10.00 2.50 0.10" "$(_telemetry_price_for claude-opus-5-6)|$(_telemetry_price_for claude-sonnet-5-6)"
# A new ticket on a slot whose last run left its transcripts: after the reset, a run that
# fetched no transcript of its own records nothing, not the last ticket's tokens.
slot_write() { cat > "$1"; }
_telemetry_worktree_for_key() { echo "$tmp/slot"; }; echo "Run kind: fix" > "$(pipeline_launch_log FXA-5)"
echo '{"type":"assistant","message":{"id":"m5","model":"claude-opus-5-5","usage":{"input_tokens":1,"output_tokens":1}}}' > "$tmp/slot/.fxa-auto-claude.jsonl"
telemetry_slot_reset "$tmp/slot"
telemetry_record FXA-5 >/dev/null 2>&1
check "a slot reset leaves no transcript for the next ticket to record" "0" "$(jq -s 'map(select(.issue == "FXA-5")) | length' "$PIPE_RUNS_FILE")"
exit "$fail"
