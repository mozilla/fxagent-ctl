#!/usr/bin/env bash
# Offline check of a QA finding that matches a ticket: a new linked ticket when that one is closed as done, once, and
# none when it is open, closed by a person's decision, restricted or not readable. The tickets are in the fake Jira's store.
#   bash lib/routine-closed.check.sh
source "$(dirname "$0")/session-check-head.sh"
command -v sqlite3 >/dev/null || { echo "skip: needs sqlite3"; exit 0; }
here="$(cd "$(dirname "$0")" && pwd)"; root="$(cd "$here/.." && pwd)"
export FXA_DB="$tmp/fxa.db" FXA_DB_BACKUP_URI="" FXA_FAKE_JIRA=1 FAKE_JIRA_DIR="$tmp/jira" PATH="$root/skills/fxa-ctl-dev/fake-jira:$PATH"
source "$here/db.sh"; source "$here/jira.sh"; source "$here/routines.sh"
errors_record() { :; }
PIPE_JIRA_PROJECT=FXA PIPE_JIRA_SITE=https://jira.example.com PIPE_JIRA_BASIC=bot@example.com:tok
_session_sh() { printf '\x89PNG\r\n\x1a\nAAAA'; }
cfg='{"name": "QA", "template": "qa-explore", "repos": ["a/b"]}'
J="$tmp/jira"
# ticket <n> <status> [resolution] [security]   A person's ticket in the store.
ticket() { mkdir -p "$J"; jq -n --arg k "FXA-$1" --arg s "$2" --arg r "${3:-}" --arg x "${4:-}" '{key: $k, project: "FXA", type: "Bug", summary: "old", description: "", status: $s, labels: [], comments: []}
  + (if $r == "" then {} else {resolution: $r} end) + (if $x == "" then {} else {security: $x} end)' > "$J/FXA-$1.json"; }
set_() { jq "$2" "$J/$1.json" > "$tmp/x" && mv "$tmp/x" "$J/$1.json"; }
# run <findings as JSON> [cfg]   One run; prints the finding lines without the links.
run() {
  python3 - "$1" > "$tmp/r.md" <<'PY'
import json, sys
f = json.loads(sys.argv[1])
for n, i in enumerate(f):
    f[n] = {"severity": "MEDIUM", "title": f"Bug {n}", "file": f"a/f{n}.ts:3", "symbol": f"s{n}", "media": ["a.png"], **i}
print("```fxa-findings\n" + json.dumps(f) + "\n```")
PY
  _routine_file_findings 7 "$tmp/r.md" "${2:-$cfg}" agent-qa01 | sed 1d | sed 's/: https.*//' | paste -sd'~' -; }
new() { rm -rf "$J"; ticket "$@"; }
made() { ls "$J" | grep -c '^FXA-9000'; }
dup='[{"duplicate_of": "FXA-7"}]'
f1="Filed FXA-90001 (MEDIUM), because FXA-7 is closed (Done) and the bug still occurs~Media on FXA-90001: 1 attached."

new 7 Done
check "a match closed as done gets a new ticket with its media" "$f1" "$(run "$dup")"
check "the new ticket names the closed one, both are linked, and the closed one gets no comment or media" "1|FXA-7|FXA-90001|0|0" \
  "$(jq -r .description "$J/FXA-90001.json" | grep -c '^Seen before: FXA-7, closed (Done)')|$(jq -r '.links[]' "$J/FXA-90001.json")|$(jq -r '.links[]' "$J/FXA-7.json")|$(jq '.comments | length' "$J/FXA-7.json")|$(jq '.attachments // [] | length' "$J/FXA-7.json")"
again="Found again: FXA-90001 (MEDIUM), still open (To Do)"
check "next week's run finds the new ticket by its finding id" "$again|1" "$(run "$dup")|$(made)"
check "and by the closed ticket, when the finding id is different" "$again|1" "$(run '[{"duplicate_of": "FXA-7", "symbol": "other"}]')|$(made)"
check "a finding that names the new ticket files nothing" "Already filed: FXA-90001 (MEDIUM), found by the run, still open (To Do)|1" "$(run '[{"duplicate_of": "FXA-90001", "symbol": "third"}]')|$(made)"
set_ FXA-90001 '.status = "Cancelled"'
check "when people cancel the new ticket, no later run files it again" "Already filed: FXA-90001 (MEDIUM), closed (Cancelled, Won't Do), so not filed again|1" "$(run '[{"duplicate_of": "FXA-7", "symbol": "other"}]')|$(made)"
set_ FXA-90001 '.status = "Done"'
check "when the new ticket is done and the bug is back, the next one follows it" "Filed FXA-90002 (MEDIUM), because FXA-90001 is closed (Done) and the bug still occurs~Media on FXA-90002: 1 attached." \
  "$(run '[{"duplicate_of": "FXA-7", "symbol": "other"}]')"
check "and the week after finds that one" "Found again: FXA-90002 (MEDIUM), still open (To Do)|2" "$(run '[{"duplicate_of": "FXA-7", "symbol": "fourth"}]')|$(made)"

new 7 Done
check "two findings of one run with the same closed ticket make one ticket" "1|1" \
  "$(run '[{"duplicate_of": "FXA-7"}, {"duplicate_of": "FXA-7"}]' | grep -c 'Already filed: FXA-90001 (MEDIUM), by this run')|$(made)"
new 7 Done; ticket 8 "QA Verified" Done
check "the new tickets count toward the run's maximum" "1|1" \
  "$(run '[{"duplicate_of": "FXA-7"}, {"duplicate_of": "FXA-8"}]' "$(jq -c '.tickets_most = 1' <<< "$cfg")" | grep -c 'Not filed: 1 more finding(s) over the cap of 1')|$(made)"

for x in "Cancelled|Won't Do" "Cancelled|Completed" "Done|Duplicate" "Done|Cannot Reproduce" "Done|Invalid"; do
  new 7 "${x%|*}" "${x#*|}"
  check "closed as $x is a decision by people" "Already filed: FXA-7 (MEDIUM), closed (${x%|*}, ${x#*|}), so not filed again|0" "$(run "$dup")|$(made)"
done
new 7 "In Progress"
check "an open match stays as it was, with its status" "Already filed: FXA-7 (MEDIUM), found by the run, still open (In Progress)|0|0" "$(run "$dup")|$(made)|$(jq '.comments | length' "$J/FXA-7.json")"

# Restricted, missing and unreadable tickets give the same line, with no key.
no="Not filed: a MEDIUM finding (it matches a ticket that the host cannot read). A team admin can read it in the dashboard History."
new 7 Done "" Secret; check "a restricted closed ticket is not named and nothing is filed" "$no|0" "$(run "$dup")|$(made)"
new 7 "To Do" "" Secret; check "a restricted open ticket gives the same line" "$no|0" "$(run "$dup")|$(made)"
new 9 Done; check "a ticket that Jira does not show gives the same line" "$no|0" "$(run "$dup")|$(made)"
new 7 Done; run "$dup" >/dev/null; set_ FXA-90001 '.security = "Secret"'
check "a new ticket that people restricted later is not named, and is not filed twice" "$no|1" "$(run "$dup")|$(made)"

eval "$(declare -f _jira_rest | sed '1s/_jira_rest/rest_ok/')"
new 7 Done
_jira_rest() { case "$1 $2" in "GET "*security) return 28 ;; esac; rest_ok "$@"; }
check "a status that does not load files nothing" "$no|0" "$(run "$dup")|$(made)"
_jira_rest() { case "$1 $2 $*" in "POST "*/search/jql*fxaafter*) return 28 ;; esac; rest_ok "$@"; }
check "a failed search for an earlier new ticket files nothing" "Not filed: a MEDIUM finding (the Jira search failed)|0" "$(run "$dup")|$(made)"
_jira_rest() { case "$1 $2" in *issueLink) return 22 ;; esac; rest_ok "$@"; }
check "a failed link keeps the ticket, and the report says so" "Filed FXA-90001 (MEDIUM), because FXA-7 is closed (Done) and the bug still occurs; the link between them failed~Media on FXA-90001: 1 attached." "$(run "$dup")"
eval "$(declare -f rest_ok | sed '1s/rest_ok/_jira_rest/')"

new 7 Done
check "another template still files nothing for a match" "Already filed: FXA-7 (MEDIUM), found by the run|0" "$(run "$dup" "$(jq -c '.template = "code-review"' <<< "$cfg")")|$(made)"
[ "$fail" = 0 ] && echo "all checks pass"; exit "$fail"
