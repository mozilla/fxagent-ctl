#!/usr/bin/env bash
# Offline checks for the open claude process (proc open), run against a fake claude (lib/testdata/fake-claude-stream.sh).
#   bash lib/session-open.check.sh
source "$(dirname "$0")/session-check-head.sh"
fake="$(cd "$(dirname "$0")" && pwd)/testdata/fake-claude-stream.sh"
# This trap replaces the head's: it ends the feeder and the fake, and removes $tmp itself.
trap 'pkill -f "tail .*-f $tmp/" 2>/dev/null; fake_kill; rm -rf "$tmp"' EXIT
fake_pid=""
# Every runner shell inherits this: a pkill that does not name this check's own dir signals nothing (a real claude may run here).
eval "pkill() { case \"\$*\" in *'$tmp/'*) command pkill \"\$@\" ;; *) echo \"\$*\" >> '$tmp/pkill-blocked' ;; esac; }"; export -f pkill
# Signal the fake only while the pid still runs the fake's own script: an old pid may have been reused, and a real claude -p may run here.
fake_kill() { case "$(ps -o command= -p "${fake_pid:-0}" 2>/dev/null)" in "claude -p $fake"*) kill "$fake_pid" 2>/dev/null ;; esac; }
fake_start() { # fake_start <dir>: the fake reads <dir>/.fxa-in.jsonl and appends to <dir>/.fxa-auto-claude.jsonl
  : > "$1/.fxa-in.jsonl"
  # The process name starts with "claude -p", as the real one does; $$ is the fake's own pid.
  ( tail -n +1 -f "$1/.fxa-in.jsonl" | bash -c 'echo $$ > "$1"; exec -a "claude -p" bash "$2"' _ "$1/.pid" "$fake" >> "$1/.fxa-auto-claude.jsonl" ) 2>/dev/null & # the subshell reports each process the test kills
  local i; for i in $(seq 50); do [ -s "$1/.pid" ] && break; sleep 0.1; done
  fake_pid="$(cat "$1/.pid")"
}
wait_results() { # wait_results <dir> <n>: up to 10 s for n result lines
  local i; for i in $(seq 100); do
    local n; n="$(grep -c '"type":"result"' "$1/.fxa-auto-claude.jsonl" 2>/dev/null || true)"; [ "${n:-0}" -ge "$2" ] && return 0; sleep 0.1
  done
}

# A process that only looks like claude -p is not the fake: fake_kill leaves it alone.
bash -c 'exec -a "claude -p" sleep 30' & fake_pid=$!; sleep 0.3; fake_kill; sleep 0.2
check "fake_kill signals only the fake's own script" "up" "$(kill -0 "$fake_pid" 2>/dev/null && echo up || echo down)"
kill "$fake_pid" 2>/dev/null; wait "$fake_pid" 2>/dev/null; fake_pid=""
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
# The launch script for an open process.
export FXA_AGENT_RUNTIME=claude _MCP_LAUNCH_SNIPPET="" _MCP_CLAUDE_FLAGS="" _CLAUDE_TOOLS_FLAG=""
unset _FXA_RUNTIME_LOADED; source "$(dirname "$0")/runtime-claude.sh"
slot_write() { cat > "$tmp/slot/$(basename "$1")"; }
mkdir -p "$tmp/slot"
FXA_SESSION_MODE=1 FXA_SESSION_OPEN=1 runtime_write_prompt 'say "hi" $(touch pwned)' "$tmp/slot"
L="$tmp/slot/.fxa-auto-launch.sh"
check "the boot prompt is one JSON line with the uuid boot" 'boot|say "hi" $(touch pwned)|1' \
  "$(jq -r '[.uuid, .message.content] | join("|")' "$tmp/slot/.fxa-in.jsonl")|$(wc -l < "$tmp/slot/.fxa-in.jsonl" | tr -d ' ')"
bu="$(_session_uuid)"; FXA_SESSION_MODE=1 FXA_SESSION_OPEN=1 FXA_SESSION_BOOT_UUID="$bu" runtime_write_prompt x "$tmp/slot"
check "the boot line takes the uuid the host made" "$bu" "$(jq -r .uuid "$tmp/slot/.fxa-in.jsonl")"
FXA_SESSION_MODE=1 FXA_SESSION_OPEN=1 runtime_write_prompt 'say "hi" $(touch pwned)' "$tmp/slot"
check "the launch reads the input file in stream mode with the key helper" "1|1|1|1" \
  "$(grep -c -- '--input-format stream-json' "$L")|$(grep -c -- '--replay-user-messages' "$L")|$(grep -c 'tail -n .* -f /workspace/.fxa-in.jsonl' "$L")|$(grep -c 'apiKeyHelper' "$L")"
check "the launch has no prompt argument and unsets the key" "0|1" \
  "$(grep -c 'cat /workspace/.fxa-auto-prompt.txt' "$L")|$(grep -c 'unset ANTHROPIC_API_KEY' "$L")"
check "the prompt file is still written in open mode" "yes" "$([ -s "$tmp/slot/.fxa-auto-prompt.txt" ] && echo yes)"
check "the run files go to a runner and a plain run removes a stale input file" "1|1" \
  "$(grep -c 'for f in .*\.fxa-in\.jsonl' "$(dirname "$0")/agent.sh")|$(grep -c 'rm -f .*\.fxa-in\.jsonl' "$(dirname "$0")/agent.sh")"
echo '{}' > "$tmp/pk.json"; session_set pk proc open; o1="$(_session_open pk && echo yes || echo no)"; session_set pk proc ""
check "a cleared proc field is not open" "yes|no" "$o1|$(_session_open pk && echo yes || echo no)"
# The controller loads no runtime for a steer: _session_open must, or runtime_send is not found.
o3="$( eval "$(sed -n '/^runtime_load() {/,/^}/p' "$(dirname "$0")/agent.sh")"; AGENT_LIB_DIR="$(dirname "$0")"
  unset -f runtime_send runtime_interrupt; unset _FXA_RUNTIME_LOADED; unset FXA_AGENT_RUNTIME PIPE_AGENT_RUNTIME
  session_set pk proc open; _session_open pk && r=yes || r=no
  echo "$r|$(declare -F runtime_send runtime_interrupt | wc -l | tr -d ' ')|${_FXA_RUNTIME_LOADED:-}" 2>&1 )"
check "_session_open loads the Claude runtime for an open session" "yes|2|claude" "$o3"
o4="$( eval "$(sed -n '/^runtime_load() {/,/^}/p' "$(dirname "$0")/agent.sh")"; AGENT_LIB_DIR="$(dirname "$0")"
  unset -f runtime_send runtime_interrupt; unset _FXA_RUNTIME_LOADED; session_set pk proc ""
  _session_open pk && r=yes || r=no; echo "$r|$(declare -F runtime_send | wc -l | tr -d ' ')" )"
check "_session_open loads nothing for a session that is not open" "no|0" "$o4"
check "the boot clears proc when the flag is off or the runtime is codex" "1" "$(grep -c 'else export FXA_SESSION_OPEN="" FXA_SESSION_BOOT_UUID=""; session_set "$key" proc ""; fi' "$(dirname "$0")/../fxa-sandbox-ctl")"
check "the launch keeps the partial-message flag" "1" "$(grep -c -- '--include-partial-messages' "$L")"
check "the launch asks for thinking summaries" "1" "$(grep -c -- '--thinking-display summarized' "$L")"
check "without the flag, the launch is today's" "1|0" \
  "$(FXA_SESSION_MODE=1 runtime_write_prompt x "$tmp/slot"; grep -c 'cat /workspace/.fxa-auto-prompt.txt' "$L")|$(grep -c 'input-format' "$L")"

# The open split empties the stream file at each result; a partial line after it stays.
s="$tmp/split-open0"; mkdir -p "$s"
printf '%s\n' '{"type":"stream_event","n":1}' '{"duration_api_ms":9233,"stop_reason":"end_turn","subtype":"success","result":"x","type":"result","user_message_uuids":["boot"]}' '{"type":"stream_event","n":2}' \
  | bash -c "${_SESSION_OPEN_SPLIT//\/workspace/$s}" > /dev/null
check "a result empties the stream file" '{"type":"stream_event","n":2}|1' \
  "$(cat "$s/.fxa-auto-stream.jsonl")|$(grep -c '"type":"result"' "$s/.fxa-auto-claude.jsonl")"
# A quoted result key inside a JSON string is not a result.
s="$tmp/split-open1"; mkdir -p "$s"
printf '%s\n' '{"type":"stream_event","n":1}' '{"type":"assistant","text":"{\"type\":\"result\"}"}' '{"type":"stream_event","n":2}' \
  | bash -c "${_SESSION_OPEN_SPLIT//\/workspace/$s}" > /dev/null
check "an escaped result key in an assistant line keeps the stream file" "2" "$(grep -c stream_event "$s/.fxa-auto-stream.jsonl")"
# The legacy split keeps every stream line, and sends the rest to the transcript.
s="$tmp/split-legacy"; mkdir -p "$s"
printf '%s\n' '{"type":"stream_event","n":1}' '{"type":"result","subtype":"success"}' '{"type":"stream_event","n":2}' \
  | bash -c "${_SESSION_CLAUDE_SPLIT//\/workspace/$s}" > /dev/null
check "the legacy split keeps stream lines in the stream file" '2|1' \
  "$(grep -c stream_event "$s/.fxa-auto-stream.jsonl")|$(grep -c '"type":"result"' "$s/.fxa-auto-claude.jsonl")"
# The open process never exits: each line, of any length, must reach its file while the pipe stays open.
s="$tmp/split-open"; mkdir -p "$s"; : > "$s/.fxa-auto-claude.jsonl"; : > "$s/.fxa-auto-stream.jsonl"; big="$(head -c 300000 /dev/zero | tr '\0' x)"
printf '{"type":"assistant","x":"%s"}\n{"type":"result"}\n' "$big" > "$s/want"
{ printf '{"type":"assistant","x":"%s"}\n{"type":"stream_event","x":"%s"}\n' "$big" "$big"; printf '%s\n' '{"type":"result"}' '{"type":"stream_event","n":3}'; sleep 3; } \
  | bash -c "${_SESSION_OPEN_SPLIT//\/workspace/$s}" > /dev/null &
hp=$!; sleep 2
check "the open split writes each line at once while the pipe stays open" "2|$(wc -c < "$s/want" | tr -d ' ')" \
  "$(grep -c '' "$s/.fxa-auto-claude.jsonl")|$(wc -c < "$s/.fxa-auto-claude.jsonl" | tr -d ' ')"
check "the open split keeps long lines whole" "same|"'{"type":"stream_event","n":3}' \
  "$(cmp -s "$s/want" "$s/.fxa-auto-claude.jsonl" && echo same)|$(cat "$s/.fxa-auto-stream.jsonl")"
wait "$hp" 2>/dev/null

# Run the open launch against the fake: first start, then a restart with a session id.
r="$tmp/run"; mkdir -p "$r/home"
FXA_SESSION_MODE=1 FXA_SESSION_OPEN=1 runtime_write_prompt 'first' "$tmp/slot"
cp "$tmp/slot/.fxa-in.jsonl" "$r/.fxa-in.jsonl"
printf 'export ANTHROPIC_API_KEY=key-for-check\n' > "$r/.fxa-auto-token"
sed -e '/agent-env.sh/d' -e "s#| claude -p#| bash $fake -p#" -e "s#/home/agent#$r/home#g" -e "s#/workspace#$r#g" "$L" > "$r/launch.sh"
FAKE_KEY_PROBE="$r/probe" bash "$r/launch.sh" > "$r/launch.out" 2>&1 &
lp=$!
wait_results "$r" 1
check "the first launch answers the boot line" "boot" "$(jq -rs '[.[] | select(.type == "result")][0].user_message_uuids[0]' "$r/.fxa-auto-claude.jsonl")"
check "the key moves to a private file and the token file goes" "key-for-check|-rw-------|no" \
  "$(cat "$r/home/.fxa-key")|$(ls -l "$r/home/.fxa-key" | cut -c1-10)|$([ -e "$r/.fxa-auto-token" ] && echo yes || echo no)"
check "the claude process has no key in its environment" "unset" "$(cat "$r/probe")"
check "the stream file is empty after the result" "0" "$(wc -c < "$r/.fxa-auto-stream.jsonl" | tr -d ' ')"
pkill -f "tail .*-f $r/" 2>/dev/null; wait "$lp"
bash "$r/launch.sh" fake-sid-0001 > "$r/launch2.out" 2>&1 &
lp=$!
sleep 1; jq -cn '{type:"user",uuid:"u9",message:{role:"user",content:"later"}}' >> "$r/.fxa-in.jsonl"
wait_results "$r" 2
check "a restart with a session id answers only the new line" "boot|u9|2" \
  "$(jq -rs '[.[] | select(.type == "result")] | map(.user_message_uuids[0]) | join("|")' "$r/.fxa-auto-claude.jsonl")|$(grep -c '"type":"result"' "$r/.fxa-auto-claude.jsonl")"
pkill -f "tail .*-f $r/" 2>/dev/null; wait "$lp"

# A paused session resumes: a boot line with the old uuid "boot" is skipped, a fresh uuid is answered.
resume_boot() { # resume_boot <dir> [uuid]: boot line (uuid or boot) on a --resume launch of the real launch text
  local x="$1"; mkdir -p "$x/home"
  FXA_SESSION_MODE=1 FXA_SESSION_OPEN=1 FXA_SESSION_BOOT_UUID="${2:-}" runtime_write_prompt 'again' "$tmp/slot"
  cp "$tmp/slot/.fxa-in.jsonl" "$x/.fxa-in.jsonl"; printf 'export ANTHROPIC_API_KEY=k\n' > "$x/.fxa-auto-token"
  sed -e '/agent-env.sh/d' -e "s#| claude -p#| bash $fake -p#" -e "s#/home/agent#$x/home#g" -e "s#/workspace#$x#g" "$L" > "$x/launch.sh"
  bash "$x/launch.sh" fake-sid-0001 1 > "$x/launch.out" 2>&1 &
  lp=$!
}
rb="$tmp/resume-new"; bu="$(_session_uuid)"; resume_boot "$rb" "$bu"; wait_results "$rb" 1
check "a resumed launch answers a boot line with a fresh uuid" "$bu|1"   "$(jq -rs '[.[] | select(.type == "result")][0].user_message_uuids[0]' "$rb/.fxa-auto-claude.jsonl")|$(grep -c '"type":"result"' "$rb/.fxa-auto-claude.jsonl")"
pkill -f "tail .*-f $rb/" 2>/dev/null; wait "$lp"
rb="$tmp/resume-old"; resume_boot "$rb"; sleep 2
check "a resumed launch skips a boot line with the uuid boot" "0|1" \
  "$(grep -c '"type":"result"' "$rb/.fxa-auto-claude.jsonl")|$(grep -c '"command_lifecycle"' "$rb/.fxa-auto-claude.jsonl")"
pkill -f "tail .*-f $rb/" 2>/dev/null; wait "$lp"
# The boot code in fxa-sandbox-ctl, run as it is: the record and the first input line name the same uuid.
eval "boot_open() { local key=\"\$1\" FXA_AGENT_RUNTIME=claude; $(sed -n '/^  if \[ "\${FXA_SESSION_OPEN:-}" = 1 \] && \[ "\$FXA_AGENT_RUNTIME" != codex \]; then$/,/proc ""; fi$/p' "$(dirname "$0")/../fxa-sandbox-ctl")
}"
echo '{}' > "$tmp/pb.json"; FXA_SESSION_OPEN=1; boot_open pb
FXA_SESSION_MODE=1 runtime_write_prompt x "$tmp/slot"
check "the record's turn_uuid is the uuid in the first input line" "yes|$(session_get pb turn_uuid)" \
  "$([[ "$(session_get pb turn_uuid)" =~ $_SESSION_UUID_RE ]] && echo yes)|$(head -1 "$tmp/slot/.fxa-in.jsonl" | jq -r .uuid)"
FXA_SESSION_OPEN=0; boot_open pb
check "a boot without the open flag clears the boot uuid" "|" "${FXA_SESSION_OPEN}|${FXA_SESSION_BOOT_UUID}"
unset FXA_SESSION_OPEN FXA_SESSION_BOOT_UUID

# runtime_send: one runner call appends one JSON line with the caller's uuid.
w="$tmp/send"; mkdir -p "$w"; fake_start "$w"; d="$w"
_session_sh_in() { bash -c "${4//\/workspace/$d}"; }
printf 'it'"'"'s "q" \\ back\nline2 $(touch '"$d"'/pwned)\n' > "$tmp/m"
u1="$(_session_uuid)"; out="$(runtime_send agent-open1 "$tmp/m" "$u1")"; wait_results "$d" 1
check "send appends one valid line with the text word for word" "$(cat "$tmp/m")|no" \
  "$(tail -1 "$d/.fxa-in.jsonl" | jq -r .message.content)|$([ -e "$d/pwned" ] && echo yes || echo no)"
check "send prints nothing, sends the caller's uuid, and writes the ledger" "|$u1|1" \
  "$out|$(tail -1 "$d/.fxa-in.jsonl" | jq -r .uuid)|$(grep -c "\"$u1\"" "$SESSION_DIR/agent-open1.ledger.jsonl")"
n="$(wc -l < "$d/.fxa-in.jsonl" | tr -d ' ')"
check "a uuid that is not a uuid: send fails and appends nothing" "1|$n|1" \
  "$(runtime_send agent-open1 "$tmp/m" 'x";touch pwned;"' >/dev/null; echo $?)|$(wc -l < "$d/.fxa-in.jsonl" | tr -d ' ')|$(grep -c . "$SESSION_DIR/agent-open1.ledger.jsonl")"
head -c 200000 /dev/zero | tr '\0' x > "$tmp/big"; runtime_send agent-open1 "$tmp/big" "$(_session_uuid)" >/dev/null; wait_results "$d" 2
check "a 200 KB message is one line and gets a result" "2" "$(grep -c '"type":"result"' "$d/.fxa-auto-claude.jsonl")"
_session_sh_in() { return 255; }
check "a runner that cannot be reached: send fails and the ledger is unchanged" "1|2" \
  "$(runtime_send agent-open1 "$tmp/m" "$u1" >/dev/null; echo $?)|$(grep -c . "$SESSION_DIR/agent-open1.ledger.jsonl")"
_session_sh_in() { return 0; }
check "a runner that prints nothing: send fails and the ledger is unchanged" "1|2" \
  "$(runtime_send agent-open1 "$tmp/m" "$u1" >/dev/null; echo $?)|$(grep -c . "$SESSION_DIR/agent-open1.ledger.jsonl")"
check "a missing message file: send fails, no ledger line" "1|2" \
  "$(runtime_send agent-open1 "$tmp/nope" "$u1" >/dev/null 2>&1; echo $?)|$(grep -c . "$SESSION_DIR/agent-open1.ledger.jsonl")"
# The runner script with no fake behind the input file.
c="$tmp/plain"; mkdir -p "$c"; d="$c"; : > "$c/.fxa-in.jsonl"
_session_sh_in() { bash -c "${4//\/workspace/$c}"; }
check "send prints nothing and returns 0" "|0" "$(runtime_send agent-open1 "$tmp/m" "$u1"; echo "|$?")"
_session_sh_in() { head -c 50 | bash -c "${4//\/workspace/$c}"; }
check "a cut transfer appends nothing, fails, and leaves no temp file or lock" "1|1|0|0" \
  "$(runtime_send agent-open1 "$tmp/m" "$u1" >/dev/null; echo $?)|$(grep -c . "$c/.fxa-in.jsonl")|$(ls -A "$c" | grep -c 'tmp$\|lock')|$(grep -c . "$SESSION_DIR/agent-open1.ledger.jsonl" | awk '{print $1-3}')"
_session_sh_in() { bash -c "${4//\/workspace/$c}"; }
head -c 100000 /dev/zero | tr '\0' y > "$tmp/k100"
ps=""; for i in 1 2 3 4 5 6 7 8 9 10; do runtime_send agent-open1 "$tmp/k100" "$(_session_uuid)" > /dev/null & ps="$ps $!"; done; wait $ps
check "ten parallel sends of 100 KB leave only whole lines and ten ledger lines" "11|11|0" \
  "$(grep -c . "$c/.fxa-in.jsonl")|$(jq -c . "$c/.fxa-in.jsonl" | wc -l | tr -d ' ')|$(ls -A "$c" | grep -c 'tmp$\|lock')"
check "the ledger has ten more lines" "13" "$(grep -c . "$SESSION_DIR/agent-open1.ledger.jsonl")"
mkdir "$c/.fxa-in.lock"; before="$(grep -c . "$c/.fxa-in.jsonl")"; lg="$(grep -c . "$SESSION_DIR/agent-open1.ledger.jsonl")"
check "a fresh lock is not taken: send fails, nothing appended, no ledger line, the lock stays" "1|$before|$lg|yes" \
  "$(FXA_IN_LOCK_TRIES=2 runtime_send agent-open1 "$tmp/m" "$u1" >/dev/null; echo $?)|$(grep -c . "$c/.fxa-in.jsonl")|$(grep -c . "$SESSION_DIR/agent-open1.ledger.jsonl")|$([ -d "$c/.fxa-in.lock" ] && echo yes)"
_session_sh_in() { printf '%s' "$4" > "$tmp/runner.sh"; cat >/dev/null; return 1; }
runtime_send agent-open1 "$tmp/m" "$u1" >/dev/null || true
printf 'x\n' | FXA_IN_LOCK_TRIES=1000 bash -c "$(sed "s#/workspace#$c#g" "$tmp/runner.sh")" & sp=$!
sleep 0.6; kill -TERM $sp; wait $sp 2>/dev/null
check "a send killed while it waits for the lock leaves no temp file" "0|yes" \
  "$(ls -A "$c" | grep -c 'tmp$')|$([ -d "$c/.fxa-in.lock" ] && echo yes)"
touch -t 202001010000 "$c/.fxa-in.lock"
_session_sh_in() { bash -c "${4//\/workspace/$c}"; }
check "an old lock is taken over, the line is appended and the lock is gone" "0|$((before + 1))|$((before + 1))|0" \
  "$(FXA_IN_LOCK_TRIES=2 runtime_send agent-open1 "$tmp/m" "$u1" >/dev/null; echo $?)|$(grep -c . "$c/.fxa-in.jsonl")|$(jq -c . "$c/.fxa-in.jsonl" | wc -l | tr -d ' ')|$(ls -A "$c" | grep -c 'tmp$\|lock')"

# A turn and a mid-turn steer through the open process.
T="$tmp" # the stubs cannot use $tmp: _session_turn has its own
fake_kill; pkill -f "tail .*-f $tmp/send/" 2>/dev/null
d="$tmp/turn"; mkdir -p "$d"; fake_start "$d"
printf '{"key":"agent-open1","state":"active","runtime":"claude","proc":"open","turns":"1","claude_session_id":"fake-sid-0001"}\n' > "$SESSION_DIR/agent-open1.json"
rm -f "$SESSION_DIR/agent-open1.ledger.jsonl"
vm_exec() { echo vm >> "$T/vm"; cat > /dev/null; }
_session_pr_parts() { return 1; }
circleci_digests() { return 0; }
_claude_auth_line() { echo called > "$T/auth"; }
_session_sh_in() { bash -c "${4//\/workspace/$d}"; }
_session_sh() { bash -c "${2//\/workspace/$d}"; }
_session_turn agent-open1 "do it"; wait_results "$d" 1
check "an open turn appends a line, opens the turn, and starts no new process" "do it|1|2|no" \
  "$(tail -1 "$d/.fxa-in.jsonl" | jq -r .message.content)|$(session_get agent-open1 turn_open)|$(session_get agent-open1 turns)|$([ -e "$T/auth" ] && echo yes || echo no)"
check "the turn's uuid is on the record and in the ledger" "1" "$(grep -c "$(session_get agent-open1 turn_uuid)" "$SESSION_DIR/agent-open1.ledger.jsonl")"
check "turn_running reads the turn's own result as idle" "1" "$(_session_turn_running agent-open1; echo $?)"
printf 'SLOW go\n' > "$tmp/s"; _session_turn agent-open1 "$(cat "$tmp/s")"
check "while the slow turn runs, turn_running says running" "0" "$(_session_turn_running agent-open1; echo $?)"
printf 'also this\n' > "$tmp/m2"; out="$(cmd_steer agent-open1 --message-file "$tmp/m2" --from-name Bo)"
check "a mid-turn steer is appended now, lowers the role, and keeps the bot's text" "also this|0|Bo|agent-open1 queued (shown mid-turn)|0" \
  "$(tail -1 "$d/.fxa-in.jsonl" | jq -r .message.content)|$(session_get agent-open1 turn_admin)|$(session_get agent-open1 turn_asker)|$out|$(ls "$SESSION_DIR"/agent-open1.steer-* 2>/dev/null | wc -l | tr -d ' ')"
session_set agent-open1 turn_open 0; _session_turn agent-open1 "notes please" quiet
check "a quiet turn opens no turn and marks its uuid" "0|running|1" \
  "$(session_get agent-open1 turn_open)|$(session_get agent-open1 handoff)|$([ -n "$(session_get agent-open1 quiet_uuid)" ] && echo 1)"
_session_sh() { echo sh >> "$tmp/shcalls"; return 1; }
check "an open handoff makes no runner call and stays busy" "0|no" "$(_session_handoff_busy agent-open1; echo $?)|$([ -e "$tmp/shcalls" ] && echo yes || echo no)"
_session_sh() { return 255; }
check "a runner that cannot be reached reads as running" "0" "$(_session_turn_running agent-open1; echo $?)"
_session_sh() { bash -c "${2//\/workspace/$d}"; }
# turn_running names the turn's own uuid, not a count.
rm -f "$d/.fxa-auto-claude.jsonl"; session_set agent-open1 turn_uuid "" handoff "" quiet_uuid "" turn_open 1
check "no turn_uuid and no result: the boot turn reads as running" "0" "$(_session_turn_running agent-open1; echo $?)"
session_set agent-open1 turn_uuid aaaa-1111
echo '{"type":"result","user_message_uuids":[]}' >> "$d/.fxa-auto-claude.jsonl"
check "a background result with no uuid does not end the turn" "0" "$(_session_turn_running agent-open1; echo $?)"
echo '{"type":"result","user_message_uuids":["aaaa-1111"]}' >> "$d/.fxa-auto-claude.jsonl"
check "a result that names the turn's uuid ends it" "1" "$(_session_turn_running agent-open1; echo $?)"
session_set agent-open1 handoff running quiet_uuid bbbb-2222
check "a quiet turn is not ended by another turn's result" "0" "$(_session_turn_running agent-open1; echo $?)"
session_set agent-open1 turn_uuid 'x";touch pwned;"'  handoff ""
check "a bad uuid reads as running" "0" "$(_session_turn_running agent-open1; echo $?)"
# A closed turn has no result to wait for: a process that died during the wrap-up never writes one.
session_set agent-open1 turn_uuid cccc-3333 handoff "" turn_open 0; _session_sh() { echo sh >> "$T/f4"; return 255; }
check "a closed turn with no result reads idle and makes no runner call" "1|no" \
  "$(_session_turn_running agent-open1; echo $?)|$([ -e "$T/f4" ] && echo yes || echo no)"
session_set agent-open1 turn_open 1
check "an open turn with no result still reads running" "0|yes" "$(_session_turn_running agent-open1; echo $?)|$([ -e "$T/f4" ] && echo yes)"
_session_sh() { bash -c "${2//\/workspace/$d}"; }
# An open steer whose send fails goes to the queue, and the role is lowered.
session_set agent-open1 turn_open 1 turn_admin 1 turn_asker Ana handoff ""; rm -f "$SESSION_DIR/agent-open1.queue"
_session_sh_in() { return 255; }
out="$(cmd_steer agent-open1 --message-file "$tmp/m2" --from-name Bo)"
check "an open steer whose send fails is queued, with the role lowered" "agent-open1 queued|also this|0" \
  "$out|$(head -1 "$SESSION_DIR/agent-open1.queue")|$(session_get agent-open1 turn_admin)"
# A failed send changes no record field.
session_set agent-open1 turn_open 0 turns 7
_session_sh_in() { return 255; }
check "a turn whose send fails returns 1 and changes nothing" "1|0|7" \
  "$(_session_turn agent-open1 "lost" >/dev/null 2>&1; echo $?)|$(session_get agent-open1 turn_open)|$(session_get agent-open1 turns)"
# A side file goes by tar with no launch; a failed transfer sends nothing.
_session_sh_in() { bash -c "${4//\/workspace/$d}"; }
circleci_digests() { mkdir -p "$3"; echo x > "$3/t"; echo " [digest]"; }
n="$(wc -l < "$d/.fxa-in.jsonl" | tr -d ' ')"
vm_exec() { echo "$*" > "$T/vmargs"; cat > /dev/null; return 1; }
check "a failed side-file transfer returns 1 and sends no line" "1|$n|7" \
  "$(_session_turn agent-open1 "see https://circleci.com/x" >/dev/null 2>&1; echo $?)|$(wc -l < "$d/.fxa-in.jsonl" | tr -d ' ')|$(session_get agent-open1 turns)"
check "the side-file call only unpacks and starts nothing" "1|0" \
  "$(grep -c 'tar -xf -' "$T/vmargs")|$(grep -c 'nohup\|steer.sh' "$T/vmargs")"
# The uuid comes from openssl; a helper that prints nothing sends nothing.
check "the uuid helper prints a lower-case uuid" "yes" "$([[ "$(_session_uuid)" =~ $_SESSION_UUID_RE ]] && echo yes)"
circleci_digests() { return 0; }; vm_exec() { cat > /dev/null; }
eval "$(declare -f _session_uuid | sed '1s/^_session_uuid/_real_uuid/')"; _session_uuid() { :; }
n="$(wc -l < "$d/.fxa-in.jsonl" | tr -d ' ')"
check "an empty uuid fails the turn and appends nothing" "1|$n|7" \
  "$(_session_turn agent-open1 "no uuid" >/dev/null 2>&1; echo $?)|$(wc -l < "$d/.fxa-in.jsonl" | tr -d ' ')|$(session_get agent-open1 turns)"
eval "$(declare -f _real_uuid | sed '1s/^_real_uuid/_session_uuid/')"

# Each result is matched to the turn the host started.
fake_kill; pkill -f "tail .*-f $tmp/turn/" 2>/dev/null
d="$tmp/own"; mkdir -p "$d"; fake_start "$d"
export _ASKS_NO_JOB=1
vm_exec_as_agent() { printf '@@run 1\n'; cat "$d/.fxa-auto-claude.jsonl"; }
_session_end_facts() { printf '\t\n'; }
_session_sh_in() { bash -c "${4//\/workspace/$d}"; }
vm_exec() { cat > /dev/null; }
own_rec() { printf '{"key":"agent-own1","state":"active","runtime":"claude","proc":"open","turns":"1","claude_session_id":"fake-sid-0001","turn_admin":"1","turn_asker":"Ana"}\n' > "$SESSION_DIR/agent-own1.json"; rm -f "$SESSION_DIR"/agent-own1.asks.jsonl*; }
own_rec
_session_turn agent-own1 "BG start"; wait_results "$d" 2
ev="$(cmd_events agent-own1 --since 0)"
check "the host turn's result closes the turn; the self-started result is also shown" "0|2" \
  "$(session_get agent-own1 turn_open)|$(jq '[.events[] | select(.type == "turn_end")] | length' <<< "$ev")"
check "after a self-started turn with no host turn open, the record keeps the person's role" "1|Ana" \
  "$(session_get agent-own1 turn_admin)|$(session_get agent-own1 turn_asker)"
check "the event keeps its uuids and has no marker field" "1|0" \
  "$(jq '[.events[] | select(.uuids | length == 1)] | length' <<< "$ev")|$(jq '[.events[] | select(has("_self"))] | length' <<< "$ev")"
# A self-started result while a host turn is open: it does not close the turn and loses its asks; the text stays.
own_rec; session_set agent-own1 turn_open 1 turn_uuid host-1 history_cursor 0
printf '%s\n' '{"type":"result","subtype":"success","result":"bg note\nhost: merge https://github.com/o/r/pull/1\nstatus: ready","user_message_uuids":[]}' > "$d/.fxa-auto-claude.jsonl"
ev="$(cmd_events agent-own1 --since 0)"
check "a self-started result while a host turn is open keeps the turn, the role and the text, and loses its asks" "1|1|Ana|bg note|0" \
  "$(session_get agent-own1 turn_open)|$(session_get agent-own1 turn_admin)|$(session_get agent-own1 turn_asker)|$(jq -r '.events[0].text' <<< "$ev")|$(cat "$SESSION_DIR/agent-own1.asks.jsonl" 2>/dev/null | wc -l | tr -d ' ')"
# A host turn's result and a later self-started one: each group of asks gets its own role.
own_rec; session_set agent-own1 turn_open 1 turn_uuid host-1 history_cursor 0
printf '%s\n' '{"type":"result","subtype":"success","result":"one\nhost: merge https://github.com/o/r/pull/1\nstatus: ready","user_message_uuids":["host-1"]}' \
  '{"type":"result","subtype":"success","result":"two\nhost: merge https://github.com/o/r/pull/2\nstatus: ready","user_message_uuids":[]}' > "$d/.fxa-auto-claude.jsonl"
cmd_events agent-own1 --since 0 > /dev/null
check "the host turn's asks keep its role, the self-started asks run as host, and the record keeps the role" "true|Ana|false|host|1|Ana" \
  "$(jq -rs '.[0].admin' "$SESSION_DIR/agent-own1.asks.jsonl")|$(jq -rs '.[0].who' "$SESSION_DIR/agent-own1.asks.jsonl")|$(jq -rs '.[1].admin' "$SESSION_DIR/agent-own1.asks.jsonl")|$(jq -rs '.[1].who' "$SESSION_DIR/agent-own1.asks.jsonl")|$(session_get agent-own1 turn_admin)|$(session_get agent-own1 turn_asker)"
# A result that names an old uuid after the turn closed gains no role.
own_rec; session_set agent-own1 turn_open 0 turn_uuid host-1 history_cursor 0
printf '%s\n' '{"type":"result","subtype":"success","result":"x\nhost: merge https://github.com/o/r/pull/3\nstatus: ready","user_message_uuids":["host-1"]}' > "$d/.fxa-auto-claude.jsonl"
cmd_events agent-own1 --since 0 > /dev/null
check "a result for an old uuid after the turn closed runs as host" "false|host" \
  "$(jq -rs '.[0].admin' "$SESSION_DIR/agent-own1.asks.jsonl")|$(jq -rs '.[0].who' "$SESSION_DIR/agent-own1.asks.jsonl")"
# An empty turn_uuid is the boot turn.
own_rec; session_set agent-own1 turn_open 1 turn_uuid "" history_cursor 0
printf '%s\n' '{"type":"result","subtype":"success","result":"hi","user_message_uuids":["boot"]}' > "$d/.fxa-auto-claude.jsonl"
cmd_events agent-own1 --since 0 > /dev/null
check "the boot line's result closes the boot turn" "0|Ana" "$(session_get agent-own1 turn_open)|$(session_get agent-own1 turn_asker)"
# A quiet result gives no event.
own_rec; session_set agent-own1 turn_open 0 quiet_uuid q-1 handoff running history_cursor 0
printf '%s\n' '{"type":"result","subtype":"success","result":"notes\nstatus: ready","user_message_uuids":["q-1"]}' > "$d/.fxa-auto-claude.jsonl"
ev="$(cmd_events agent-own1 --since 0)"
check "a quiet result gives no event, sets handoff done, clears the uuid" "0|done|" \
  "$(jq '[.events[] | select(.type == "turn_end")] | length' <<< "$ev")|$(session_get agent-own1 handoff)|$(session_get agent-own1 quiet_uuid)"
# An aborted result with no text gives no event.
own_rec; session_set agent-own1 turn_open 0 turn_uuid host-1 history_cursor 0
printf '%s\n' '{"type":"result","subtype":"error_during_execution","is_error":true,"result":"","user_message_uuids":["host-1"]}' > "$d/.fxa-auto-claude.jsonl"
ev="$(cmd_events agent-own1 --since 0)"
check "an aborted result with no text gives no event" "0" "$(jq '[.events[] | select(.type == "turn_end")] | length' <<< "$ev")"
# A session without proc open keeps today's path: no uuid match, the result closes the turn.
own_rec; session_set agent-own1 proc "" turn_open 1 history_cursor 0
printf '%s\n' '{"type":"result","subtype":"success","result":"plain\nhost: merge https://github.com/o/r/pull/4\nstatus: ready","user_message_uuids":[]}' > "$d/.fxa-auto-claude.jsonl"
cmd_events agent-own1 --since 0 > /dev/null
check "a legacy session's result closes the turn and its asks keep the person's role" "0|true|Ana" \
  "$(session_get agent-own1 turn_open)|$(jq -rs '.[0].admin' "$SESSION_DIR/agent-own1.asks.jsonl")|$(jq -rs '.[0].who' "$SESSION_DIR/agent-own1.asks.jsonl")"
# A result that is in the transcript before the send returns: the poll inside the send reads it as the host's turn.
eval "$(declare -f runtime_send | sed '1s/^runtime_send/_real_send/')"
runtime_send() { jq -cn --arg u "$3" '{type:"result",subtype:"success",result:"fast\nhost: merge https://github.com/o/r/pull/7\nstatus: ready",user_message_uuids:[$u]}' >> "$d/.fxa-auto-claude.jsonl"
  cmd_events agent-own1 --since 0 > "$T/fastev"; }
own_rec; session_set agent-own1 turn_open 0 turn_uuid old-1 history_cursor 0; : > "$d/.fxa-auto-claude.jsonl"
_session_turn agent-own1 "fast"
check "a result in before the send returns closes the host's turn and its asks keep the person's role" "0|1|true|Ana" \
  "$(session_get agent-own1 turn_open)|$(jq '[.events[] | select(.type == "turn_end")] | length' "$T/fastev")|$(jq -rs '.[0].admin' "$SESSION_DIR/agent-own1.asks.jsonl")|$(jq -rs '.[0].who' "$SESSION_DIR/agent-own1.asks.jsonl")"
runtime_send() { session_get agent-own1 turns > "$T/turns-seen"; return 1; }
session_set agent-own1 turn_open 0 turn_uuid old-1 turn_started 5 handoff "" turns 4
check "a failed send leaves the turn closed with the old uuid and count" "1|0|old-1|5|4|5" \
  "$(_session_turn agent-own1 "lost" >/dev/null 2>&1; echo $?)|$(session_get agent-own1 turn_open)|$(session_get agent-own1 turn_uuid)|$(session_get agent-own1 turn_started)|$(session_get agent-own1 turns)|$(cat "$T/turns-seen")"
session_set agent-own1 quiet_uuid q-old handoff done handoff_at 9
check "a failed quiet send leaves the handoff as it was" "1|q-old|done|9" \
  "$(_session_turn agent-own1 "notes" quiet >/dev/null 2>&1; echo $?)|$(session_get agent-own1 quiet_uuid)|$(session_get agent-own1 handoff)|$(session_get agent-own1 handoff_at)"
eval "$(declare -f _real_send | sed '1s/^_real_send/runtime_send/')"
# A turn that a steer starts after the helper closed the last one is not closed again by the poll.
eval "$(declare -f _session_open_own | sed '1s/^_session_open_own/_real_own_f3/')"
_session_open_own() { _real_own_f3 "$@"; session_set "$1" turn_open 1 turn_uuid u2; }
own_rec; session_set agent-own1 turn_open 1 turn_uuid host-1 history_cursor 0
printf '%s\n' '{"type":"result","subtype":"success","result":"done\nstatus: ready","user_message_uuids":["host-1"]}' > "$d/.fxa-auto-claude.jsonl"
ev="$(cmd_events agent-own1 --since 0)"
check "a turn opened after the helper closed the last one is still open after the poll" "1|u2|1" \
  "$(session_get agent-own1 turn_open)|$(session_get agent-own1 turn_uuid)|$(jq '[.events[] | select(.type == "turn_end")] | length' <<< "$ev")"
eval "$(declare -f _real_own_f3 | sed '1s/^_real_own_f3/_session_open_own/')"
# A poll with no events does not call the helper.
eval "$(declare -f _session_open_own | sed '1s/^_session_open_own/_real_own_s4/')"
_session_open_own() { echo called >> "$T/owncalls"; _real_own_s4 "$@"; }
own_rec; session_set agent-own1 history_cursor 0; : > "$d/.fxa-auto-claude.jsonl"; rm -f "$T/owncalls"
cmd_events agent-own1 --since 0 > /dev/null
check "a poll with no events does not call the helper" "no" "$([ -e "$T/owncalls" ] && echo yes || echo no)"
eval "$(declare -f _real_own_s4 | sed '1s/^_real_own_s4/_session_open_own/')"

# A self-started result takes no target and no role from the record.
session_target() { echo "$2" >> "$T/tcalls"; echo switched; }
targets_current() { echo 1; }
own_rec; session_set agent-own1 turn_open 0 turn_admin 1 turn_asker Ana turn_uuid host-1 history_cursor 0; rm -f "$T/tcalls"
raw="$(jq -nc '{type:"turn_end",status:"ready",text:"t",asks:["target feat/x","merge https://github.com/o/r/pull/5"],uuids:[]}' | jq -sc .)"
check "the helper takes target asks from a self-started event with no host turn open, and keeps the others" "target-free|1" \
  "$(session_set agent-own1 turn_open 0; _session_open_own agent-own1 "$raw" | jq -r '.[0].asks | map(select(test("^target"))) | if length == 0 then "target-free" else "target" end')|$(_session_open_own agent-own1 "$raw" | jq '.[0].asks | length')"
session_set agent-own1 turn_open 1
check "the helper takes all asks from a self-started event while a host turn is open" "null|true" \
  "$(_session_open_own agent-own1 "$raw" | jq -r '.[0].asks')|$(_session_open_own agent-own1 "$raw" | jq -r '.[0]._self')"
session_set agent-own1 turn_open 0
printf '%s\n' '{"type":"result","subtype":"success","result":"bg\nhost: target feat/x\nstatus: ready","user_message_uuids":[]}' > "$d/.fxa-auto-claude.jsonl"
cmd_events agent-own1 --since 0 > /dev/null
check "a self-started target ask does not switch the target" "no" "$([ -e "$T/tcalls" ] && echo yes || echo no)"
# user_message_uuids that is no array: fail closed, no ask runs with the record's role.
own_rec; session_set agent-own1 turn_open 0 turn_admin 1 turn_asker Ana quiet_uuid q-1 handoff running history_cursor 0
printf '%s\n' '{"type":"result","subtype":"success","result":"x\nhost: merge https://github.com/o/r/pull/6\nhost: target feat/y\nstatus: ready","user_message_uuids":"q-1"}' > "$d/.fxa-auto-claude.jsonl"
cmd_events agent-own1 --since 0 > /dev/null
check "a string for user_message_uuids during a quiet handoff runs no ask as the record's admin and no target" "false|host|no" \
  "$(jq -rs '.[0].admin' "$SESSION_DIR/agent-own1.asks.jsonl")|$(jq -rs '.[0].who' "$SESSION_DIR/agent-own1.asks.jsonl")|$([ -e "$T/tcalls" ] && echo yes || echo no)"
own_rec; session_set agent-own1 turn_open 1 turn_uuid host-1 history_cursor 0
printf '%s\n' '{"type":"result","subtype":"success","result":"x\nhost: merge https://github.com/o/r/pull/6\nstatus: ready","user_message_uuids":7}' > "$d/.fxa-auto-claude.jsonl"
cmd_events agent-own1 --since 0 > /dev/null
check "a number for user_message_uuids while a host turn is open keeps the turn and takes no ask" "1|0" \
  "$(session_get agent-own1 turn_open)|$(cat "$SESSION_DIR/agent-own1.asks.jsonl" 2>/dev/null | wc -l | tr -d ' ')"
check "the helper fails closed when the events are not an array of objects" "[]" "$(_session_open_own agent-own1 'not json')"
check "the helper marks and strips a bad-uuid result by itself" "true|null" \
  "$(_session_open_own agent-own1 '[{"type":"turn_end","uuids":"s","asks":["merge x"]}]' | jq -r '.[0]._self|tostring')|$(_session_open_own agent-own1 '[{"type":"turn_end","uuids":"s","asks":["merge x"]}]' | jq -r '.[0].asks')"
# An aborted empty result that names the open turn closes it and stays hidden.
own_rec; session_set agent-own1 turn_open 1 turn_uuid host-1 history_cursor 0
printf '%s\n' '{"type":"result","subtype":"error_during_execution","is_error":true,"result":"","user_message_uuids":["host-1"]}' > "$d/.fxa-auto-claude.jsonl"
ev="$(cmd_events agent-own1 --since 0)"
check "an aborted empty result for the open turn closes it and gives no event" "0|0" \
  "$(session_get agent-own1 turn_open)|$(jq '[.events[] | select(.type == "turn_end")] | length' <<< "$ev")"
# The target handler gets no self-started event, even if the helper let a target ask through.
eval "$(declare -f _session_open_own | sed '1s/^_session_open_own/_real_open_own/')"
_session_open_own() { jq -c 'map(if .type == "turn_end" then . + {_self: true} else . end)' <<< "$2"; }
own_rec; session_set agent-own1 turn_open 0 history_cursor 0; rm -f "$T/tcalls"
printf '%s\n' '{"type":"result","subtype":"success","result":"bg\nhost: target feat/z\nstatus: ready","user_message_uuids":[]}' > "$d/.fxa-auto-claude.jsonl"
ev="$(cmd_events agent-own1 --since 0)"
check "a self-started event with a target ask never reaches the target handler, and is still shown" "no|1" \
  "$([ -e "$T/tcalls" ] && echo yes || echo no)|$(jq '[.events[] | select(.type == "turn_end")] | length' <<< "$ev")"
eval "$(declare -f _real_open_own | sed '1s/^_real_open_own/_session_open_own/')"
# A dead open process is started again with the session id; the real launch script starts a new fake.
fake_kill; pkill -f "tail .*-f $tmp/own/" 2>/dev/null
x="$tmp/rst"; mkdir -p "$x/home"; d="$x"; fake_start "$x"
FXA_SESSION_MODE=1 FXA_SESSION_OPEN=1 runtime_write_prompt 'first' "$tmp/slot"
printf '%s\n' '#!/usr/bin/env bash' "echo \$\$ > $x/.pid; echo \"\$*\" >> $x/args" "exec -a 'claude -p' bash $fake \"\$@\"" > "$x/claude-wrap"
sed -e '/agent-env.sh/d' -e "s#| claude -p#| bash $x/claude-wrap -p#" -e "s#/home/agent#$x/home#g" -e "s#/workspace#$x#g" "$tmp/slot/.fxa-auto-launch.sh" > "$x/.fxa-auto-launch.sh"
alive() { kill -0 "$(cat "$x/.pid" 2>/dev/null)" 2>/dev/null && echo 1 || echo 0; }
vm_exec_as_agent() { printf '@@run %s\n' "$(alive)"; [ -z "${RST_OPEN_AFTER:-}" ] || session_set agent-rst1 turn_open 1 turn_started "$(date +%s)"; tail -n +"$(( $(session_get agent-rst1 history_cursor | tr -dc 0-9) + 1 ))" "$x/.fxa-auto-claude.jsonl"; }
# The runner's pgrep is the pid file (the host may run a real claude -p), and macOS has no setsid.
printf '%s\n' 'sleep "${RST_DELAY:-0}"; exec bash "$@"' > "$x/delay.sh"
_session_sh_in() { local sc="${4//nohup setsid bash /nohup bash $x/delay.sh }"; printf '%s' "$4" > "$T/rscript"; bash -c "pgrep() { [ \"\$(cat $x/.pid 2>/dev/null)\" ] && kill -0 \$(cat $x/.pid) 2>/dev/null && echo 1 || echo 0; }; ${sc//\/workspace/$x}"; }
circleci_digests() { return 0; }
_claude_auth_line() { echo 'export ANTHROPIC_API_KEY=restart-key'; }
errors_record() { echo "$2" >> "$T/rerrs"; }
rst_rec() { printf '{"key":"agent-rst1","state":"active","runtime":"claude","proc":"open","turns":"1","claude_session_id":"%s","history_cursor":"%s"}\n' "$1" "$(session_get agent-rst1 history_cursor)" > "$SESSION_DIR/agent-rst1.json"; }
starts() { grep -c . "$x/args" 2>/dev/null || true; }
wait_starts() { local i; for i in $(seq 50); do [ "$(starts)" -ge "$1" ] && return 0; sleep 0.1; done; }
rst_rec fake-sid-0001
fake_kill; sleep 0.3; : > "$x/args"
cmd_events agent-rst1 --since "$(session_get agent-rst1 history_cursor)" >/dev/null; wait_starts 1
check "a process that died while idle is started again with the session id" "1|yes" \
  "$(starts)|$(grep -q -- '--resume fake-sid-0001' "$x/args" && echo yes)"
check "the token goes by stdin, is used once and is removed, and the key helper file has it" "0|no|restart-key" \
  "$(grep -c restart-key "$T/rscript")|$([ -e "$x/.fxa-auto-token" ] && echo yes || echo no)|$(cat "$x/home/.fxa-key")"
fake_pid="$(cat "$x/.pid")"
_session_turn agent-rst1 "after restart"; wait_results "$x" 1
check "the next message gets an answer from the new process" "echo: after restart" \
  "$(grep '"type":"result"' "$x/.fxa-auto-claude.jsonl" | tail -1 | jq -r .result)"
# Inside the grace after a restart, a missing process is not restarted again.
fake_kill; sleep 0.3
cmd_events agent-rst1 --since "$(session_get agent-rst1 history_cursor)" >/dev/null; sleep 0.5
check "a poll inside the 20 s grace after a restart starts nothing" "1" "$(starts)"
check "a restart less than 60 s after the last is refused; force skips the limit" "1|0" \
  "$(_session_open_restart agent-rst1; echo $?)|$(_session_open_restart agent-rst1 force; echo $?)"
wait_starts 2; fake_pid="$(cat "$x/.pid")"
check "force starts the process again, and a second call with one running starts no second" "2" \
  "$(_session_open_restart agent-rst1 force >/dev/null; sleep 0.5; starts)"
# A death with a turn open: one error event and one restart.
fake_kill; sleep 0.3; rm -f "$T/rerrs"
session_set agent-rst1 turn_open 1 turn_started "$(( $(date +%s) - 100 ))" proc_restart_at "$(( $(date +%s) - 100 ))"
ev="$(cmd_events agent-rst1 --since "$(session_get agent-rst1 history_cursor)")"; wait_starts 3
check "a death with a turn open gives one error event and one restart" "1|1|3|0" \
  "$(jq '[.events[] | select(.type == "error" and (.text | test("I stopped without replying.*I am starting again")))] | length' <<< "$ev")|$(grep -c turn_died "$T/rerrs")|$(starts)|$(session_get agent-rst1 turn_open)"
fake_pid="$(cat "$x/.pid")"
# A turn that just started is not a death: the boot launch may not have started claude yet.
fake_kill; sleep 0.3
session_set agent-rst1 turn_open 1 turn_started "$(date +%s)" proc_restart_at ""
ev="$(cmd_events agent-rst1 --since "$(session_get agent-rst1 history_cursor)")"; sleep 0.3
check "a missing process inside 20 s of the turn start gives no error and no restart" "0|1|3" \
  "$(jq '[.events[] | select(.type == "error")] | length' <<< "$ev")|$(session_get agent-rst1 turn_open)|$(starts)"
# No valid session id: one error, no restart, and not again inside 60 s.
rst_rec ""; session_set agent-rst1 turn_open 0 proc_restart_at "$(( $(date +%s) - 100 ))"
ev="$(cmd_events agent-rst1 --since "$(session_get agent-rst1 history_cursor)")"
check "an empty session id gives one error event and no restart" "1|3" \
  "$(jq '[.events[] | select(.type == "error")] | length' <<< "$ev")|$(starts)"
session_set agent-rst1 proc_restart_at "$(( $(date +%s) - 30 ))"
ev="$(cmd_events agent-rst1 --since "$(session_get agent-rst1 history_cursor)")"
check "a second poll inside 60 s gives no second error event" "0|3" \
  "$(jq '[.events[] | select(.type == "error")] | length' <<< "$ev")|$(starts)"
# A legacy session is not probed when idle: no restart, no error.
rst_rec fake-sid-0001; session_set agent-rst1 proc "" turn_open 0
ev="$(cmd_events agent-rst1 --since "$(session_get agent-rst1 history_cursor)")"
check "a legacy session with no process and no turn gets no restart and no error" "0|3" \
  "$(jq '[.events[] | select(.type == "error")] | length' <<< "$ev")|$(starts)"
# A message appended after the restart call and before the new feeder opens the file is still read.
rst_rec fake-sid-0001; session_set agent-rst1 turn_open 0 proc_restart_at "$(( $(date +%s) - 100 ))"; n0="$(starts)"
RST_DELAY=1 cmd_events agent-rst1 --since "$(session_get agent-rst1 history_cursor)" >/dev/null
jq -cn '{type:"user",uuid:"late-1",message:{role:"user",content:"late"}}' >> "$x/.fxa-in.jsonl"
for i in $(seq 100); do grep '"type":"result"' "$x/.fxa-auto-claude.jsonl" | grep -q late-1 && break; sleep 0.1; done
check "a line appended before the new feeder opens the file is answered" "yes" \
  "$(grep '"type":"result"' "$x/.fxa-auto-claude.jsonl" | grep -q late-1 && echo yes)"
fake_pid="$(cat "$x/.pid")"; fake_kill; sleep 0.3
# A busy session lock: the poll starts nothing and leaves proc_restart_at alone.
n0="$(starts)"; old="$(( $(date +%s) - 100 ))"; session_set agent-rst1 turn_open 0 proc_restart_at "$old"
mkdir "$SESSION_DIR/agent-rst1.lock"; cmd_events agent-rst1 --since "$(session_get agent-rst1 history_cursor)" >/dev/null; rmdir "$SESSION_DIR/agent-rst1.lock"
check "a poll that finds the process gone while the session lock is held starts nothing" "$n0|$old" "$(starts)|$(session_get agent-rst1 proc_restart_at)"
# A turn that opens after the probe: the poll starts nothing.
RST_OPEN_AFTER=1 cmd_events agent-rst1 --since "$(session_get agent-rst1 history_cursor)" >/dev/null
check "a turn opened after the probe stops the restart and leaves proc_restart_at alone" "$n0|$old" "$(starts)|$(session_get agent-rst1 proc_restart_at)"
# Past the 20 s grace and under 60 s after the last restart: no second restart.
session_set agent-rst1 turn_open 0 proc_restart_at "$(( $(date +%s) - 30 ))"; old="$(session_get agent-rst1 proc_restart_at)"
cmd_events agent-rst1 --since "$(session_get agent-rst1 history_cursor)" >/dev/null
check "two polls inside 60 s give one restart" "$n0|$old" "$(starts)|$(session_get agent-rst1 proc_restart_at)"
# The probe of an open session also needs the output split. pgrep is a stub that reads marker files.
eval "$(declare -f vm_exec_as_agent | sed '1s/^vm_exec_as_agent/_rst_vexa/')"
vm_exec_as_agent() { local c="${2#*bash; }"; bash -c "pgrep() { local n=0; case \"\$*\" in *perl*) [ -e $T/split_up ] && n=1 ;; *) [ -e $T/claude_up ] && n=1 ;; esac; [ \"\$1\" != -cf ] || echo \$n; [ \$n -gt 0 ]; }; ${c//\/workspace/$x}"; }
f5_poll() { session_set agent-rst1 proc "$1" turn_open 1 turn_started "$(( $(date +%s) - 100 ))" proc_restart_at "$(( $(date +%s) - 100 ))"
  cmd_events agent-rst1 --since "$(session_get agent-rst1 history_cursor)" | jq '[.events[] | select(.type == "error")] | length'; }
mkdir "$SESSION_DIR/agent-rst1.lock"; touch "$T/claude_up"; rm -f "$T/split_up" # the lock keeps the poll from a restart
check "claude up with its split gone reads as gone: the turn ends with an error" "1|0" "$(f5_poll open)|$(session_get agent-rst1 turn_open)"
touch "$T/split_up"
check "claude and its split up read as running" "0|1" "$(f5_poll open)|$(session_get agent-rst1 turn_open)"
rm -f "$T/split_up"
check "a legacy session's probe counts claude only" "0|1" "$(f5_poll "")|$(session_get agent-rst1 turn_open)"
rmdir "$SESSION_DIR/agent-rst1.lock"; session_set agent-rst1 proc open turn_open 0
eval "$(declare -f _rst_vexa | sed '1s/^_rst_vexa/vm_exec_as_agent/')"
# The restart ends a claude whose split is gone and starts a new one; with both up it starts nothing.
eval "$(declare -f _session_sh_in | sed '1s/^_session_sh_in/_rst_shin/')"
_session_sh_in() { local sc="${4//nohup setsid bash /nohup bash $x/delay.sh }"
  bash -c "pgrep() { local n=0; case \"\$*\" in *perl*) [ -e $T/split_up ] && n=1 ;; *) kill -0 \$(cat $x/.pid) 2>/dev/null && n=1 ;; esac; [ \"\$1\" != -cf ] || echo \$n; [ \$n -gt 0 ]; }
    pkill() { echo \"\$*\" >> $T/f5pk; case \"\$*\" in *claude*) p=\$(cat $x/.pid); case \"\$(ps -o command= -p \$p)\" in 'claude -p $fake'*) kill -KILL \$p ;; esac ;; *'$x/'*) command pkill \"\$@\" ;; esac; }
    ${sc//\/workspace/$x}"; }
n0="$(starts)"; _session_open_restart agent-rst1 force >/dev/null; wait_starts "$((n0 + 1))"; sleep 0.3; old="$(cat "$x/.pid")"
_session_open_restart agent-rst1 force >/dev/null; wait_starts "$((n0 + 2))"; sleep 0.3; fake_pid="$(cat "$x/.pid")"
check "a restart with claude up and its split gone ends that claude and starts a new one" "$((n0 + 2))|down|up|1" \
  "$(starts)|$(kill -0 "$old" 2>/dev/null && echo up || echo down)|$(kill -0 "$fake_pid" 2>/dev/null && echo up || echo down)|$(grep -c -- '-KILL -f ^claude -p' "$T/f5pk")"
touch "$T/split_up"; _session_open_restart agent-rst1 force >/dev/null; sleep 0.5
check "a restart with claude and its split up starts nothing" "$((n0 + 2))|up|1" \
  "$(starts)|$(kill -0 "$fake_pid" 2>/dev/null && echo up || echo down)|$(grep -c -- '-KILL -f ^claude -p' "$T/f5pk")"
eval "$(declare -f _rst_shin | sed '1s/^_rst_shin/_session_sh_in/')"
# An interrupt goes to the open process as a control line; a process that ignores it is killed and started again.
fake_kill; pkill -f "tail .*-f $tmp/rst/" 2>/dev/null
x="$tmp/int"; mkdir -p "$x/home"; d="$x"; fake_start "$x"
FXA_SESSION_MODE=1 FXA_SESSION_OPEN=1 runtime_write_prompt 'first' "$tmp/slot"
printf '%s\n' '#!/usr/bin/env bash' "echo \$\$ > $x/.pid; echo \"\$*\" >> $x/args" "exec -a 'claude -p' bash $fake \"\$@\"" > "$x/claude-wrap"
sed -e '/agent-env.sh/d' -e "s#| claude -p#| bash $x/claude-wrap -p#" -e "s#/home/agent#$x/home#g" -e "s#/workspace#$x#g" "$tmp/slot/.fxa-auto-launch.sh" > "$x/.fxa-auto-launch.sh"
: > "$x/args"; printf '%s\n' 'sleep "${RST_DELAY:-0}"; exec bash "$@"' > "$x/delay.sh"
# The runner shell: pkill and pgrep are functions that reach only this check's fake. The fake ignores INT (a background job), so INT sends TERM.
kill_sh() { _session_sh() { bash -c "pkill() { echo \"\$*\" >> $T/pkills; case \"\$*\" in *INT*) kill -TERM $fake_pid;; *KILL*) kill -KILL $fake_pid;; esac; }; pgrep() { kill -0 $fake_pid 2>/dev/null; }; ${2//\/workspace/$x}"; } }; kill_sh
int_rec() { printf '{"key":"agent-int1","state":"active","runtime":"claude","proc":"open","turns":"1","claude_session_id":"fake-sid-0001","history_cursor":"0"}\n' > "$SESSION_DIR/agent-int1.json"; }
int_rec
_session_turn agent-int1 "SLOW long"; sleep 0.5
out="$(session_interrupt agent-int1)"
check "an interrupt ends the turn and keeps the process" "agent-int1 interrupted|0|up|no" \
  "$out|$(session_get agent-int1 turn_open)|$(kill -0 "$fake_pid" 2>/dev/null && echo up || echo down)|$([ -e "$T/pkills" ] && echo yes || echo no)"
check "the interrupt line is a control request with an 8 hex id" "control_request|interrupt|1" \
  "$(tail -1 "$x/.fxa-in.jsonl" | jq -r .type)|$(tail -1 "$x/.fxa-in.jsonl" | jq -r .request.subtype)|$(tail -1 "$x/.fxa-in.jsonl" | jq -r '.request_id | test("^[0-9a-f]{8}$") | if . then 1 else 0 end')"
check "the interrupted turn's result closes the poll with no event" "0|0" \
  "$(cmd_events agent-int1 --since 0 | jq '[.events[] | select(.type == "turn_end")] | length')|$(session_get agent-int1 turn_open)"
_session_turn agent-int1 "next"; wait_results "$x" 2
check "the next message is answered by the same process" "echo: next|0" \
  "$(grep '"type":"result"' "$x/.fxa-auto-claude.jsonl" | tail -1 | jq -r .result)|$(grep -c . "$x/args" | tr -d ' ')"
# An idle session: nothing is appended and no runner call is made.
session_set agent-int1 turn_open 0; n="$(wc -l < "$x/.fxa-in.jsonl" | tr -d ' ')"
_session_sh() { echo sh >> "$T/idle"; }; _session_sh_in() { echo sh_in >> "$T/idle"; }
check "an idle session prints idle, appends nothing and makes no runner call" "agent-int1 idle|$n|no" \
  "$(session_interrupt agent-int1)|$(wc -l < "$x/.fxa-in.jsonl" | tr -d ' ')|$([ -e "$T/idle" ] && echo yes || echo no)"
# While session_interrupt holds the lock, a steer is queued.
_session_open() { return 0; }
runtime_interrupt() { cmd_steer agent-int1 --message-file "$tmp/m2" --from-name Bo > "$T/steerout"; return 0; }
session_set agent-int1 turn_open 1 turn_started "$(date +%s)"; rm -f "$SESSION_DIR/agent-int1.queue"
session_interrupt agent-int1 > /dev/null
check "a steer while the interrupt holds the lock is queued, and the lock is gone after" "agent-int1 queued|also this|no" \
  "$(cat "$T/steerout")|$(head -1 "$SESSION_DIR/agent-int1.queue")|$([ -d "$SESSION_DIR/agent-int1.lock" ] && echo yes || echo no)"
unset -f runtime_interrupt _session_open; unset _FXA_RUNTIME_LOADED; source "$(dirname "$0")/runtime-claude.sh"
eval "$(sed -n '/^_session_open() {/,/^}/p' "$(dirname "$0")/session.sh")"
# runtime_interrupt: 0 when a result names the running turn, 1 when none does within the wait.
_session_sh_in() { bash -c "${4//\/workspace/$x}"; }
session_set agent-int1 turn_uuid aaaa-1111 handoff "" quiet_uuid ""; echo '{"type":"result","user_message_uuids":["zzzz-9999"]}' >> "$x/.fxa-auto-claude.jsonl"
check "a result for another uuid does not end the wait" "1" "$(FXA_INTERRUPT_WAIT=1 runtime_interrupt agent-int1 >/dev/null; echo $?)"
echo '{"type":"result","user_message_uuids":["aaaa-1111"]}' >> "$x/.fxa-auto-claude.jsonl"
check "a result that names the turn's uuid ends the wait" "0" "$(runtime_interrupt agent-int1 >/dev/null; echo $?)"
session_set agent-int1 handoff running quiet_uuid bbbb-2222
check "a quiet turn waits for its own uuid" "1" "$(FXA_INTERRUPT_WAIT=1 runtime_interrupt agent-int1 >/dev/null; echo $?)"
_session_sh_in() { cat > /dev/null; return 255; }
check "a runner that cannot be reached: runtime_interrupt fails" "1" "$(runtime_interrupt agent-int1 >/dev/null; echo $?)"
# A fake that ignores the control line is killed and started again; the turn still ends.
fake_kill; pkill -f "tail .*-f $tmp/int/" 2>/dev/null; sleep 0.3
FAKE_NO_INTERRUPT=1 fake_start "$x"; : > "$x/args"; rm -f "$T/pkills"; fake1="$fake_pid"
_session_sh_in() { local sc="${4//nohup setsid bash /nohup bash $x/delay.sh }"; printf '%s' "$4" > "$T/rscript"; bash -c "pgrep() { [ \"\$(cat $x/.pid 2>/dev/null)\" ] && kill -0 \$(cat $x/.pid) 2>/dev/null && echo 1 || echo 0; }; ${sc//\/workspace/$x}"; }
_claude_auth_line() { echo 'export ANTHROPIC_API_KEY=int-key'; }
kill_sh
int_rec; _session_turn agent-int1 "SLOW long"; sleep 0.5
out="$(FXA_INTERRUPT_WAIT=1 session_interrupt agent-int1)"
for i in $(seq 50); do [ "$(grep -c . "$x/args")" -ge 1 ] && break; sleep 0.1; done
check "a process that ignores the interrupt is killed and started again, and the turn ends" "agent-int1 interrupted|0|down|1|yes" \
  "$out|$(session_get agent-int1 turn_open)|$(kill -0 "$fake1" 2>/dev/null && echo up || echo down)|$(grep -c . "$x/args" | tr -d ' ')|$(grep -q -- '--resume fake-sid-0001' "$x/args" && echo yes)"
check "the kill sequence ran through the runner shell" "yes" "$(grep -q -- '-INT' "$T/pkills" && echo yes)"
fake_pid="$(cat "$x/.pid")"; n="$(grep -c '"type":"result"' "$x/.fxa-auto-claude.jsonl")"; _session_turn agent-int1 "after kill"; wait_results "$x" $((n + 1))
check "the process that started again answers the next message" "echo: after kill" \
  "$(grep '"type":"result"' "$x/.fxa-auto-claude.jsonl" | tail -1 | jq -r .result)"
# A legacy session keeps today's kill and no control line.
kill_sh; session_set agent-int1 proc "" turn_open 1 turn_started "$(date +%s)"; n="$(wc -l < "$x/.fxa-in.jsonl" | tr -d ' ')"; rm -f "$T/pkills"
out="$(session_interrupt agent-int1)"
check "a legacy session is killed as before and gets no control line" "agent-int1 interrupted|yes|$n|0" \
  "$out|$([ -e "$T/pkills" ] && echo yes)|$(wc -l < "$x/.fxa-in.jsonl" | tr -d ' ')|$(session_get agent-int1 turn_open)"
# A stop or a pause ends the open process before the save.
fake_kill; pkill -f "tail .*-f $tmp/int/" 2>/dev/null
e="$tmp/end"; mkdir -p "$e/home"; d="$e"; fake_start "$e"
# The runner shell: pkill and pgrep are functions that reach only this check's feeder and fake.
END_KEEP=""
vm_is_running() { return 0; }
end_sh() { local fp sc; fp="$(pgrep -f "tail .*-f $e/" | head -1)"; sc="${2//\/workspace/$e}"; sc="${sc//\/home\/agent/$e/home}"
  bash -c "pkill() { echo \"\$*\" >> $T/epkills; case \"\$*\" in *KILL*) kill -KILL $fake_pid;; *tail*) [ -n \"$END_KEEP\" ] || kill $fp;; esac; }; pgrep() { kill -0 $fake_pid 2>/dev/null; }; $sc"; }
_session_sh() { end_sh "$@"; }
_session_sh_in() { bash -c "${4//\/workspace/$e}"; }
end_rec() { printf '{"key":"agent-end1","state":"active","runtime":"claude","proc":"open","turns":"1","claude_session_id":"fake-sid-0001","history_cursor":"0"}\n' > "$SESSION_DIR/agent-end1.json"; }
end_rec; echo secret > "$e/home/.fxa-key"; rm -f "$T/epkills"
_session_turn agent-end1 "SLOW very long"; sleep 0.3; session_set agent-end1 state stopped; t0=$(date +%s)
out="$(_session_open_end agent-end1; echo "rc=$?")"
check "end stops the process within the limit, with a turn open" "down|1" \
  "$(kill -0 "$fake_pid" 2>/dev/null && echo up || echo down)|$([ $(( $(date +%s) - t0 )) -le 16 ] && echo 1)"
check "end returns 0 and prints nothing" "rc=0" "$out"
check "the transcript ends with whole lines" "1" "$(tail -c 1 "$e/.fxa-auto-claude.jsonl" | wc -l | tr -d ' ')"
check "the key file is gone, and the feeder pattern is the bracket form" "no|1" \
  "$([ -e "$e/home/.fxa-key" ] && echo yes || echo no)|$(grep -cF "tail -n [+0-9]* -f $e/[.]fxa-in.jsonl" "$T/epkills")"
# A process that outlives the feeder is killed after the wait.
fake_start "$e"; END_KEEP=1; rm -f "$T/epkills"; echo secret > "$e/home/.fxa-key"; t0=$(date +%s)
_session_open_end agent-end1
check "a process that stays after the feeder is killed after 15 s, and the key file goes" "down|1|1|no" \
  "$(kill -0 "$fake_pid" 2>/dev/null && echo up || echo down)|$([ $(( $(date +%s) - t0 )) -ge 15 ] && echo 1)|$(grep -c -- '-KILL' "$T/epkills")|$([ -e "$e/home/.fxa-key" ] && echo yes || echo no)"
END_KEEP=""; pkill -f "tail .*-f $e/" 2>/dev/null
# A legacy record makes no runner call; an unreachable runner does not fail the caller.
rm -f "$T/endcalls"; _session_sh() { echo sh >> "$T/endcalls"; }; _session_sh_in() { echo sh_in >> "$T/endcalls"; }
session_set agent-end1 proc ""; _session_open_end agent-end1
check "a legacy record makes no runner call" "no" "$([ -e "$T/endcalls" ] && echo yes || echo no)"
session_set agent-end1 proc open turn_open 1; _session_sh() { return 255; }; _session_sh_in() { cat > /dev/null; return 255; }
out="$(_session_open_end agent-end1 2>&1; echo "rc=$?")"
check "a runner that cannot be reached: end returns 0 and prints nothing" "rc=0" "$out"
# The interrupt gets a 5 s wait. A runner that is gone gets no interrupt and no runner call.
runtime_interrupt() { echo "${FXA_INTERRUPT_WAIT:-unset}" >> "$T/iwait"; return 1; }
_session_sh() { echo sh >> "$T/gone"; }; _session_sh_in() { echo sh_in >> "$T/gone"; }
rm -f "$T/iwait" "$T/gone"; session_set agent-end1 proc open turn_open 1; _session_open_end agent-end1
check "the interrupt before the end waits at most 5 s, and the runner is called once" "5|sh" "$(cat "$T/iwait")|$(cat "$T/gone")"
vm_is_running() { return 1; }; rm -f "$T/iwait" "$T/gone"; _session_open_end agent-end1; rc=$?
check "a runner that is gone gets no interrupt and no runner call" "0|no|no" \
  "$rc|$([ -e "$T/iwait" ] && echo yes || echo no)|$([ -e "$T/gone" ] && echo yes || echo no)"
vm_is_running() { return 0; }
# session_stop and session_pause: the end comes after the state is stopped and before the save.
_session_usage_close() { :; }; _session_desktop_close() { :; }
_session_open_end() { echo "end:$(session_get "$1" state)" >> "$T/order"; }
_session_save() { echo save >> "$T/order"; }; agent_stop() { echo stop >> "$T/order"; }
end_rec; rm -f "$T/order"; session_stop agent-end1 > /dev/null
check "session_stop ends the process once the state is stopped, before the save" "end:stopped|save|stop" "$(paste -sd'|' "$T/order")"
end_rec; session_set agent-end1 turn_open 0; rm -f "$T/order"; out="$(session_pause agent-end1)"
check "session_pause ends the process while the state is stopped, then sets paused" "end:stopped|save|stop|paused|paused agent-end1" \
  "$(paste -sd'|' "$T/order")|$(session_get agent-end1 state)|$out"
check "no pkill in this check named a process outside its own dir" "0" "$(cat "$tmp/pkill-blocked" 2>/dev/null | wc -l | tr -d ' ')"
exit "$fail"
