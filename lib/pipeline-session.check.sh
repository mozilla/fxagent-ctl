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
exit "$fail"
