#!/usr/bin/env bash
# Offline check of the two tiers of a team record: a team admin (FXA_TEAM_ROLE=team) writes the team's own
# keys at once, and a change to a platform key waits in pending until a platform admin approves it.
#   bash lib/teams-tiers.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
root="$(cd "$(dirname "$0")/.." && pwd -P)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" SANDBOX_ROOT="$root" FXA_TEAMS_DIR="$tmp/cache" FXA_TEAM_ACTOR=owner@example.com FXA_TEAMS_LIVE=0
mkdir -p "$HOME/.ssh"
SESSION_DIR="$tmp/sessions"; mkdir -p "$SESSION_DIR"
source "$root/lib/pipeline.sh"
FXA_TEAMS_URI=""; source "$root/lib/teams.sh"
FXA_DB="$tmp/fxa.db"; source "$root/lib/db.sh"; source "$root/lib/routines.sh"
ADMIN='"people": [ { "email": "ann@example.com", "slack": "U0ANN00001", "admin": true } ]'
rec() { printf '{ "schema": 1, "name": "%s", "label": "%s", "repos": [ { "slug": "example/%s", "role": "work" } ], "prompts": { "goal_md": "Run make test." }, %s%s }' "$1" "$2" "$1" "$ADMIN" "${3:-}" > "$tmp/$1.json"; echo "$tmp/$1.json"; }
team() { FXA_TEAM_ROLE=team FXA_TEAM_ACTOR=ann@example.com "$@"; }
R="$FXA_TEAMS_DIR"
edit() { jq "$2" "$R/$1.json" > "$tmp/$1.edit.json"; echo "$tmp/$1.edit.json"; }

check "a team admin's new team is a draft with its repos in pending, and none live" "0|draft|null|example/tiny" \
  "$(team teams_create "$(rec tiny Tiny)" >/dev/null 2>&1; echo $?)|$(jq -r '.status // "draft"' "$R/tiny.json")|$(jq -c .repos "$R/tiny.json")|$(jq -r '.pending.repos[0].slug' "$R/tiny.json")"
check "a team that waits for approval loads nothing, and its test is refused" "1|1" \
  "$(_TEAMS_PY env "$R/tiny.json" tiny 2>&1 | grep -c 'waits for a platform admin')|$(teams_test tiny 2>&1 | grep -c 'waits for a platform admin')"
check "a team that waits is on the profile list with the repos it asks for, and in the index with its pending keys" "example/tiny|true|[\"repos\"]" \
  "$(teams_waiting_json tiny | jq -r '.repos[0].slug + "|" + (.waits | tostring)')|$(jq -c .teams.tiny.pending "$R/index.json")"
check "a new team with no team admin is refused for a team admin" "1" \
  "$(ADMIN='"people": []' ; team teams_create "$(rec lone Lone)" 2>&1 | grep -c 'needs at least one team admin')"
check "a team admin cannot take the name of a folder in profiles/" "1|no" \
  "$(team teams_create "$(rec merino Merino)" 2>&1 | grep -c 'the name merino is taken')|$([ -e "$R/merino.json" ] && echo yes || echo no)"
check "a team admin cannot approve" "1|example/tiny" \
  "$(team teams_approve tiny 2>&1 | grep -c 'only a platform admin')|$(jq -r '.pending.repos[0].slug' "$R/tiny.json")"
check "a platform admin's approval puts the pending values in place, with an audit row" "0|example/tiny|null|repos" \
  "$(teams_approve tiny >/dev/null 2>&1; echo $?)|$(jq -r '.repos[0].slug' "$R/tiny.json")|$(jq -c .pending "$R/tiny.json")|$(db_value "SELECT changed FROM team_audit WHERE team = 'tiny' AND action = 'approve';")"

check "a team admin's change to a team key applies at once" "0|Tiny Two|null" \
  "$(team teams_set tiny "$(edit tiny '.label = "Tiny Two" | .pr = {title_key: true}')" >/dev/null 2>&1; echo $?)|$(jq -r .label "$R/tiny.json")|$(jq -c .pending "$R/tiny.json")"
check "a team admin's change to a platform key waits in pending, and the live value stays" "0|null|[\"api.example.org\"]|Three" \
  "$(team teams_set tiny "$(edit tiny '.egress = {approved: ["api.example.org"]} | .label = "Three"')" >/dev/null 2>&1; echo $?)|$(jq -c .egress "$R/tiny.json")|$(jq -c .pending.egress.approved "$R/tiny.json")|$(jq -r .label "$R/tiny.json")"
check "a later write of the stored record keeps what waits" "0|[\"api.example.org\"]|Four" \
  "$(team teams_set tiny "$(edit tiny '.label = "Four"')" >/dev/null 2>&1; echo $?)|$(jq -c .pending.egress.approved "$R/tiny.json")|$(jq -r .label "$R/tiny.json")"
check "a team admin cannot write pending values into place" "null" \
  "$(team teams_set tiny "$(edit tiny '.egress = .pending.egress | del(.pending)')" >/dev/null 2>&1; jq -c .egress "$R/tiny.json")"
check "the Jira project waits, and the done status applies" "null|TINY|Closed" \
  "$(team teams_set tiny "$(edit tiny '.jira = {project: "TINY", done_status: "Closed"}')" >/dev/null 2>&1; jq -r '.jira.project // "null"' "$R/tiny.json")|$(jq -r .pending.jira.project "$R/tiny.json")|$(jq -r .jira.done_status "$R/tiny.json")"
check "a write that removes the last team admin is refused" "1|true" \
  "$(team teams_set tiny "$(edit tiny '.people = []')" 2>&1 | grep -c 'needs at least one team admin')|$(jq -r '.people[0].admin' "$R/tiny.json")"
check "a write that takes the change back drops it from pending" "jira" \
  "$(team teams_set tiny "$(edit tiny 'del(.pending.egress)')" >/dev/null 2>&1; jq -r '.pending | keys | join(",")' "$R/tiny.json")"
check "a reject drops what waits and changes nothing live" "0|null|null" \
  "$(teams_approve tiny --reject >/dev/null 2>&1; echo $?)|$(jq -c .pending "$R/tiny.json")|$(jq -r '.jira.project // "null"' "$R/tiny.json")"

# An active team: the approved values stay live while a change waits, and an approval asks for a new test.
gen() { cat "$R/$1.gen"; }
gen tiny > "$R/tiny.tested"; teams_status tiny active >/dev/null 2>&1
check "an active team stays active while a platform change waits" "0|active|example/more" \
  "$(team teams_set tiny "$(edit tiny '.repos += [{slug: "example/more", role: "dep"}]')" >/dev/null 2>&1; echo $?)|$(jq -r .status "$R/tiny.json")|$(jq -r '.pending.repos[1].slug' "$R/tiny.json")"
check "an approved change to a key a runner reads puts the team in draft for a new test" "draft|example/more" \
  "$(teams_approve tiny >/dev/null 2>&1; jq -r .status "$R/tiny.json")|$(jq -r '.repos[1].slug' "$R/tiny.json")"
check "a platform admin's own write needs no approval" "0|[\"api.example.org\"]|null" \
  "$(teams_set tiny "$(edit tiny '.egress = {approved: ["api.example.org"]}')" >/dev/null 2>&1; echo $?)|$(jq -c .egress.approved "$R/tiny.json")|$(jq -c .pending "$R/tiny.json")"
# Restore: an old generation of this team comes back as a new save, under the same rules.
OLD="$tmp"; _teams_old() { cp "$OLD/old-$2.json" "$3" 2>/dev/null; }   # not $tmp: teams_restore has a local of that name
g="$(gen tiny)"; cp "$R/tiny.json" "$tmp/old-$g.json"
teams_set tiny "$(edit tiny '.label = "Later" | .mcp = ["github"]')" >/dev/null 2>&1
check "a platform admin's restore puts back every key of that generation, and keeps the status" "0|Four|null|draft|generation $g" \
  "$(teams_restore tiny "$g" >/dev/null 2>&1; echo $?)|$(jq -r .label "$R/tiny.json")|$(jq -c .mcp "$R/tiny.json")|$(jq -r .status "$R/tiny.json")|$(db_value "SELECT changed FROM team_audit WHERE team = 'tiny' AND action = 'restore';")"
teams_set tiny "$(edit tiny '.label = "Later" | .mcp = ["github"]')" >/dev/null 2>&1
check "a team admin's restore puts back the team's keys, and the platform keys wait" "0|Four|[\"github\"]|true" \
  "$(team teams_restore tiny "$g" >/dev/null 2>&1; echo $?)|$(jq -r .label "$R/tiny.json")|$(jq -c .mcp "$R/tiny.json")|$(jq -c '.pending | has("mcp")' "$R/tiny.json")"
check "a generation that is not this team's is refused" "1|1" \
  "$(teams_restore tiny 999 2>&1 | grep -c 'is not a version of team tiny')|$(cp "$tmp/old-$g.json" "$tmp/old-1.json"; teams_create "$(rec other Other)" >/dev/null 2>&1; teams_restore other "$g" 2>&1 | grep -c 'is not a version of team other')"
teams_approve tiny --reject >/dev/null 2>&1

check "pending takes only platform keys" "1" \
  "$(teams_set tiny "$(edit tiny '.pending = {label: "x"}')" 2>&1 | grep -c 'pending holds only platform keys')"
check "a pending value must be valid as the live value" "1" \
  "$(teams_set tiny "$(edit tiny '.pending = {mcp: ["Not Valid"]}')" 2>&1 | grep -c 'pending: mcp')"

[ "$fail" = 0 ] && echo "all checks pass"; exit "$fail"
