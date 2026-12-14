#!/usr/bin/env bash
# Offline check for FxA as a team record: it loads under both names with FxA's own host names.
#   bash lib/fxa-record.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
root="$(cd "$(dirname "$0")/.." && pwd -P)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
T="$tmp/teams"; mkdir -p "$T" "$tmp/home" "$tmp/empty"; cp "$root/lib/testdata/fxa-team.json" "$T/fxa.json"
# profile env, as a host with a cached fxa record: [<pipeline>]
penv() { ( cd "$root" && env HOME="$tmp/home" FXA_TEAMS_DIR="$T" FXA_DB="$tmp/fxa.db" FXA_GCE_PROJECT=p1 FXA_VM_BACKEND=tart \
  ./fxa-sandbox-ctl ${1:+--pipeline "$1"} profile env 2>&1 ); }
get() { sed -n "s/^$1=//p" | tr -d '"'; }
on="$(penv fxa-ai-fixme)"
for p in fxa ""; do
  check "--pipeline ${p:-(none)} loads the same settings as fxa-ai-fixme" "" "$(diff <(echo "$on") <(penv "$p") | grep '^[<>]' | grep -v ' PIPE_NAME=')"
done
check "the record loads under the old name, state dir and URIs" \
  "fxa-ai-fixme|fxa|$tmp/home/.claude/state/fxa-ai-fixme|gs://p1-fxa-ai-fixme/fxa-ai-fixme/PAUSED|gs://p1-fxa-ai-fixme/fxa-ai-fixme/state|gce" \
  "$(get PIPE_NAME <<< "$on")|$(get PIPE_PROFILE <<< "$on")|$(get PIPE_STATE_DIR <<< "$on")|$(get PIPE_PAUSE_URI <<< "$on")|$(get PIPE_STATE_URI <<< "$on")|$(get PIPE_VM_BACKEND <<< "$on")"
check "the pipeline settings come from the record" "mozilla/fxa|ai-fixme|coderabbit|extract=Bad credentials|1|225|^FxA Sprint |8|40" \
  "$(for k in PIPE_REPO_SLUG PIPE_LABEL_PREFIX PIPE_PR_LABELS PIPE_INFRA_CHECKS PIPE_SQUASH_REBASE PIPE_JIRA_BOARD PIPE_JIRA_SPRINT_MATCH PIPE_MAX_LAUNCHES_GCE PIPE_MAX_LAUNCHES_PER_DAY; do get "$k" <<< "$on"; done | paste -sd'|' -)"
check "the timer is still fxa-pass.timer" "fxa-pass.timer" "$(get timer_unit <<< "$on")"
jq '.repos += [{slug: "mozilla/ecosystem-platform", role: "work", path: "/home/agent/ecosystem-platform", base: "master"}]' "$T/fxa.json" > "$tmp/two.json"
check "a second repo keeps FxA's main repo, host names and stack" "mozilla/fxa|$tmp/home/.claude/state/fxa-ai-fixme|/home/agent/fxa" \
  "$(mkdir "$tmp/t2"; cp "$tmp/two.json" "$tmp/t2/fxa.json"; T="$tmp/t2"; o="$(penv fxa)"; for k in PIPE_REPO_SLUG PIPE_STATE_DIR PIPE_STACK_DIR; do get "$k" <<< "$o"; done | paste -sd'|' -)"
check "a blank PIPE_PAUSE_URI stays blank" "" "$(PIPE_PAUSE_URI= penv | get PIPE_PAUSE_URI)"
PIPE_JIRA_BASIC=bot@example.com:tok-q7 penv > "$tmp/sec"
check "a secret prints only set or unset" "PIPE_JIRA_BASIC=set|0" "$(grep '^PIPE_JIRA_BASIC=' "$tmp/sec")|$(grep -c 'tok-q7' "$tmp/sec")"
# A blank FXA_TEAMS_URI turns the store off; a blank FXA_GCE_PROJECT does not, as .env fills a blank value.
nocache() { ( cd "$root" && env HOME="$tmp/home" FXA_TEAMS_DIR="$tmp/empty" FXA_DB="$tmp/fxa.db" FXA_GCE_PROJECT=p1 FXA_TEAMS_URI= FXA_VM_BACKEND=tart ./fxa-sandbox-ctl "$@" 2>&1; echo "rc=$?" ); }
out="$(nocache profile env)"
check "with no cached record, the load stops and names profile sync" "1|rc=1" \
  "$(grep -c "ERROR: no FxA team record in $tmp/empty; run fxa-sandbox-ctl profile sync" <<< "$out")|$(tail -1 <<< "$out")"
check "profile sync still runs on that host, so the error can be fixed" "rc=0" "$(nocache profile sync | tail -1)"

[ "$fail" = 0 ] && echo "all checks pass"; exit "$fail"
