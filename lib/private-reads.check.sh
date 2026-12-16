#!/usr/bin/env bash
# Offline check that a narrowed session (history, tail, media, its request and last output in /api/sessions and
# /api/snapshot) reaches only a signed team admin, and that a secret team's sessions, runners, errors and runs do not
# hide: a secret team (jira.secret) only routes tickets.
#   bash lib/private-reads.check.sh
set -u
tmp="$(mktemp -d "${TMPDIR:-/tmp}/private-reads.XXXXXX")"; trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/ctl" <<'SH'
#!/bin/sh
case "$*" in
  *"session history"*) echo '{"turns":["the private turn"]}' ;;
esac
SH
chmod +x "$tmp/ctl"; printf k1 > "$tmp/hmac"; mkdir -p "$tmp/sess/agent-priv01.media" "$tmp/sess/agent-pub001.media"
echo '{"key":"agent-priv01","profile":"privteam","watch_narrow":"1"}' > "$tmp/sess/agent-priv01.json"; echo '{"key":"agent-pub001","profile":"fxa"}' > "$tmp/sess/agent-pub001.json"
mkdir -p "$tmp/teams" "$tmp/sess/agent-sec001.media"; echo '{"teams":{"secteam":{"secret":true,"open":true,"status":"active","queue":true,"jira":"SEC"}}}' > "$tmp/teams/index.json"
mkdir -p "$tmp/state/fxa-ai-fixme" "$tmp/state/secteam"; touch "$tmp/state/fxa-ai-fixme/FXA-1.attempts" "$tmp/state/fxa-ai-fixme/FXA-2.attempts" "$tmp/state/fxa-ai-fixme/FXA-2.secured-noted" "$tmp/state/secteam/SEC-1.attempts"
echo '{"key":"agent-sec001","profile":"secteam"}' > "$tmp/sess/agent-sec001.json"; printf png > "$tmp/sess/agent-sec001.media/a.png"
printf png > "$tmp/sess/agent-priv01.media/a.png"; printf png > "$tmp/sess/agent-pub001.media/a.png"; : > "$tmp/db"
FXA_SESSION_DIR="$tmp/sess" FXA_DASHBOARD_HMAC_FILE="$tmp/hmac" TEAM_ADMINS="admin@example.com" FXA_TEAMS_DIR="$tmp/teams" python3 - "$(dirname "$0")/../dashboard" "$tmp" <<'PY'
import json, sys, time
sys.path.insert(0, sys.argv[1]); import server, testkit
t = sys.argv[2]
server.CTL, server.PIPELINE = t + "/ctl", "test"
server.agent_tail = lambda key: ["the private screen"]
server.STATE_ROOT = t + "/state"
server.fxadb.PATH = t + "/db"
server.fxadb.connect = lambda readonly=False: type("C", (), {"close": lambda self: None})()
rows = [{"key": "agent-priv01", "profile": "privteam", "watch_narrow": "1", "request": "fix the secret", "media": [{"name": "a.png"}], "last_text": "x"},
        {"key": "agent-pub001", "profile": "fxa", "request": "fix the page", "media": [{"name": "a.png"}]}, {"key": "agent-gone01", "deleted": True},
        {"key": "agent-fix001", "profile": "fxa", "fix_pr": "90001", "fix_trigger": "label", "fix_actor": "example-writer", "fix_head_sha": "a" * 40,
         "pr_url": "https://github.com/mozilla/fxa/pull/90001", "branch": "dependabot/x", "request": "Fix the failing checks of #90001"},
        {"key": "agent-rtn001", "profile": "fxa", "routine_run": "7", "request": "review the code"},
        {"key": "agent-nar001", "profile": "fxa", "watch_narrow": "1", "request": "review the auth code", "wrap_reply": "found a hole"},
        {"key": "agent-sec001", "profile": "secteam", "request": "fix the hole"}]
FIXK = ("fix_pr", "fix_trigger", "fix_actor", "fix_head_sha", "pr_url", "branch", "request")
server.fxadb.sessions_since = lambda con, since, d: {"cursor": 9, "rows": rows}
server.FULL = server.Feed("snapshot", [], 60, 30); server.STATS = server.Feed("stats", [], 60, 30); server.AGENTS = server.Feed("agents", [], 15, 30)
run = lambda k: {"name": k.lower(), "key": k, "branch": k.lower(), "stage": "watching", "detail": "d", "diffstat": "1 file", "agent": {"last_text": "out", "last_tool": "t", "num_turns": 3}}
KEYS = ("FXA-1", "FXA-2", "SEC-1", "NONE-9")   # public, secured, a secret team's, no team's
runners = {"runners": [run(k) for k in KEYS], "instances": [{"name": "agent-" + k.lower()} for k in KEYS] + [{"name": "agent-agent-sec001"}, {"name": "fxa-answer"}],
           "pool": [{"slot": "s1", "branch": "fxa-1", "key": "FXA-1", "agent": "fxa-1", "busy": True}, {"slot": "s2", "branch": "sec-1", "key": "SEC-1", "agent": "sec-1", "busy": True},
                    {"slot": "s3", "branch": "none-9", "key": "NONE-9", "agent": "none-9", "busy": True}]}
err = lambda sig, keys, last: {"sig": sig, "source": "session", "kind": "finish_died", "where": "w", "message": "the text", "log": "a.log", "count": 1, "first": "x", "last": "x", "keys": keys,
                               "last_key": last, "resolved": {"at": "x", "note": "a note"}, "status": "open"}
errs = [err("pub", ["FXA-1", "agent-pub001"], "agent-pub001"), err("sec", ["agent-pub001", "agent-sec001"], "agent-sec001"), err("nar", ["agent-pub001", "agent-priv01"], "agent-pub001"),
        err("secured", ["FXA-2"], "FXA-2"), err("last", ["agent-pub001"], None), err("cut", ["agent-pub001"], "agent-priv01")]
server.STATS.data, server.STATS.fetched_at = {"rows": [{"key": "FXA-1", "profile": "fxa"}, {"key": "SEC-1", "profile": "secteam", "prn": 5}], "prs": None,
                                              "llm": {"runs": {"SEC-1": 2}, "run_models": {"SEC-1": {}}, "hour_usd": 1}}, time.time()
server.cached_ctl = lambda *a: json.dumps(errs)
server.AGENTS.data, server.AGENTS.fetched_at = {**runners, "sessions": [dict(rows[0], agent={"last_text": "secret out", "last_tool": "cat key"}), rows[1], rows[3], rows[4]]}, time.time()
base = testkit.start(server.Handler)
fail = 0
def check(name, want, got):
    global fail
    ok = want == got; fail |= not ok
    print(("ok   " if ok else "FAIL ") + name + ("" if ok else f": want {want!r} got {got!r}"))
def get(pq, user=None):
    st, hd, b = testkit.request(base + pq, headers=testkit.sig(user, "GET", pq.split("?")[0]) if user else None)
    if st >= 400: return st, None
    return st, json.loads(b) if hd.get("Content-Type", "").startswith("application/json") else b.decode()
codes = lambda key, user=None: [get(p, user)[0] for p in (f"/api/history?key={key}", f"/api/tail?key={key}", f"/api/media?key={key}&name=a.png")]
check("a non-admin gets 403 from history, tail and media of a narrowed session", [403, 403, 403], codes("agent-priv01", "other@example.com"))
check("an upper-case key reaches the same session: AGENT-PRIV01 is refused on tail", 403, get("/api/tail?key=AGENT-PRIV01", "other@example.com")[0])
check("with no signed user too", [403, 403, 403], codes("agent-priv01"))
check("a session whose record cannot be read counts as private", 403, get("/api/history?key=agent-none01")[0])
check("a team admin reads them", [200, 200, 200], codes("agent-priv01", "admin@example.com"))
check("a secret team's session, not narrowed: a non-admin reads it", [200, 200, 200], codes("agent-sec001", "other@example.com"))
check("a session that is not narrowed is open to any viewer", [200, 200, 200], codes("agent-pub001"))
s = {r["key"]: r for r in get("/api/sessions?since=1")[1]["rows"]}
check("/api/sessions: a narrowed session has no request, media or last text for a non-admin", [], [k for k in ("request", "media", "last_text") if k in s["agent-priv01"]])
check("/api/sessions: a narrowed FxA session (a security review) has no request or wrap-up for a non-admin", [], [k for k in ("request", "wrap_reply") if k in s["agent-nar001"]])
check("/api/sessions: a secret team's session keeps its request for a non-admin", "fix the hole", s["agent-sec001"].get("request"))
watch = lambda: testkit.request(base + "/api/watch/events?thread=C1:1.1", headers=testkit.sig("other@example.com", "GET", "/api/watch/events"))
server.watch_session = lambda thread: ("agent-sec001", "stopped", "secteam", False)
check("Watch: a secret team's session is not refused as admin-only", False, b"team admins only" in watch()[2])
server.watch_session = lambda thread: ("agent-priv01", "stopped", "privteam", True)
check("Watch: a narrowed session is refused to a non-admin as admin-only", (403, True), (lambda r: (r[0], b"team admins only" in r[2]))(watch()))
check("/api/sessions: a public session and a deleted row are as they were", ("fix the page", True), (s["agent-pub001"]["request"], s["agent-gone01"]["deleted"]))
check("/api/sessions: an admin sees the request", "fix the secret", {r["key"]: r for r in get("/api/sessions?since=1", "admin@example.com")[1]["rows"]}["agent-priv01"]["request"])
a = {x["key"]: x for x in get("/api/snapshot")[1]["agents"]["sessions"]}
check("/api/snapshot: a narrowed session's request and the agent's last output are gone", (None, {}), (a["agent-priv01"].get("request"), a["agent-priv01"]["agent"]))
check("/api/snapshot: the feed's own copy is not changed", "secret out", server.AGENTS.data["sessions"][0]["agent"]["last_text"])
check("/api/snapshot: an admin sees the agent's last output", "secret out", {x["key"]: x for x in get("/api/snapshot", "admin@example.com")[1]["agents"]["sessions"]}["agent-priv01"]["agent"]["last_text"])
# A dependency fix session: its PR, trigger, actor and prompt are a team admin's; a scheduled routine session is unchanged.
check("/api/snapshot: a non-admin gets no PR, trigger, actor or prompt of a fix session, only fix_run; a routine session keeps its request",
      ([], True, "review the code"), ([k for k in FIXK if k in a["agent-fix001"]], a["agent-fix001"].get("fix_run"), a["agent-rtn001"]["request"]))
ad = {x["key"]: x for x in get("/api/snapshot", "admin@example.com")[1]["agents"]["sessions"]}
check("/api/snapshot: an admin still has them", ("90001", "label", "example-writer", "Fix the failing checks of #90001"),
      tuple(ad["agent-fix001"].get(k) for k in ("fix_pr", "fix_trigger", "fix_actor", "request")))
check("/api/sessions: the same for a non-admin, and an admin keeps them", ([], "example-writer"),
      ([k for k in FIXK if k in s["agent-fix001"]], {r["key"]: r for r in get("/api/sessions?since=1", "admin@example.com")[1]["rows"]}["agent-fix001"].get("fix_actor")))
g, ga = get("/api/snapshot", "other@example.com")[1]["agents"], get("/api/snapshot", "admin@example.com")[1]["agents"]
check("/api/snapshot: a non-admin gets the public and the secret team's runner whole, a secured one without its agent's words, and none of no known team",
      [run("FXA-1"), dict(run("FXA-2"), detail="", diffstat="", agent={"num_turns": 3}), run("SEC-1")], g["runners"])
check("/api/snapshot: and no instance or slot label of a ticket of no known team", (["agent-fxa-1", "agent-fxa-2", "agent-sec-1", "agent-agent-sec001", "fxa-answer"],
      runners["pool"][:2] + [{"slot": "s3", "branch": None, "key": None, "agent": None, "busy": True}]), ([i["name"] for i in g["instances"]], g["pool"]))
check("/api/snapshot: an admin gets every runner, instance and slot", runners, {k: ga[k] for k in runners})
e, ea = ({r["sig"]: r for r in get("/api/errors", u)[1]} for u in ("other@example.com", "admin@example.com"))
strip = lambda r: {k: v for k, v in r.items() if k != "last_key"}
check("/api/errors: a public error and a secret team's error are whole for a non-admin", [strip(errs[0]), strip(errs[1])], [e["pub"], e["sec"]])
check("/api/errors: the others keep their row but no text, log, note or private key", [(server.ERROR_HIDDEN, None, None, k) for k in (["agent-pub001"], [], ["agent-pub001"], ["agent-pub001"])],
      [(e[s]["message"], e[s]["log"], e[s]["resolved"]["note"], e[s]["keys"]) for s in ("nar", "secured", "last", "cut")])
check("/api/errors: an admin gets every text", [strip(x) for x in errs], list(ea.values()))
check("/api/stats: a non-admin gets a secret team's runs but no cost per run", (server.STATS.data["rows"], {"hour_usd": 1}), tuple(get("/api/stats", "other@example.com")[1][k] for k in ("rows", "llm")))
check("/api/stats: an admin gets all", server.STATS.data, get("/api/stats", "admin@example.com")[1])
# A team's record admin reads their own team's private session, and no other team's.
server.team_record_admins = lambda team: frozenset({"sec@example.com"}) if team == "secteam" else frozenset()
check("a team's record admin does not read another team's narrowed session", [403, 403, 403], codes("agent-priv01", "sec@example.com"))
s = {r["key"]: r for r in get("/api/sessions?since=1", "sec@example.com")[1]["rows"]}
check("/api/sessions: the record admin gets their team's row whole, and another's redacted", ("fix the hole", None), (s["agent-sec001"].get("request"), s["agent-priv01"].get("request")))
sys.exit(fail)
PY
