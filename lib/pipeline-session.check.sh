#!/usr/bin/env bash
# Offline check for a ticket that runs as a session (jira.core: session): the key, the task rules and the record.
#   bash lib/pipeline-session.check.sh
source "$(dirname "$0")/session-check-head.sh"
eval "$(sed -n '/^pipeline_session_key() {/,/^}/p' "$(dirname "$0")/pipeline.sh")"
nohup() { :; }

check "a ticket key gives one session key; a long one gives a hash that fits the key rule" "agent-fxa13494|agent-disco7|1" \
  "$(pipeline_session_key FXA-13494)|$(pipeline_session_key DISCO-7)|$(pipeline_session_key LONGPROJECT-123456 | grep -cE '^agent-[a-z0-9]{12}$')"

PIPE_STATE_DIR="$tmp/pipe"; mkdir -p "$PIPE_STATE_DIR"
printf '# Ticket FXA-7\n<<<UNTRUSTED-ab>>>\nfix it\n<<</UNTRUSTED-ab>>>\n' > "$tmp/t.md"
t() { PIPE_PROFILE=fxa FXA_VM_BACKEND=gce cmd_task "$@" 2>&1; }
check "a pipeline task needs a ticket" "ERROR: --source pipeline needs --ticket <KEY>" "$(t --source pipeline --id agent-fxa7 --prompt-file "$tmp/t.md" | head -1)"
check "a ticket is refused for a Slack task" "ERROR: --ticket needs --source pipeline" "$(t --source slack --id agent-ab12 --owner U1 --ticket FXA-7 --prompt-file "$tmp/t.md" | head -1)"
check "a pipeline task takes no caller option" "ERROR: a ticket session takes only --id, --ticket, --prompt-file and --resume-from" \
  "$(t --source pipeline --id agent-fxa7 --ticket FXA-7 --prompt-file "$tmp/t.md" --mcp jira | head -1)"
check "the id must be the ticket's key" "ERROR: the session of FXA-7 is agent-fxa7" "$(t --source pipeline --id agent-zz99 --ticket FXA-7 --prompt-file "$tmp/t.md" | head -1)"
t --source pipeline --id agent-fxa7 --ticket FXA-7 --prompt-file "$tmp/t.md" >/dev/null
check "the record: source, ticket, owner, the ticket's branch, untrusted" "pipeline|FXA-7|pipeline:fxa/FXA-7|fxa-7|1" \
  "$(session_get agent-fxa7 source)|$(session_get agent-fxa7 ticket)|$(session_get agent-fxa7 owner)|$(session_get agent-fxa7 branch)|$(session_get agent-fxa7 untrusted)"
check "the ticket's state names its session, and the prompt is kept" "agent-fxa7|1" "$(cat "$PIPE_STATE_DIR/FXA-7.session")|$(grep -c '^<<<UNTRUSTED-ab' "$tmp/agent-fxa7.prompt.md")"
check "a second start for the same ticket is refused" "ERROR: session agent-fxa7 already exists" "$(t --source pipeline --id agent-fxa7 --ticket FXA-7 --prompt-file "$tmp/t.md" | head -1)"
# The cap: ticket sessions have their own count, apart from Slack sessions and routine runs.
check "a ticket session does not count as a Slack session or a routine run" "0|0|1" "$(_session_live_count)|$(_session_live_count routine)|$(_session_live_count pipeline)"
check "the ticket cap refuses one more" "ERROR: no runner free: 1 ticket sessions are live, cap 1" \
  "$(PIPE_MAX_LAUNCHES_GCE=1 t --source pipeline --id agent-fxa8 --ticket FXA-8 --prompt-file "$tmp/t.md" | head -1)"
# The boot: the ticket's fenced context is the runner's context file as it is, and the prompt says there is no person.
mkdir -p "$tmp/run"; _session_ticket_context_file agent-fxa7 "$tmp/run"
check "the runner's context is the ticket's fenced text, with no engineer's request frame" "1|0" \
  "$(grep -c '^<<<UNTRUSTED-ab' "$tmp/run/.fxa-jira-context.md")|$(grep -c 'REQUEST-' "$tmp/run/.fxa-jira-context.md")"
vm_guide_build() { echo GUIDE; }
check "the prompt's tail names the ticket, not an engineer's message" "1|0" \
  "$(_session_prompt_tail "$tmp/run" 0 ticket | grep -c '^The Jira ticket')|$(_session_prompt_tail "$tmp/run" 0 ticket | grep -c "engineer's message")"
check "a Slack session's tail is as before" "1" "$(_session_prompt_tail "$tmp/run" 0 | grep -c "^The engineer's message")"
check "the ticket note: no person reads, ready ships, a question blocks the ticket" "1|1|1" \
  "$(_session_ticket_note | grep -c 'No person reads')|$(_session_ticket_note | grep -c "'status: ready'")|$(_session_ticket_note | grep -c "'status: needs-input'")"
# The wrap-up: the handoff names the ticket, as the pipeline's ship check needs.
echo '{"key":"agent-sl12","state":"active","runtime":"claude","source":"slack"}' > "$tmp/agent-sl12.json"
check "a ticket session's handoff names the ticket and closes it" "1|1|0" \
  "$(_session_wrapup_steps agent-fxa7 | grep -c 'issue "FXA-7"')|$(_session_wrapup_steps agent-fxa7 | grep -c "Closes FXA-7")|$(_session_wrapup_steps agent-fxa7 | grep -c 'There is no')"
echo '{"key":"agent-rnd9","state":"paused","runtime":"claude","source":"pipeline","ticket":"FXA-7","round":"feedback"}' > "$tmp/agent-rnd9.json"
check "a review round's handoff keeps the summary of its comments; a first run's does not ask for one" "1|0" \
  "$(_session_wrapup_steps agent-rnd9 | grep -c 'feedback_summary')|$(_session_wrapup_steps agent-fxa7 | grep -c 'feedback_summary')"
check "a Slack session's handoff names the session, with no ticket" "1|1" \
  "$(_session_wrapup_steps agent-sl12 | grep -c 'issue "agent-sl12"')|$(_session_wrapup_steps agent-sl12 | grep -c 'There is no')"
# The driver: what the host does with the end of the ticket session's turn.
for f in _ticket_session_wanted _ticket_session_run ticket_session_drive _ticket_block cmd_ticket_run; do
  eval "$(sed -n '/^'"$f"'() {/,/^}/p' "$(dirname "$0")/../fxa-sandbox-ctl")"
done
check "a relaunch gets a new key that fits the key rule" "1|1" \
  "$(pipeline_session_key FXA-7 1798000000 | grep -cE '^agent-[a-z0-9]{12}$')|$([ "$(pipeline_session_key FXA-7 1)" != "$(pipeline_session_key FXA-7 2)" ] && echo 1)"
gh_pr_state() { echo "$PRSTATE"; }
want() { ( PIPE_CORE="${CORE-session}" PRSTATE="${PRSTATE:-FXA-7 none}" FXA_VM_BACKEND=gce _ticket_session_wanted "${K:-FXA-8}" "${1:-false}" "${2:-}" "${3:-false}" && echo yes || echo no ); }
check "a first run of a session team is a session; the launch core, a rebase, a CI round, a dry run and a ticket with a PR are not" "yes|no|no|no|no|no" \
  "$(want)|$(CORE=launch want)|$(want true)|$(want false ci.md)|$(want false '' true)|$(PRSTATE='FXA-7 12 OPEN' want)"
check "a read-only team, a CI config ticket and an Android run stay on the launch path" "no|no|no" \
  "$(PIPE_PR_OPEN=0 want)|$(FXA_ALLOW_CI_EDITS=1 want)|$(PIPE_ANDROID=1 want)"
# A round (4b): a ticket with a saved session runs its review or CI round as a turn of that session.
echo agent-fxa7 > "$PIPE_STATE_DIR/FXA-7.session"
echo '{"key":"agent-fxa7","state":"paused","source":"pipeline","ticket":"FXA-7"}' > "$tmp/agent-fxa7.json"
check "a round on an open PR is a session turn when the ticket has a session, with or without a CI file" "yes|yes" \
  "$(K=FXA-7 PRSTATE='FXA-7 12 OPEN' want)|$(K=FXA-7 PRSTATE='FXA-7 12 OPEN' want false ci.md)"
check "a rebase stays on the launch path, and so does a round of a ticket with no session" "no|no" \
  "$(K=FXA-7 PRSTATE='FXA-7 12 OPEN' want true)|$( ( PIPE_CORE=session PRSTATE='FXA-8 12 OPEN' FXA_VM_BACKEND=gce _ticket_session_wanted FXA-8 false '' false && echo yes || echo no ) )"
check "a first run with a CI file and no session stays on the launch path" "no" "$( ( PIPE_CORE=session PRSTATE='FXA-8 none' FXA_VM_BACKEND=gce _ticket_session_wanted FXA-8 false ci.md false && echo yes || echo no ) )"
run() { # run <kind>   the task call and the run kind that a round makes
  ( cmd_task() { echo "task $*"; }; ticket_session_drive() { echo "drive $1"; }
    _ticket_session_run FXA-7 ctx "$1" 2>&1 | sed "s#--prompt-file [^ ]*#--prompt-file F#; s#agent-[a-f0-9]\{12\}#NEWKEY#" | paste -sd'|' - )
}
check "a review round resumes the ticket's session and records its kind" \
  "Run kind: feedback|Run core: session NEWKEY (resumes agent-fxa7)|task --source pipeline --id NEWKEY --ticket FXA-7 --prompt-file F --resume-from agent-fxa7 --round feedback|drive FXA-7" "$(run feedback)"
check "a CI round is a fix run, as on the launch path" "Run kind: fix" "$(run ci | cut -d'|' -f1)"
PIPE_PROFILE=fxa FXA_VM_BACKEND=gce cmd_task --source pipeline --id agent-rnd000000001 --ticket FXA-7 --prompt-file "$tmp/t.md" --resume-from agent-fxa7 --round feedback >/dev/null 2>&1
check "the round's record names the round, and the ticket's state names the new session" "feedback|agent-rnd000000001" "$(session_get agent-rnd000000001 round)|$(cat "$PIPE_STATE_DIR/FXA-7.session")"
check "a Slack session does not continue a ticket session, and a ticket session continues only its own ticket" \
  "ERROR: a ticket session continues only as a session of the same ticket|ERROR: a ticket session continues only as a session of the same ticket" \
  "$(PIPE_PROFILE=fxa FXA_VM_BACKEND=gce cmd_task --source slack --id agent-sl99 --owner U1 --prompt-file "$tmp/t.md" --resume-from agent-fxa7 2>&1 | head -1)|$(PIPE_PROFILE=fxa FXA_VM_BACKEND=gce cmd_task --source pipeline --id agent-rnd000000003 --ticket FXA-9 --prompt-file "$tmp/t.md" --resume-from agent-fxa7 2>&1 | head -1)"
check "a round value that is not a round is refused" "ERROR: --round must be feedback or ci" \
  "$(PIPE_PROFILE=fxa FXA_VM_BACKEND=gce cmd_task --source pipeline --id agent-rnd000000002 --ticket FXA-7 --prompt-file "$tmp/t.md" --resume-from agent-fxa7 --round x 2>&1 | head -1)"
check "the note of a round says to change only what the round asks" "1|0|1" \
  "$(_session_ticket_note feedback | grep -c 'round on the open PR')|$(_session_ticket_note feedback | grep -c 'Do the whole ticket')|$(_session_ticket_note ci | grep -c 'CI failure')"
rm -f "$tmp/agent-rnd000000001".*; echo agent-fxa7 > "$PIPE_STATE_DIR/FXA-7.session"
# drive <last event json> [pr url after the finish]   The labels and the pause that the driver makes.
drive() {
  ( : > "$tmp/acts"; echo '{"key":"agent-fxa7","state":"active","source":"pipeline","ticket":"FXA-7"}' > "$tmp/agent-fxa7.json"
    _session_try_wait() { [ "$1" != "{}" ]; }
    _ticket_events() { printf '{"state":"%s","events":[%s]}\n' "$(session_get agent-fxa7 state)" "$EV"; }
    _finish_session() { echo "finish $1" >> "$tmp/acts"; [ -n "$PR" ] || { echo "ERROR: nothing to push" >&2; return 1; }; session_set "$1" pr_url "$PR"; }
    session_pause() { echo "pause $1" >> "$tmp/acts"; }; finish_notify() { echo "notify $2" >> "$tmp/acts"; }
    cmd_label() { echo "label $*" | cut -c1-70 >> "$tmp/acts"; }
    EV="$1" PR="${2:-}" ticket_session_drive FXA-7 agent-fxa7 >/dev/null 2>&1; echo "rc $?" >> "$tmp/acts"
    paste -sd'|' "$tmp/acts" )
}
check "ready: the host opens the PR, pauses the session and tells the operator" \
  "finish agent-fxa7|pause agent-fxa7|notify https://github.com/o/r/pull/3|rc 0" \
  "$(drive '{"type":"turn_end","status":"ready","text":"done"}' https://github.com/o/r/pull/3)"
check "a question: the ticket is blocked with the agent's text, and the session pauses" \
  "pause agent-fxa7|label FXA-7 blocked the agent asks: which flag name?|rc 1" \
  "$(drive '{"type":"turn_end","status":"needs-input","text":"which flag name?"}')"
check "an error: the ticket is blocked as a launch error" "pause agent-fxa7|label FXA-7 blocked launch_error the session agent-fxa7 failed: boom|rc 1" \
  "$(drive '{"type":"error","text":"boom"}')"
check "ready with nothing to ship: the ticket is blocked with the refusal" "finish agent-fxa7|pause agent-fxa7|label FXA-7 blocked refused_ship ERROR: nothing to push|rc 1" \
  "$(drive '{"type":"turn_end","status":"ready","text":"done"}')"
# The state readers (4c): progress reads the launch log, so the driver writes the lines that it reads.
eval "$(sed -n '/^pipeline_progress() {/,/^}/p;/^pipeline_launch_log() {/,/^}/p' "$(dirname "$0")/pipeline.sh")"
pipeline_require() { :; }; pipeline_launch_started() { date +%s; }; _pipeline_stalled_reason() { return 1; }
dlog() { # dlog <last event json> [pr url]   the driver's output as the launch log, then what progress reads from it
  ( echo '{"key":"agent-fxa7","state":"active","source":"pipeline","ticket":"FXA-7"}' > "$tmp/agent-fxa7.json"
    _session_try_wait() { [ "$EV" != wait ] || { cp "$tmp/dl" "$(pipeline_launch_log FXA-7)"; pipeline_progress FXA-7; return 1; }; }
    _ticket_events() { printf '{"state":"active","events":[%s]}\n' "$EV"; }
    _finish_session() { session_set "$1" pr_url "$PR"; }; session_pause() { :; }; finish_notify() { :; }; cmd_label() { :; }
    EV="$1" PR="${2:-}" ticket_session_drive FXA-7 agent-fxa7 > "$tmp/dl" 2>&1 || true
    [ "$1" = wait ] && { grep '^FXA-7 ' "$tmp/dl"; exit; }
    cp "$tmp/dl" "$(pipeline_launch_log FXA-7)"; pipeline_progress FXA-7 | cut -c1-100 )
}
check "progress reads a waiting ticket session as watching" "FXA-7 watching 0s" "$(dlog wait)"
check "progress reads the PR of a ticket session" "FXA-7 pr https://github.com/o/r/pull/3" "$(dlog '{"type":"turn_end","status":"ready","text":"x"}' https://github.com/o/r/pull/3)"
check "progress reads a blocked ticket session as an error" "FXA-7 error ERROR: FXA-7 is blocked: the agent asks: which flag?" \
  "$(dlog '{"type":"turn_end","status":"needs-input","text":"which flag?"}')"
# Telemetry: a ticket session has no slot worktree, so its run row comes from the session's own turn log.
eval "$(sed -n '/^_ticket_session_record() {/,/^}/p' "$(dirname "$0")/../fxa-sandbox-ctl")"
eval "$(sed -n '/^_telemetry_proxy_usage() {/,/^}/p' "$(dirname "$0")/telemetry.sh")"
echo '{"key":"agent-fxa7","state":"paused","source":"pipeline","ticket":"FXA-7","round":"feedback","booted_at":"100","pr_url":"https://github.com/o/r/pull/3","agent_model":"m1"}' > "$tmp/agent-fxa7.json"
printf '%s\n' '{"turn":1,"secs":60,"cost_so_far":1.5,"tokens_so_far":10}' '{"turn":2,"secs":30,"cost_so_far":2.25,"tokens_so_far":20}' > "$tmp/agent-fxa7.turns.jsonl"
PIPE_RUNS_FILE="$tmp/runs.jsonl"; _ticket_session_record FXA-7 agent-fxa7; _ticket_session_record FXA-7 agent-fxa7
check "a ticket session's run is one row: ticket, kind, cost, time, turns, PR, session" "1|FXA-7|feedback|2.25|90|2|https://github.com/o/r/pull/3|agent-fxa7|100|m1|session" \
  "$(grep -c . "$tmp/runs.jsonl")|$(jq -r '[.issue, .kind, .cost_usd, .wall_seconds, .messages, .pr, .session, .launched_at, .model, .cost_source] | map(tostring) | join("|")' "$tmp/runs.jsonl")"
# The proxy logged the session's calls: its split by token kind and model wins over the turn log, whose last turn can lack a cost.
printf '%s\n' '{"turn":1,"secs":60,"cost_so_far":1.5,"tokens_so_far":10}' '{"turn":2,"secs":30,"cost_so_far":null,"tokens_so_far":null}' > "$tmp/agent-fxa7.turns.jsonl"
PIPE_RUNS_FILE="$tmp/r3.jsonl"; _ticket_session_record FXA-7 agent-fxa7
check "with no proxy calls, the last turn that has a cost gives the cost" "1.5|10|session" "$(jq -r '"\(.cost_usd)|\(.tokens)|\(.cost_source)"' "$tmp/r3.jsonl")"
if command -v sqlite3 >/dev/null; then
  source "$(dirname "$0")/db.sh"; FXA_DB="$tmp/u.db"; db_init >/dev/null
  for j in '{"at":"2026-10-02T10:00:00Z","run":"agent-fxa7","model":"claude-opus-5-6","usd":0.8393,"input_tokens":30,"output_tokens":7733,"cache_read_input_tokens":711936,"cache_creation_input_tokens":108425}' \
    '{"at":"2026-10-02T10:01:00Z","run":"agent-fxa7","model":"claude-sonnet-5-6","usd":0.2078,"input_tokens":20,"output_tokens":3152,"cache_read_input_tokens":171020,"cache_creation_input_tokens":63642}' \
    '{"at":"2026-10-02T10:01:00Z","run":"agent-other","model":"claude-opus-5-6","usd":9,"input_tokens":9,"output_tokens":9}'; do db_ingest llm_calls "$j"; done
  PIPE_RUNS_FILE="$tmp/r4.jsonl"; _ticket_session_record FXA-7 agent-fxa7
  eval "$(sed -n '/^telemetry_merge_comment() {/,/^}/p' "$(dirname "$0")/telemetry.sh")"
  check "the merged comment of a ticket session shows its tokens, cost and models, subagents included" \
    "- Tokens: in 50, out 10,885, cache write 172k, cache read 883k|- Cost: \$1.05 at Anthropic list prices. Models: claude-opus-5-6, claude-sonnet-5-6" \
    "$(telemetry_merge_comment FXA-7 '' | grep -E '^- (Tokens|Cost)' | paste -sd'|' -)"
  check "the row has the main model and the proxy's price, as a launch row has" "claude-opus-5-6|proxy|0.84" "$(jq -r '"\(.model)|\(.cost_source)|\(.cost_models["claude-opus-5-6"])"' "$tmp/r4.jsonl")"
  FXA_DB="$tmp/none.db"
else echo "SKIP no sqlite3: the proxy usage of a ticket session"; fi
check "a session with no turn writes no row" "none" "$(PIPE_RUNS_FILE="$tmp/r2.jsonl"; _ticket_session_record FXA-7 agent-none; [ -e "$tmp/r2.jsonl" ] || echo none)"
# The reaper: a ticket that left inflight takes its live session down.
eval "$(sed -n '/^_reap_key() {/,/^}/p;/^cmd_launchcap() {/,/^}/p;/^_ticket_session_forget() {/,/^}/p' "$(dirname "$0")/../fxa-sandbox-ctl")"
echo '{"key":"agent-fxa7","state":"active","source":"pipeline","ticket":"FXA-7"}' > "$tmp/agent-fxa7.json"
vm_is_running() { return 1; }; agent_kill_launcher() { echo "killed launcher $1"; }; session_stop() { session_set "$1" state stopped; }
check "the reaper stops the live session of a ticket that is not inflight" "killed launcher FXA-7|FXA-7 session-stopped (agent-fxa7)|stopped" \
  "$(_reap_key FXA-7 | paste -sd'|' -)|$(_reap_key FXA-7 >/dev/null; session_get agent-fxa7 state)"
check "the reaper leaves a ticket with no live session as before" "killed launcher FXA-7|FXA-7 no-vm" "$(_reap_key FXA-7 | paste -sd'|' -)"
# alive: the pass asks it for a "watching" ticket. A ticket session is alive while its session and its driver are.
eval "$(sed -n '/^cmd_alive() {/,/^}/p' "$(dirname "$0")/../fxa-sandbox-ctl")"
echo '{"key":"agent-fxa7","state":"active","source":"pipeline","ticket":"FXA-7"}' > "$tmp/agent-fxa7.json"
echo $$ > "$PIPE_STATE_DIR/FXA-7.drive.pid"
check "a ticket session with a live driver is alive" "FXA-7 alive (session agent-fxa7)|0" "$(cmd_alive FXA-7 | tr -d '\n'; echo "|${PIPESTATUS[0]}")"
rm -f "$PIPE_STATE_DIR/FXA-7.drive.pid"
check "a ticket session with no driver is dead, for the pass to relaunch" "FXA-7 dead (session agent-fxa7, active, no driver)|1" "$(cmd_alive FXA-7 | tr -d '\n'; echo "|${PIPESTATUS[0]}")"
check "a ticket with no session answers as before" "FXA-8 no-vm|1" "$(cmd_alive FXA-8 | tr -d '\n'; echo "|${PIPESTATUS[0]}")"
# The launch cap: a live ticket session holds no slot, so it comes off the cap.
echo '{"key":"agent-fxa7","state":"active","source":"pipeline","ticket":"FXA-7"}' > "$tmp/agent-fxa7.json"
cmd_freeslots() { printf 's1\ns2\ns3\n'; }
check "a live ticket session takes one launch off the cap, and never below zero" "2|0" \
  "$(FXA_VM_BACKEND=gce PIPE_MAX_LAUNCHES_GCE=5 cmd_launchcap)|$(cmd_freeslots() { :; }; FXA_VM_BACKEND=gce PIPE_MAX_LAUNCHES_GCE=5 cmd_launchcap)"
# A run on the launch path ends the ticket's session: its saved work is older than the branch after that run.
check "a launch-path run of a ticket forgets its session" "Dropped the session agent-fxa7 of FXA-7: this run is on the launch path.|gone" \
  "$(_ticket_session_forget FXA-7 2>&1)|$([ -f "$PIPE_STATE_DIR/FXA-7.session" ] || echo gone)"
echo agent-fxa7 > "$PIPE_STATE_DIR/FXA-7.session"
# A second driver for the same ticket does nothing while the first one runs.
echo "$$" > "$PIPE_STATE_DIR/FXA-7.drive.pid"
check "a second driver is refused while the first runs" "ERROR: FXA-7 has a driver already (pid $$)" \
  "$(ticket_session_drive FXA-7 agent-fxa7 2>&1 | head -1)"
rm -f "$PIPE_STATE_DIR/FXA-7.drive.pid"
# The launch: a live session of the ticket is not started twice.
echo '{"key":"agent-fxa7","state":"active","source":"pipeline","ticket":"FXA-7"}' > "$tmp/agent-fxa7.json"
check "a launch of a ticket with a live session is refused" "ERROR: FXA-7 runs already as the session agent-fxa7; continue it with: ticket-run FXA-7" \
  "$(_ticket_session_run FXA-7 ctx 2>&1 | head -1)"
exit "$fail"
