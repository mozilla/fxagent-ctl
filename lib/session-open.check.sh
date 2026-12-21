#!/usr/bin/env bash
# Offline check for the fake claude (lib/testdata/fake-claude-stream.sh) that the open-process checks run against.
#   bash lib/session-open.check.sh
source "$(dirname "$0")/session-check-head.sh"
fake="$(cd "$(dirname "$0")" && pwd)/testdata/fake-claude-stream.sh"
# The feeder and the fake end with the check; the head's trap still removes $tmp.
trap 'pkill -f "tail .*-f $tmp/" 2>/dev/null; [ -z "${fake_pid:-}" ] || kill "$fake_pid" 2>/dev/null; rm -rf "$tmp"' EXIT
fake_pid=""
fake_start() { # fake_start <dir>: the fake reads <dir>/.fxa-in.jsonl and appends to <dir>/.fxa-auto-claude.jsonl
  : > "$1/.fxa-in.jsonl"
  # The process name starts with "claude -p", as the real one does; $$ is the fake's own pid.
  ( tail -n +1 -f "$1/.fxa-in.jsonl" | bash -c 'echo $$ > "$1"; exec -a "claude -p" bash "$2"' _ "$1/.pid" "$fake" >> "$1/.fxa-auto-claude.jsonl" ) &
  local i; for i in $(seq 50); do [ -s "$1/.pid" ] && break; sleep 0.1; done
  fake_pid="$(cat "$1/.pid")"
}
wait_results() { # wait_results <dir> <n>: up to 10 s for n result lines
  local i; for i in $(seq 100); do
    [ "$(grep -c '"type":"result"' "$1/.fxa-auto-claude.jsonl" 2>/dev/null || true)" -ge "$2" ] && return 0; sleep 0.1
  done
}

d="$tmp/ws"; mkdir -p "$d"; fake_start "$d"
jq -cn '{type:"user",uuid:"u1",message:{role:"user",content:"hi"}}' >> "$d/.fxa-in.jsonl"; wait_results "$d" 1
check "the fake answers a user line with init, echo and result" "init|true|echo: hi|u1" \
  "$(jq -rs '[.[0].subtype, .[1].isReplay, .[2].result, .[2].user_message_uuids[0]] | map(tostring) | join("|")' "$d/.fxa-auto-claude.jsonl")"
check "the fake runs as claude -p" "1" "$(ps -o command= -p "$fake_pid" | grep -c '^claude -p')"
jq -cn '{type:"user",uuid:"u2",message:{role:"user",content:"SLOW x"}}' >> "$d/.fxa-in.jsonl"; sleep 0.5
jq -cn '{type:"control_request",request_id:"r1",request:{subtype:"interrupt"}}' >> "$d/.fxa-in.jsonl"; wait_results "$d" 2
check "an interrupt ends the slow turn with an error result, and the fake stays up" "error_during_execution|up" \
  "$(grep '"type":"result"' "$d/.fxa-auto-claude.jsonl" | tail -1 | jq -r .subtype)|$(kill -0 "$fake_pid" 2>/dev/null && echo up || echo down)"
echo 'not json' >> "$d/.fxa-in.jsonl"; sleep 1
check "a bad line ends the fake" "down" "$(kill -0 "$fake_pid" 2>/dev/null && echo up || echo down)"
exit "$fail"
