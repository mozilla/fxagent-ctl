#!/usr/bin/env bash
# Offline check of the dashboard's /api/users routes: only a platform admin writes a user, the Slack user comes from
# Slack and never the client, a team admin reads only their teams' people, and a disabled user signs in as nobody.
set -u
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/ctl" <<EOF
#!/bin/bash
printf '%s %s\n' "\${FXA_TEAM_ROLE:-platform}" "\$*" >> "$tmp/args"
for a in "\$@"; do [ -f "\$a" ] && cat "\$a" > "$tmp/fields"; done
[ "\$1 \$2" = "users list" ] && echo '[{"email":"a@example.com","roles":["operator"],"teams":{"crew":["admin"],"other":["start"]}},{"email":"b@example.com","roles":[],"teams":{"other":["pr"]}}]'
[ "\$1 \$2" = "profile list" ] && echo '[{"profile":"crew"},{"profile":"other"}]'
[ "\$1 \$2 \$3" = "profile get crew" ] && echo '{"name":"crew","people":[{"email":"crew@example.com","slack":"U1234567","admin":true}]}'
exit 0
EOF
chmod +x "$tmp/ctl"; printf 'k1' > "$tmp/hmac"; mkdir -p "$tmp/teams"
for f in "$(dirname "$0")"/db/[0-9][0-9][0-9]-*.sql; do sqlite3 "$tmp/fxa.db" < "$f"; done
sqlite3 "$tmp/fxa.db" "INSERT INTO users (email, slack, status, at, actor) VALUES ('gone@example.com', 'UGONE0001', 'disabled', 1, 't'), ('known@example.com', 'UKNOWN001', 'active', 1, 't');"
FXA_DB="$tmp/fxa.db" FXA_TEAMS_DIR="$tmp/teams" FXA_DASHBOARD_HMAC_FILE="$tmp/hmac" TEAM_ADMINS="admin@example.com" python3 - "$(dirname "$0")/../dashboard" "$tmp" <<'PY'
import json, os, sys
sys.path.insert(0, sys.argv[1]); import server, testkit
from testkit import sig
tmp = sys.argv[2]
server.CTL = f"{tmp}/ctl"
server.TEAMS = server.Feed("teams", ["profile", "list"], 300, 600)
server.TEAMS.refresh(True)
base = testkit.start(server.Handler)
fail = 0
def check(name, want, got):
    global fail
    print(("ok   " if want == got else "FAIL ") + name + ("" if want == got else f": want {want!r} got {got!r}")); fail |= want != got
def call(method, path, who, body=None):
    st, _, b = testkit.request(base + path, method, json.dumps(body).encode() if body is not None else None, {"Content-Type": "application/json", **sig(who, method, path)})
    return st, json.loads(b or b"null")
def last(): return ([l for l in open(f"{tmp}/args").read().splitlines() if "profile" not in l] or [""])[-1]
A, U = "admin@example.com", "/api/users"
s, b = call("GET", U, A)
check("a platform admin reads every user", (200, 2), (s, len(b)))
s, b = call("GET", U, "crew@example.com")
check("a team admin reads only the people of their teams, with only those teams, and no global roles",
      (200, [{"email": "a@example.com", "roles": [], "teams": {"crew": ["admin"]}}]), (s, b))
check("a person who admins no team cannot read users", 403, call("GET", U, "nobody@example.com")[0])
check("a team admin cannot write a user", 403, call("POST", U + "/x@example.com", "crew@example.com", {"status": "disabled"})[0])
server.slack_lookup = lambda e: ("UNEWUSER1", None)
s, _ = call("POST", U + "/New@Example.com", A, {"name": "New", "slack": "UEVIL0001", "roles": ["operator"]})
check("a new user's Slack user comes from Slack, never from the client", (200, "platform users set new@example.com", {"name": "New", "roles": ["operator"], "slack": "UNEWUSER1"}),
      (s, last().rsplit(" ", 1)[0], json.load(open(f"{tmp}/fields"))))
s, _ = call("POST", U + "/known@example.com", A, {"status": "disabled", "slack": "UEVIL0001"})
check("a known user's change asks Slack nothing and drops a client Slack user", (200, {"status": "disabled"}), (s, json.load(open(f"{tmp}/fields"))))
server.slack_lookup = lambda e: (None, "no user")
check("a new user with no Slack match is refused", 400, call("POST", U + "/none@example.com", A, {})[0])
check("a disabled user signs in as nobody", 401, call("GET", "/api/teams/crew/people", "gone@example.com")[0])
sys.exit(fail)
PY
