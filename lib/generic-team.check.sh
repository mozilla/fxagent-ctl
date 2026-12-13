#!/usr/bin/env bash
# Offline check that a team which is not FxA gets no FxA behavior: no FxA stack start, its own Jira keys
# and site, and no FxA infra check.
#   bash lib/generic-team.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
root="$(cd "$(dirname "$0")/.." && pwd -P)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
eval "$(sed -n '/^_session_wants_stack() {/,/^}/p; /^session_pr_status() {/,/^}/p' "$root/lib/session.sh")"
eval "$(sed -n '/^pr_card() {/,/^}/p' "$root/lib/github.sh")"
_MEMORY_SLUG='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'; eval "$(sed -n '/^memory_profile_slugs() {/,/^}/p' "$root/lib/memory.sh")"

SESSION_DIR="$tmp"; echo "take a screenshot of the page" > "$tmp/k.prompt.md"
check "a request about a page starts the FxA stack for FxA, and not for a team with no FxA stack" "0|1" \
  "$(_session_wants_stack k; echo $?)|$(PIPE_NO_STACK=1 _session_wants_stack k; echo $?)"

PR='{"number": 7, "title": "fix(suggest): PY-12 a title", "url": "https://github.com/example/py/pull/7", "state": "OPEN", "isDraft": true, "author": {"login": "app/x"},
  "latestReviews": [], "statusCheckRollup": [{"name": "extract", "conclusion": "FAILURE", "detailsUrl": "https://example.com/1"}], "headRefName": "agent", "headRefOid": "abc", "body": "See FXA-9.", "reviewRequests": []}'
gh() { printf '%s' "$PR"; }
session_get() { echo "https://github.com/example/py/pull/7"; }
check "a team's PR card and status find the team's own Jira key before FxA's" "PY-12|PY-12" \
  "$(PIPE_REPO_SLUG=example/py PIPE_JIRA_PROJECT=PY pr_card https://github.com/example/py/pull/7 | jq -r .jira)|$(PIPE_PROFILE=py PIPE_JIRA_PROJECT=PY session_pr_status k | jq -r .jira)"
check "a team with no Jira project still finds an FXA key" "FXA-9" "$(PIPE_REPO_SLUG=example/py pr_card https://github.com/example/py/pull/7 | jq -r .jira)"
check "FxA's infra check is infra only for FxA, and a team's own list wins" '["extract"]|[]|["extract"]' \
  "$(PIPE_PROFILE=fxa session_pr_status k | jq -c .infra)|$(PIPE_PROFILE=py session_pr_status k | jq -c .infra)|$(PIPE_PROFILE=py PIPE_INFRA_CHECKS='extract=x' session_pr_status k | jq -c .infra)"

[ "$fail" = 0 ] && echo "all checks pass"; exit "$fail"
