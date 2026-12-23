#!/usr/bin/env bash
# Offline check that a routine's ticket ends when its PR merges (assignee and Done), and stays as it is when the PR closes.
#   bash lib/routine-ticket-sweep.check.sh
source "$(dirname "$0")/session-check-head.sh"
command -v sqlite3 >/dev/null || { echo "skip: needs sqlite3"; exit 0; }
here="$(cd "$(dirname "$0")" && pwd)"
export FXA_DB="$tmp/fxa.db" FXA_DB_BACKUP_URI="" FXA_TEAMS_DIR="$tmp/teams" PIPE_STATE_DIR="$tmp"
source "$here/db.sh"; source "$here/routines.sh"
eval "$(sed -n '/^jira_close_merged() {/,/^}/p;/^jira_finish_routine() {/,/^}/p' "$here/jira.sh")"
eval "$(sed -n '/^gh_pr_approver() {/,/^}/p' "$here/github.sh")"
db_init >/dev/null
NOW=1800000000
PR=https://github.com/mozilla/fxa/pull
errors_record() { echo "$2|$5" >> "$tmp/errs"; }
pipeline_load() { PIPE_PROFILE="$1"; }; pipeline_require() { :; }; jira_record_state() { :; }; jira_active_sprint_id() { :; }
jira_login_email() { [ -z "$1" ] || echo "$1@example.com"; }
_with_timeout() { shift; "$@"; }
gh() { # gh pr view <url> --json ... [--jq .state]
  echo "$3" >> "$tmp/gh"
  case "$3 $*" in
    */1\ *reviews*) echo '{"isCrossRepository":false,"reviews":[{"state":"APPROVED","author":{"login":"dev-a"}},{"state":"APPROVED","author":{"login":"copilot-reviewer"}}]}' ;;
    */1\ *) echo MERGED ;;
    */2\ *) cat "$tmp/pr2" ;;
    */4\ *) echo OPEN ;;
  esac
}
ticket() { echo "{\"fields\":{\"status\":{\"statusCategory\":{\"key\":\"$2\"}},\"labels\":[\"$3\"],\"customfield_10020\":[{\"id\":7}]}}" > "$tmp/$1.t"; }
done_() { jq -c '.fields.status.statusCategory.key = "done"' "$tmp/$1.t" > "$tmp/x" && mv "$tmp/x" "$tmp/$1.t"; }
acli() {
  case "$3" in
    view) cat "$tmp/$4.t" ;;
    edit) echo "$5 assignee $7" >> "$tmp/jira" ;;
    transition) echo "$5 $7" >> "$tmp/jira"; [ -n "${JIRA_FAILS:-}" ] || done_ "$5" ;;
  esac
}
rr="$(db_value "INSERT INTO routines (team, data) VALUES ('fxa', '{\"mode\":\"pr\",\"pr_ticket\":true}'); SELECT last_insert_rowid();")"
run() { # run <pr number> <KEY> [heads]   an ended run whose PR has a ticket
  local h="${3:-}"; [ -n "$h" ] || h="{\"ticket\":{\"key\":\"$2\"}}"
  db_value "INSERT INTO routine_runs (routine_id, period, state, session, pr_url, ended_at, heads) VALUES ($rr, 'p$RANDOM$RANDOM', 'ok', 'agent-x$1', '$PR/$1', $((NOW - 9000)), json('$h')); SELECT last_insert_rowid();"; }
end() { db_value "SELECT coalesce(json_extract(heads, '\$.ticket.end'), '-') FROM routine_runs WHERE id = $1;"; }
sweep() { : > "$tmp/jira"; : > "$tmp/gh"; routine_ticket_sweep live "$1" 2>/dev/null; }

ticket FXA-1 new agent-routine; r="$(run 1 FXA-1)"; sweep $NOW
check "a merge: the approver is the assignee (a bot is not), and the ticket is Done" "FXA-1 assignee dev-a@example.com|FXA-1 Done|done" "$(paste -sd'|' "$tmp/jira")|$(end "$r")"
sweep $((NOW + 9000)); check "an ended ticket is not read again" "0" "$(wc -l < "$tmp/gh" | tr -d ' ')"

ticket FXA-2 new agent-routine; echo CLOSED > "$tmp/pr2"; r="$(run 2 FXA-2)"; sweep $NOW
check "a close with no merge leaves the ticket as it is" "|-" "$(cat "$tmp/jira")|$(end "$r")"
echo MERGED > "$tmp/pr2"; sweep $((NOW + 600))
check "a closed PR that a person reopens and merges ends the ticket" "FXA-2 Done|done" "$(tail -1 "$tmp/jira")|$(end "$r")"
db_exec "DELETE FROM routine_runs;"
r="$(run 4 FXA-2)"; sweep $NOW; check "an open PR changes nothing" "|-|1" "$(cat "$tmp/jira")|$(end "$r")|$(wc -l < "$tmp/gh" | tr -d ' ')"
sweep $((NOW + 60)); check "an open PR is read once in 10 min" "0" "$(wc -l < "$tmp/gh" | tr -d ' ')"

ticket FXA-3 new other; r="$(run 1 FXA-3)"; sweep $NOW
check "a ticket the routine did not file does not change" "|done" "$(cat "$tmp/jira")|$(end "$r")"
ticket FXA-4 done agent-routine; r="$(run 1 FXA-4)"; sweep $NOW
check "a ticket a person closed does not change" "|done" "$(cat "$tmp/jira")|$(end "$r")"

ticket FXA-5 new agent-routine; echo '{"jira":"FXA-5"}' > "$tmp/agent-x1.json"
r="$(run 1 "" '{"mozilla/fxa":{"start":null,"head":"abc"}}')"; sweep $NOW
check "a run from before heads.ticket uses its session's ticket, and keeps its heads" "FXA-5 Done|done|abc" \
  "$(tail -1 "$tmp/jira")|$(end "$r")|$(db_value "SELECT heads FROM routine_runs WHERE id = $r;" | jq -r '."mozilla/fxa".head')"

ticket FXA-6 new agent-routine; r="$(run 1 FXA-6)"; JIRA_FAILS=1
for i in 0 1 2 3; do sweep $((NOW + i * 600)); done
check "a failed transition is tried again" "-|no" "$(end "$r")|$([ -e "$tmp/errs" ] && echo yes || echo no)"
sweep $((NOW + 2400)); check "after 5 tries it is an operator error" "failed|ticket_not_finished|FXA-6 did not close after $PR/1 merged" "$(end "$r")|$(cat "$tmp/errs")"
JIRA_FAILS=""

ticket FXA-7 new agent-routine; r="$(run 1 FXA-7)"; : > "$tmp/jira"; routine_ticket_sweep dev $NOW
check "the dev bot leaves a live routine's ticket alone" "|-" "$(cat "$tmp/jira")|$(end "$r")"

db_exec "DELETE FROM routine_runs;"; run 1 FXA-8 '{"mozilla/fxa":{"start":null,"head":"abc"}}' >/dev/null; run 1 FXA-8 >/dev/null
_routine_head() { echo def; }
check "a Run now row with only a ticket does not reset the next run's start" "abc" "$(_routine_heads '{"repos":["mozilla/fxa"]}' "$rr" fxa | jq -r '."mozilla/fxa".start')"
exit "$fail"
