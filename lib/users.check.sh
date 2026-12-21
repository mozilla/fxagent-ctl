#!/usr/bin/env bash
# Offline check of the users table (lib/users.py, cmd_users): backfill reports conflicts and adds only clean users,
# only a platform admin writes, each change is audited, and disabling a user stops the sessions they own.
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
root="$(cd "$(dirname "$0")/.." && pwd -P)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
export FXA_DB="$tmp/fxa.db" FXA_TEAMS_DIR="$tmp/teams"; mkdir -p "$FXA_TEAMS_DIR"
for f in "$root"/lib/db/[0-9][0-9][0-9]-*.sql; do sqlite3 "$FXA_DB" < "$f"; n="${f##*/}"; done
sqlite3 "$FXA_DB" "PRAGMA user_version = $((10#${n:0:3}));"
cat > "$FXA_TEAMS_DIR/one.json" <<'EOF'
{ "schema": 1, "name": "one", "people": [ { "email": "A@example.com", "slack": "UAAAAAAA1", "github": "aa", "admin": true },
  { "email": "two@example.com", "slack": "UTWO00001" }, { "email": "dup@example.com", "slack": "USAME0001" } ],
  "access": { "users": [ "UBARE0001" ] } }
EOF
cat > "$FXA_TEAMS_DIR/two.json" <<'EOF'
{ "schema": 1, "name": "two", "people": [ { "email": "a@example.com", "slack": "UAAAAAAA1", "start": true },
  { "email": "two@example.com", "slack": "UTWO00002" }, { "email": "dup2@example.com", "slack": "USAME0001" } ] }
EOF
py() { python3 -I "$root/lib/users.py" "$@"; }
# A row with no email takes the email Slack has for its Slack user.
sqlite3 "$FXA_DB" "INSERT INTO slack_users (env, id, name, handle, email, at) VALUES ('live', 'UBARE0001', 'Bare', 'bare', 'Bare@example.com', 1);"
check "a bare Slack user becomes a user by the email Slack gives it" '{"slack":"UBARE0001"}|[]' \
  "$(py backfill "$FXA_TEAMS_DIR" | jq -c '.add["bare@example.com"], .bare_slack' | paste -sd'|' -)"
sqlite3 "$FXA_DB" "DELETE FROM slack_users;"
# The dev bot's workspace lists UTWO00002, so two@ has one live and one dev Slack user, which is no conflict.
sqlite3 "$FXA_DB" "INSERT INTO slack_users (env, id, name, handle, email, at) VALUES ('dev', 'UTWO00002', 'Two', 'two', 'two@example.com', 1);"
b="$(py backfill "$FXA_TEAMS_DIR")"
check "a dev workspace Slack user goes to slack_dev" '{"slack":"UTWO00001","slack_dev":"UTWO00002"}' "$(jq -c '.add["two@example.com"]' <<< "$b")"
sqlite3 "$FXA_DB" "DELETE FROM slack_users;"
b="$(py backfill "$FXA_TEAMS_DIR")"
check "a dry run adds the clean user and lists the conflicts and bare Slack users, and writes nothing" \
  '["a@example.com"]|2|["UBARE0001"]|0' \
  "$(jq -c '.add | keys' <<< "$b")|$(jq '.conflicts | length' <<< "$b")|$(jq -c .bare_slack <<< "$b")|$(sqlite3 "$FXA_DB" 'SELECT count(*) FROM users')"
check "an email with two Slack users is a conflict, as is one Slack user on two emails" 'two@example.com|USAME0001' \
  "$(jq -r '.conflicts[] | select(.email) | .email' <<< "$b")|$(jq -r '.conflicts[] | select(.emails) | .value' <<< "$b")"
FXA_TEAM_ACTOR=boss@example.com py backfill "$FXA_TEAMS_DIR" --write >/dev/null
check "--write adds the clean user with its Slack user and GitHub login, audited" "a@example.com|UAAAAAAA1|aa|1" \
  "$(sqlite3 "$FXA_DB" "SELECT email, slack, github FROM users" | tr '|' '|')|$(sqlite3 "$FXA_DB" "SELECT count(*) FROM user_audit WHERE field = 'created' AND actor = 'boss@example.com'")"
echo '{"status": "disabled"}' > "$tmp/off.json"
check "a team admin cannot change a user" "1" "$(FXA_TEAM_ROLE=team py set a@example.com "$tmp/off.json" >/dev/null 2>&1; echo $?)"
echo '{"slack": "UAAAAAAA1"}' > "$tmp/same.json"
check "two users cannot share a Slack user" "ERROR: another user has that Slack user or GitHub login" "$(py set z@example.com "$tmp/same.json" 2>&1)"
echo '{"roles": ["platform_admin"]}' > "$tmp/pa.json"
check "a user has no global role: platform admin comes from TEAM_ADMINS" "1" "$(py set a@example.com "$tmp/pa.json" >/dev/null 2>&1; echo $?)"
check "list joins each user with their team roles" '{"one":["admin"],"two":["start"]}|true' \
  "$(py list "$FXA_TEAMS_DIR" | jq -c '.[] | select(.email == "a@example.com") | .teams, .known' | paste -sd'|' -)"
# cmd_users set: a disabled user's live sessions stop, and the index loses their roles.
out="$( SANDBOX_ROOT="$root" HOME="$tmp"; source "$root/lib/config.sh" 2>/dev/null; source "$root/lib/db.sh"; source "$root/lib/teams.sh"
  _session_records() { printf '%s\n' '{"key":"agent-1","owner":"UAAAAAAA1","state":"active"}' '{"key":"agent-2","owner":"UAAAAAAA1","state":"stopped"}' '{"key":"agent-3","owner":"UOTHER001","state":"active"}'; }
  session_stop() { echo "stop $1 $2" >> "$tmp/stops"; }
  teams_index() { echo indexed >> "$tmp/stops"; }
  cmd_users set a@example.com "$tmp/off.json" )"
check "disabling a user rebuilds the index and stops only their live sessions" "indexed,stop agent-1 user disabled|saved a@example.com,stopped agent-1" \
  "$(paste -sd, "$tmp/stops")|$(paste -sd, - <<< "$out")"
check "the change is audited with the old and new value" "status|active|disabled" "$(sqlite3 "$FXA_DB" "SELECT field, old, new FROM user_audit WHERE field = 'status'")"
exit "$fail"
