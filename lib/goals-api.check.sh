#!/usr/bin/env bash
# Offline check of the goal endpoints: the signed team admin on each, the body rules, and what the ctl gets.
#   bash lib/goals-api.check.sh
set -u
command -v sqlite3 >/dev/null || { echo "skip: needs sqlite3"; exit 0; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
here="$(cd "$(dirname "$0")" && pwd)"
export FXA_DB="$tmp/fxa.db"; source "$here/config.sh"; source "$here/db.sh"; db_init >/dev/null
goal() { printf '{"goal":{"text":"GOAL-TEXT %s","until":"merged","rounds":2,"n":{}%s}}' "$1" "${2:-}"; }
cfg='{"name":"Goals","on":"cli","mode":"pr","repos":["mozilla/fxa"],"max_usd":10}'
sqlite3 "$FXA_DB" "
INSERT INTO routines (id, team, data) VALUES (1,'fxa','{\"name\":\"Goals\",\"on\":\"cli\"}'),(2,'crew','{\"name\":\"Goals\",\"on\":\"cli\"}'),(3,'fxa','{\"name\":\"Review\",\"schedule\":\"daily 09:00\"}');
INSERT INTO routine_runs (id, routine_id, period, trigger, actor, state, session, pr_url, report, config, heads, started_at) VALUES
 (1,1,'a','cli','lead@example.com','started','agent-aa01',NULL,NULL,'$cfg','$(goal one)',10),
 (2,1,'b','cli','admin@example.com','ok','agent-aa02','https://github.com/mozilla/fxa/pull/2','SAID','$cfg','$(goal two)',20),
 (3,2,'c','cli','crew@example.com','queued',NULL,NULL,NULL,'$cfg','$(goal three ',"wait":"no runner is free"')',30),
 (4,3,'d','schedule',NULL,'ok',NULL,NULL,NULL,NULL,NULL,40);"
printf k1 > "$tmp/hmac"
FXA_DASHBOARD_HMAC_FILE="$tmp/hmac" TEAM_ADMINS="admin@example.com" python3 - "$here/../dashboard" "$tmp" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1]); import server, fxadb, testkit
tmp = sys.argv[2]
base = testkit.start(server.Handler)
fail = 0
def check(name, want, got):
    global fail
    print(("ok   " if want == got else "FAIL ") + name + ("" if want == got else f": want {want!r} got {got!r}")); fail |= want != got
admins = {"fxa": {"lead@example.com"}, "crew": {"crew@example.com"}}
server.team_record_admins = lambda t: admins.get(t, set())
server.admin_teams = lambda u: sorted(t for t, a in admins.items() if u in a)
def get(path, user=None):
    p = path.split("?")[0]
    st, _, b = testkit.request(base + path, headers=testkit.sig(user, "GET", p) if user else None)
    return st, json.loads(b)
def post(path, body, user="lead@example.com", raw=None, kind="application/json"):
    st, _, b = testkit.request(base + path, "POST", raw if raw is not None else json.dumps(body).encode(), {**(testkit.sig(user, "POST", path) if user else {}), "Content-Type": kind})
    return st, json.loads(b)
ids = lambda r: [g["id"] for g in r[1]["goals"]] if "goals" in r[1] else r
LEAD, ADM, CREW, NONE = "lead@example.com", "admin@example.com", "crew@example.com", "nobody@example.com"
READS = ["/api/goals", "/api/goals/g-1", "/api/goals/g-1/events", "/api/goals/g-1/diff"]
WRITES = ["/api/teams/fxa/goals"] + [f"/api/goals/g-1/{v}" for v in ("reply", "interrupt", "stop", "resume", "round", "ready")]
calls = []
class Done:
    returncode, stdout, stderr = 0, '{"id": "g-1", "events": []}', ""
def run(args, **kw):
    files = [open(a).read() for a in args if a.startswith("/")]
    calls.append(([a if not a.startswith("/") else "FILE" for a in args], files, (kw.get("env") or {}).get("FXA_TEAM_ACTOR")))
    return Done()
server.ctl_run = run
server.agent_tail = lambda k: [f"tail of {k}"]
check("with no signed user each endpoint answers 401, and runs nothing", ({401}, 0), ({get(p)[0] for p in READS} | {post(p, {}, None)[0] for p in WRITES}, len(calls)))
check("a signed user who is an admin of no team gets 403 on each", ({403}, 0), ({get(p, NONE)[0] for p in READS} | {post(p, {}, NONE)[0] for p in WRITES}, len(calls)))
check("another team's admin cannot tell the goal is there, nor start one for the team", ({404}, 403, 0),
      ({get(p, CREW)[0] for p in READS[1:]} | {post(p, {"text": "x"}, CREW)[0] for p in WRITES[1:]}, post(WRITES[0], {"goal": {"text": "x"}}, CREW)[0], len(calls)))
check("a goal that is not there, and a run that is no goal: 404", (404, 404), (get("/api/goals/g-99", ADM)[0], get("/api/goals/g-4", ADM)[0]))
check("the list has the viewer's teams only; a platform admin sees all; newest first", (["g-2", "g-1"], ["g-3"], ["g-3", "g-2", "g-1"]),
      (ids(get("/api/goals", LEAD)), ids(get("/api/goals", CREW)), ids(get("/api/goals", ADM))))
check("the list's filters: mine, state, team, limit", (["g-1"], ["g-2"], ["g-3"], ["g-3"], 403, 400),
      (ids(get("/api/goals?mine=1", LEAD)), ids(get("/api/goals?state=pr-open", ADM)), ids(get("/api/goals?team=crew", ADM)), ids(get("/api/goals?limit=1", ADM)),
       get("/api/goals?team=crew", LEAD)[0], get("/api/goals?limit=x", LEAD)[0]))
g = get("/api/goals/g-2", LEAD)[1]
check("one goal has its state, its PR and its last answer; the list has no answer", ("pr-open", "https://github.com/mozilla/fxa/pull/2", "SAID", False),
      (g["state"], g["pr_url"], g["report"], "report" in get("/api/goals", LEAD)[1]["goals"][0]))
check("a queued goal says what it waits for", ("queued", "no runner is free"), tuple(get("/api/goals/g-3", CREW)[1][k] for k in ("state", "why")))
check("the events, with the runner's last output on request", (None, ["tail of agent-aa01"], ["goal", "events", "g-1"]),
      (get("/api/goals/g-1/events", LEAD)[1].get("steps"), get("/api/goals/g-1/events?steps=1", LEAD)[1]["steps"], calls[-1][0]))
calls.clear()
check("a new goal goes to the ctl with the signed user as the asker", (200, [(["goal", "create", "fxa", "FILE"], ['{"text": "Fix it"}'], LEAD)]),
      (post(WRITES[0], {"goal": {"text": "Fix it"}})[0], list(calls)))
calls.clear()
post(WRITES[0], {"goal": {"text": "Fix it"}, "dry_run": True}); post("/api/goals/g-1/reply", {"text": "Use \"$(id)\""}); post("/api/goals/g-1/round", {"kind": "ci"}); post("/api/goals/g-1/stop", {})
check("a dry run, a reply, a round and a stop", [["goal", "create", "fxa", "FILE", "--dry-run"], ["goal", "reply", "g-1", "FILE"], ["goal", "round", "g-1", "--kind", "ci"], ["goal", "stop", "g-1"]], [c[0] for c in calls])
check("a reply's text reaches the ctl as it is", 'Use "$(id)"', calls[1][1][0])
calls.clear()
check("a bad body is refused before the ctl", ([400] * 8, 415, 413, 0),
      ([post(WRITES[0], {"goal": "x"})[0], post(WRITES[0], {"goal": {"text": "a"}, "user": ADM})[0], post(WRITES[0], None, raw=b"[")[0], post("/api/goals/g-1/reply", {})[0],
        post("/api/goals/g-1/reply", {"text": " "})[0], post("/api/goals/g-1/reply", {"text": "a", "kind": "ci"})[0], post("/api/goals/g-1/round", {"kind": "x"})[0], post("/api/goals/g-1/stop", {"text": "a"})[0]],
       post(WRITES[0], {}, kind="text/plain")[0], post(WRITES[0], None, raw=b" " * 65537)[0], len(calls)))
s = fxadb.routine_summary(fxadb.connect(readonly=True), 100)
check("the routine rollup leaves the Goals routine out, and counts the goals", (False, 1, {"live": 1, "needs": 0, "merged_30d": 0}), ("1" in s["routines"], s["teams"]["fxa"]["routines"], s["teams"]["fxa"]["goals"]))
con = fxadb.connect()
con.execute("UPDATE routine_runs SET ended_at = 90, heads = json_set(heads, '$.goal.stage', CASE id WHEN 1 THEN 'needs-you' ELSE 'merged' END), state = 'ok' WHERE id IN (1, 2)"); con.commit()
check("the rollup counts the goals that need a person, and the merged ones of 30 days", ((0, 1, 1), 0),
      (tuple(fxadb.routine_summary(con, 100)["teams"]["fxa"]["goals"][k] for k in ("live", "needs", "merged_30d")), fxadb.routine_summary(con, 99 + 31 * 86400)["teams"]["fxa"]["goals"]["merged_30d"]))
con.close()
fxadb.PATH = f"{tmp}/missing/fxa.db"
check("a store that cannot be read: 503 with a fixed text", ((503, "the goal store cannot be read"),) * 2, tuple((st, b["error"]) for st, b in (get("/api/goals", ADM), get("/api/goals/g-1", ADM))))
sys.exit(fail)
PY
