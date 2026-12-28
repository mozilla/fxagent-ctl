#!/usr/bin/env bash
# Offline check that FXA_FAKE_JIRA=1 sends every Jira call of the controller to fake-jira/acli and never to
# the real acli or the REST API, and that a session's draft files, finds duplicates and undoes against it.
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
command -v jq >/dev/null && command -v python3 >/dev/null || { echo "skip: needs jq and python3"; exit 0; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
root="$(cd "$(dirname "$0")/../.." && pwd)"
mkdir "$tmp/real"; printf '#!/bin/sh\necho "$*" >> %s/real.log\necho "{}"\n' "$tmp" > "$tmp/real/acli"; chmod +x "$tmp/real/acli"
export PATH="$tmp/real:$PATH" HOME="$tmp"
_retry() { "$@"; }
source "$root/lib/config.sh" >/dev/null 2>&1 || true
source "$root/lib/jira.sh"
SCRIPT_DIR="$root"
entry="$(sed -n '/^if \[ "${FXA_FAKE_JIRA:-}" = 1 \]; then/,/^fi/p' "$root/fxa-sandbox-ctl")"
eval "$entry"
check "without the switch, acli is the real one" "$tmp/real/acli" "$(type -P acli)"
FXA_FAKE_JIRA=1; eval "$entry"
check "with the switch, acli is the fake and its store is under HOME" "$root/skills/fxa-ctl-dev/fake-jira/acli|$tmp/.fxa-fake-jira" "$(type -P acli)|$FAKE_JIRA_DIR"
PIPE_JIRA_BASIC='bot@serviceaccount.atlassian.com:tok'
check "a service-account login still takes the acli path, and REST goes nowhere real" "no|http://127.0.0.1:9" \
  "$(_jira_sa && echo yes || echo no)|$(_jira_api)"

# The session's draft, file, duplicate search and undo, against the fake.
eval "$(sed -n '/^_session_jira_project() {/,/^}/p' "$root/lib/session.sh")"
eval "$(sed -n '/^_SESSION_JIRA_DRAFTS_MAX=/,/^# session_review_ack/p' "$root/lib/session.sh" | sed '$d')"
SESSION_DIR="$tmp" FXA_JIRA_DRAFTS=1 PIPE_PROFILE=fxa
session_exists() { true; }
session_get() { jq -r --arg f "$2" '.[$f] // empty' "$tmp/$1.json" 2>/dev/null; }
session_set() { [ -f "$tmp/$1.json" ] || echo '{}' > "$tmp/$1.json"; jq --arg k "$2" --arg v "$3" '.[$k] = $v' "$tmp/$1.json" > "$tmp/s" && mv "$tmp/s" "$tmp/$1.json"; }
_session_history_add() { :; }
errors_record() { :; }
good='{"type":"Bug","summary":"Sign-in times out on slow networks","description":"The auth client waits 5 s."}'
sha="$(printf '%s' "$good" | session_jira_draft agent-a1 --stdin | jq -r .sha)"
new="$(session_jira_file agent-a1 "$sha" U1 'Pat Doe' pat@example.com --fixme)"
check "a filed draft gets a fake key, with its labels and the trailer" "FXA-90001|agent-session,ai-fixme|Filed from Slack by Pat Doe." \
  "$new|$(acli jira workitem view FXA-90001 --json | jq -r '.fields.labels | join(",")')|$(acli jira workitem view FXA-90001 --json | jq -r '.fields.description' | tail -1)"
check "the pipeline's label read comes from the store, and any other REST call still fails" "yes|no|1" \
  "$(jira_has_label FXA-90001 ai-fixme && echo yes || echo no)|$(jira_has_label FXA-90001 nope && echo yes || echo no)|$(_jira_rest GET /rest/api/3/myself >/dev/null 2>&1; echo $(( $? != 0 )))"
check "a search reads the key and the labels a scope leaves out" "FXA-90001||" \
  "$(for q in 'labels NOT IN ("security", "hackerone")) AND key = FXA-90001' 'labels NOT IN ("security")) AND key = FXA-9000' 'labels NOT IN ("ai-fixme")) AND key = FXA-90001'; do
    acli jira workitem search --jql "project = FXA AND (labels IS EMPTY OR $q" --json | jq -r '[.[].key] | join(",")'; done | paste -sd'|' -)"
check "the next draft lists it as a likely duplicate" "FXA-90001" \
  "$(printf '%s' '{"type":"Task","summary":"Slow networks break sign-in","description":"x"}' | session_jira_draft agent-a2 --stdin | jq -r '.dups[0].key')"
check "undo closes it as Cancelled, a status FxA's Jira has, and the next search leaves it out" "0|Cancelled|0" \
  "$(session_jira_undo agent-a1 FXA-90001 Pat >/dev/null 2>&1; echo $?)|$(acli jira workitem view FXA-90001 --json | jq -r '.fields.status.name')|$(acli jira workitem search --jql 'project = FXA AND summary ~ "sign"' --json | jq length)"
f="$(acli jira workitem create --project FXA --type Task --summary t --label agent-routine --json | jq -r .key)"
acli jira workitem edit -k "$f" --assignee dev-a@example.com -y; acli jira workitem transition --key "$f" --status Done -y
check "the store keeps an assignee, and Done is in the done category" "dev-a@example.com|done" \
  "$(acli jira workitem view "$f" --json | jq -r '"\(.fields.assignee.displayName)|\(.fields.status.statusCategory.key)"')"
# Routine filing: the second run finds the first run's ticket in the store. curl is a stub that logs.
curl() { echo "curl $*" >> "$tmp/real.log"; return 7; }
source "$root/lib/routines.sh"
errors_record() { :; }; PIPE_JIRA_PROJECT=FXA PIPE_JIRA_SITE=https://jira.example.com
printf '```fxa-findings\n[{"severity": "HIGH", "title": "Back is blank", "file": "a/b.ts:3", "symbol": "s"}]\n```\n' > "$tmp/r.md"
qa='{"name": "QA", "template": "qa-explore", "repos": ["a/b"]}'
one="$(_routine_file_findings 1 "$tmp/r.md" "$qa" | sed -n 2p)"; k="$(sed -n 's/^Filed \(FXA-[0-9]*\) .*/\1/p' <<< "$one")"
code() { _jira_rest GET "/rest/api/3/issue/$1?fields=summary" -o /dev/null -w '%{http_code}'; }
# Two comments: the first run gave no screenshot, and the second run found the bug again.
check "a routine files a ticket, its next run finds it and comments, and a lookup tells a ticket from none" \
  "Filed $k (HIGH): https://jira.example.com/browse/$k|Found again: $k (HIGH), still open (To Do): https://jira.example.com/browse/$k|2|200|404" \
  "$one|$(_routine_file_findings 2 "$tmp/r.md" "$qa" | sed -n 2p)|$(_jira_rest GET "/rest/api/3/issue/$k" | jq '.fields.comment.comments | length')|$(code "$k")|$(code FXA-1)"
acli jira workitem transition --key "$k" --status Done -y
check "a bug that a QA run finds again after its ticket closed gets a new ticket" "Filed FXA-${k#FXA-}+1 (HIGH), because $k is closed (Done) and the bug still occurs" \
  "$(_routine_file_findings 3 "$tmp/r.md" "$qa" | sed -n 2p | sed "s/^Filed FXA-$((${k#FXA-} + 1)) /Filed FXA-${k#FXA-}+1 /;s/: https.*//")"
unset -f curl
check "neither the real acli nor curl ever ran" "no" "$([ -s "$tmp/real.log" ] && echo yes || echo no)"
# vm.sh dev turns the fake on unless FXA_DEV_REAL_JIRA=1: the dev bot shares live's Jira login.
dev="$(grep -F 'FXA_DEV_REAL_JIRA:-' "$root/skills/fxa-manager/vm.sh")"
check "vm.sh dev gives the dev controller the fake by default, and the real Jira only on request" "1|0" \
  "$(unset FXA_DEV_REAL_JIRA; eval "$dev" | grep -c FXA_FAKE_JIRA=1)|$(FXA_DEV_REAL_JIRA=1; eval "$dev" | grep -c FXA_FAKE_JIRA=1)"
exit "$fail"
