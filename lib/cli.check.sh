#!/usr/bin/env bash
# The fxa-agent CLI (cli/src/main.js, api.js, auth.js, config.js, cli.test.js): its own tests, then
# the real CLI against the real dashboard server and the real ctl, with a fake Google and a stand-in for the sign-in proxy.
#   bash lib/cli.check.sh
set -u
node -e 'process.exit(+process.versions.node.split(".")[0] >= 20 ? 0 : 1)' 2>/dev/null || { echo "skip: needs Node 20 or later"; exit 0; }
command -v sqlite3 >/dev/null || { echo "skip: needs sqlite3"; exit 0; }
here="$(cd "$(dirname "$0")" && pwd)"; root="$(dirname "$here")"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
out="$(cd "$root/cli" && node --test test/*.test.js 2>&1)" && echo "ok   the CLI's own tests" || { echo "FAIL the CLI's own tests"; grep -A4 "^not ok\|^✖" <<< "$out" | head -40; }
[ -z "$(node -p 'const p = require(process.argv[1]); Object.keys({...p.dependencies, ...p.devDependencies}).join()' "$root/cli/package.json")" ] && echo "ok   the CLI has no dependency" || echo "FAIL the CLI has a dependency"

export FXA_DB="$tmp/fxa.db" FXA_DB_BACKUP_URI="" FXA_NO_DOTENV=1 FXA_TEAMS_DIR="$tmp/teams" FXA_BOT_ENV="$tmp/bot.env" FXA_LLM_PROXY_DIR="$tmp/proxy" FXA_VM_BACKEND=tart \
  FXA_SESSION_DIR="$tmp/sessions" FXA_FIXME_STATE="$tmp/state" FXA_ERRORS_FILE="$tmp/errors.jsonl" FXA_GCE_PROJECT="" FXA_SESSIONS_PAUSE_URI="" FXA_SESSION_STORE_URI="" FXA_SESSION_BACKUP_URI=""
mkdir -p "$FXA_SESSION_DIR" "$FXA_FIXME_STATE" "$FXA_TEAMS_DIR" "$FXA_LLM_PROXY_DIR/teams" "$tmp/bin"
: > "$FXA_BOT_ENV"; echo '{"teams": {}}' > "$FXA_TEAMS_DIR/index.json"
# GitHub, offline: the branch head of any repo, and each repo is public.
printf '#!/bin/sh\necho 2222222222222222222222222222222222222222\n' > "$tmp/bin/gh"
printf '#!/bin/sh\nprintf 200\n' > "$tmp/bin/curl"; printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/sleep"; chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"
cp "$here/testdata/fxa-team.json" "$FXA_TEAMS_DIR/fxa.json"
( source "$here/config.sh"; source "$here/db.sh"; db_init ) >/dev/null
printf k1 > "$tmp/hmac"
FXA_DASHBOARD_HMAC_FILE="$tmp/hmac" TEAM_ADMINS="admin@example.com" python3 - "$root" "$tmp" <<'PY'
import base64, json, os, subprocess, sys, time, urllib.parse
root, tmp = sys.argv[1], sys.argv[2]
sys.path.insert(0, root + "/dashboard"); import server, testkit
fail = 0
def check(name, want, got):
    global fail
    print(("ok   " if want == got else "FAIL ") + name + ("" if want == got else f": want {want!r} got {got!r}")); fail |= want != got
server.team_record_admins = lambda t: {"lead@example.com"} if t == "fxa" else set()
server.admin_teams = lambda u: ["fxa"] if u == "lead@example.com" else []
who = ["lead@example.com"]
class Proxied(server.Handler):
    # What the sign-in proxy and the gateway do: check the token, then sign its email. And Google's token endpoint.
    def _sign(self, method):
        auth = self.headers.get("Authorization", "")
        if auth.startswith("Bearer "):
            body = auth.split(".")[1]
            for k, v in testkit.sig(json.loads(base64.urlsafe_b64decode(body + "=" * (-len(body) % 4)))["email"], method, self.path.split("?")[0]).items():
                self.headers[k] = v
    def do_GET(self):
        self._sign("GET"); super().do_GET()
    def do_POST(self):
        if self.path == "/token":
            self.rfile.read(int(self.headers["Content-Length"]))
            claims = base64.urlsafe_b64encode(json.dumps({"email": who[0], "exp": time.time() + 3600}).encode()).decode().rstrip("=")
            return self._send(200, json.dumps({"id_token": f"h.{claims}.s"}), "application/json")
        self._sign("POST"); super().do_POST()
base = testkit.start(Proxied)
home = tmp + "/home"; conf = home + "/.config/fxa-agent"; os.makedirs(conf)
json.dump({"server": base, "client_id": "client-1"}, open(conf + "/config.json", "w")); json.dump({"client-1": "refresh-1"}, open(conf + "/credentials.json", "w"))
drive = tmp + "/drive.mjs"
open(drive, "w").write(f"import {{ main }} from {json.dumps('file://' + root + '/cli/src/main.js')};\nprocess.exitCode = await main(process.argv.slice(2), {{ google: {{ token: {json.dumps(base + '/token')} }} }});\n")
def cli(*args, stdin=None):
    r = subprocess.run(["node", drive, *args], input=stdin, capture_output=True, text=True, env={"PATH": os.environ["PATH"], "HOME": home, "FXA_AGENT_TOKEN_STORE": "file"}, timeout=90)
    return r.returncode, r.stdout.strip(), r.stderr.strip()
def js(*args):
    c, o, e = cli(*args, "--json")
    try: return c, json.loads(o or e)
    except ValueError: return c, o + e
check("whoami goes through the signature to the admin check", (0, "lead@example.com\nTeams: fxa"), cli("whoami")[:2])
c, d = js("goal", "start", "Fix the test", "--dry-run", "--until", "green", "--rounds", "1", "--max-usd", "2", "--reviewer", "octocat")
check("a dry run with flags is valid on the server, and stores nothing", (0, "green", 1, 2, ["octocat"], []), (c, d["goal"]["until"], d["goal"]["rounds"], d["config"]["max_usd"], d["goal"]["reviewers"], js("goal", "list")[1]["goals"]) if c == 0 else d)
c, g = js("goal", "start", "Fix the \"flaky\" test; $(id)", "--idempotency-key", "retry-key-1")
check("a goal starts queued, with the signed person as its asker and the text as it is", (0, "queued", "lead@example.com", "Fix the \"flaky\" test; $(id)"), (c, g.get("state"), g.get("asker"), g.get("text")) if c == 0 else g)
check("the same key answers the same goal", g["id"], js("goal", "start", "Fix the \"flaky\" test; $(id)", "--idempotency-key", "retry-key-1")[1].get("id"))
check("list, show and log read it, and a diff says that there is none yet", (0, g["id"], 0, 0, True),
      (*cli("goal", "list", "-q")[:2], cli("goal", "show", g["id"])[0], cli("goal", "log", g["id"])[0], "there is no diff" in cli("goal", "diff", g["id"])[2]))
check("the server names the bad field", (1, True), (lambda r: (r[0], "base" in r[2]))(cli("goal", "start", "x", "--base", "release")))
check("stop, and then watch ends with 6", (0, 6), (cli("goal", "stop", g["id"])[0], cli("goal", "watch", g["id"])[0]))
who[0] = "nobody@example.com"
check("a person who is no admin of the team gets 4 on a start and a list", (4, 4), (cli("goal", "start", "x", "--team", "fxa")[0], cli("goal", "list", "--team", "fxa")[0]))
check("and cannot tell whether the goal is there", True, "admin" in cli("goal", "show", g["id"])[2] or "not found" in cli("goal", "show", g["id"])[2])
sys.exit(fail)
PY
