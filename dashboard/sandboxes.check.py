#!/usr/bin/env python3
"""The developer sandbox routes of server.py: who may start one, and that the person's email comes from the signature.
  python3 dashboard/sandboxes.check.py
"""
import json, os, shutil, sys, tempfile, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TMP = tempfile.mkdtemp(prefix="sandboxes-check.")
os.environ.update(FXA_DB=f"{TMP}/fxa.db", FXA_SESSION_DIR=f"{TMP}/sessions", FXA_ERRORS_FILE=f"{TMP}/errors.jsonl",
                  FXA_DASHBOARD_HMAC_FILE=f"{TMP}/hmac", FXA_TEAMS_DIR=f"{TMP}/teams", TEAM_ADMINS="boss@example.com", SLACK_BOT_TOKEN="")
os.makedirs(f"{TMP}/teams")
open(f"{TMP}/hmac", "w").write("k1")
people = [{"email": "dev@example.com"}, {"email": "lead@example.com", "admin": True}]
for name, more in (("open", {}), ("secret", {"secrets": {"runtime": [{"secret": "fxa-team-secret--x"}]}})):
    json.dump({"people": people, **more}, open(f"{TMP}/teams/{name}.json", "w"))
sys.path.insert(0, HERE)
import server, testkit  # noqa: E402

CALLS = []


def read(path):
    with open(path) as f:
        return f.read()


class Done:
    returncode, stdout, stderr = 0, "agent-abcd12\n", ""


def ctl(args, timeout, env=None, input=None):
    if args[0] == "profile":
        return type("P", (), {"returncode": 0, "stderr": "", "stdout": read(f"{TMP}/teams/{args[2]}.json")})
    CALLS.append([read(a) if a.endswith(".pub") else a for a in args])
    return Done


server.ctl_run, server.HUB = ctl, None
server.slack_lookup = lambda email: ("", "none")
BASE = testkit.start(server.Handler)


def ask(user, method, path, body=None, **head):
    data = None if body is None else json.dumps(body).encode()
    h = {**(testkit.sig(user, method, path) if user else {}), "Content-Type": "application/json", **head}
    code, _, out = testkit.request(BASE + path, method=method, data=data, headers=h)
    return code, json.loads(out)


class Sandboxes(unittest.TestCase):
    def setUp(self):
        CALLS.clear()
        Done.returncode, Done.stdout, Done.stderr = 0, "agent-abcd12\n", ""

    def up(self, user, team):
        return ask(user, "POST", "/api/sandboxes", {"team": team, "key": "ssh-ed25519 K", "owner": "boss@example.com"})[0]

    def test_who_may_start_one(self):
        got = {(u, t): self.up(f"{u}@example.com", t) for u in ("dev", "lead", "boss", "other") for t in ("open", "secret")}
        self.assertEqual(got, {("dev", "open"): 200, ("dev", "secret"): 403, ("lead", "open"): 200, ("lead", "secret"): 200,
                               ("boss", "open"): 200, ("boss", "secret"): 200, ("other", "open"): 403, ("other", "secret"): 403})
        self.assertEqual(self.up("dev@example.com", "missing"), 403)

    def test_the_owner_is_the_signed_person(self):
        self.up("dev@example.com", "open")
        self.assertEqual(CALLS, [["--backend", "gce", "--pipeline", "open", "devbox", "up", "--owner", "dev@example.com", "--key-file", "ssh-ed25519 K"]])
        self.assertEqual(ask("dev@example.com", "POST", "/api/sandboxes/agent-abcd12/down", {})[1], {"ok": True, "name": "agent-abcd12"})
        self.assertEqual(CALLS[-1], ["--backend", "gce", "devbox", "down", "agent-abcd12", "--owner", "dev@example.com"])

    def test_no_signature_and_bad_input_run_nothing(self):
        self.assertEqual(ask(None, "GET", "/api/sandboxes")[0], 401)
        self.assertEqual(ask(None, "POST", "/api/sandboxes", {"team": "open", "key": "k"})[0], 401)
        for body in ({"team": "../x", "key": "k"}, {"team": "open"}, {"team": "open", "key": 1}, [], {"team": "open", "key": "k" * 5000}):
            self.assertEqual(ask("dev@example.com", "POST", "/api/sandboxes", body)[0], 400)
        self.assertEqual(ask("dev@example.com", "POST", "/api/sandboxes", {}, **{"Content-Type": "text/plain"})[0], 415)
        self.assertEqual(CALLS, [])

    def test_list_and_the_refusal_of_the_controller(self):
        Done.stdout = '[{"name": "agent-abcd12"}]'
        self.assertEqual(ask("dev@example.com", "GET", "/api/sandboxes"), (200, {"sandboxes": [{"name": "agent-abcd12"}]}))
        Done.returncode, Done.stderr = 1, "WARN: x\nERROR: you already have a sandbox\n"
        self.assertEqual(ask("dev@example.com", "POST", "/api/sandboxes", {"team": "open", "key": "k"}), (400, {"error": "ERROR: you already have a sandbox"}))


if __name__ == "__main__":
    try:
        unittest.main()
    finally:
        shutil.rmtree(TMP, ignore_errors=True)
