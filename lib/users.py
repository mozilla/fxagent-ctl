#!/usr/bin/env python3
"""The users table of fxa.db: one row for each person, and their grants read from the team records.

  users.py list <teams dir>                  every user and every person a team record names, with their team roles
  users.py backfill <teams dir> [--write]    the users the team records give, and the conflicts; --write adds the clean ones
  users.py set <email> <fields.json>         add or change a user: name, slack, github, google, status, roles

The actor is FXA_TEAM_ACTOR. Only a platform admin (no FXA_TEAM_ROLE=team) writes. Each changed field gets a
user_audit row. The caller resolves slack from Slack, never from a client.
"""
import json
import os
import re
import sqlite3
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import team_record  # noqa: E402

EMAIL = team_record.EMAIL
FIELDS = {"name": re.compile(r"^[^\x00-\x1f]{0,80}$"), "slack": team_record.USER, "slack_dev": team_record.USER, "github": team_record.GH_LOGIN,
          "google": EMAIL, "status": re.compile(r"^(active|disabled)$")}
ROLES = ("operator", "viewer")


def db():
    con = sqlite3.connect(os.environ.get("FXA_DB") or os.path.expanduser("~/.claude/state/fxa.db"), timeout=5)
    con.row_factory = sqlite3.Row
    return con


def slack_emails():
    """{Slack user: email}: from the users table, then from each bot's Slack workspace list (slack_users)."""
    con, out = db(), {}
    for sid, email in con.execute("SELECT id, email FROM slack_users WHERE email != ''"):
        out.setdefault(sid, email.lower())
    for email, s, d in con.execute("SELECT email, slack, slack_dev FROM users"):
        out.update({x: email for x in (s, d) if x})
    return out


def grants(folder):
    """{email or slack: {team: [roles]}} from every record's people, the old fields folded in. A row with no email
    takes the email its Slack user has in the users table or in Slack."""
    out, idents, emails = {}, {}, slack_emails()
    for f in sorted(os.listdir(folder)) if os.path.isdir(folder) else []:
        if not f.endswith(".json") or f == "index.json":
            continue
        try:
            with open(os.path.join(folder, f), encoding="utf-8") as h:
                rec = team_record.migrate(json.load(h))
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            continue
        for p in rec.get("people") or []:
            who = str(p.get("email") or "").lower() or emails.get(p.get("slack")) or p.get("slack")
            if not who:
                continue
            out.setdefault(who, {})[f[:-5]] = [r for r in ("admin", "start", "pr") if p.get(r) is True]
            idents.setdefault(who, []).append({"team": f[:-5], "slack": p.get("slack"), "github": p.get("github")})
    return out, idents


def cmd_list(folder):
    g, idents = grants(folder)
    rows = {r["email"]: dict(r) for r in db().execute("SELECT email, name, slack, slack_dev, github, google, status, roles FROM users")}
    out = []
    for who in sorted(set(rows) | set(g)):
        u = rows.get(who) or {"email": who if "@" in who else "", "name": "", "status": "", "roles": "[]",
                               "slack": next((i["slack"] for i in idents.get(who, []) if i["slack"]), None),
                               "github": next((i["github"] for i in idents.get(who, []) if i["github"]), None), "google": None}
        out.append({**u, "roles": json.loads(u["roles"]), "known": who in rows, "teams": g.get(who, {})})
    print(json.dumps(out))


def cmd_backfill(folder, write):
    """One user for each email the records name; an email with two Slack users or two GitHub logins, or a Slack user
    or login on two emails, is a conflict that a person settles. Bare Slack users (no email) are listed apart."""
    _, idents = grants(folder)
    con = db()
    have = {r["email"] for r in con.execute("SELECT email FROM users")}
    # A Slack user the dev bot's workspace lists is the user's slack_dev; any other is their live one.
    dev = {r[0] for r in con.execute("SELECT id FROM slack_users WHERE env = 'dev'")} - {r[0] for r in con.execute("SELECT id FROM slack_users WHERE env = 'live'")}
    users, conflicts, bare = {}, [], sorted(w for w in idents if "@" not in w)
    for email, rows in sorted((w, r) for w, r in idents.items() if "@" in w):
        u = {}
        rows = [{**r, "slack_dev": r["slack"] if r["slack"] in dev else None, "slack": None if r["slack"] in dev else r["slack"]} for r in rows]
        for k in ("slack", "slack_dev", "github"):
            vals = sorted({str(r[k]) for r in rows if r[k]}, key=str.lower)
            if len({v.lower() for v in vals}) > 1:
                conflicts.append({"email": email, "field": k, "values": {r["team"]: r[k] for r in rows if r[k]}})
            elif vals:
                u[k] = vals[0]
        users[email] = u
    for k in ("slack", "slack_dev", "github"):
        seen = {}
        for e, u in users.items():
            if u.get(k):
                seen.setdefault(u[k].lower(), (u[k], []))[1].append(e)
        conflicts += [{"field": k, "value": v, "emails": es} for v, es in sorted(seen.values()) if len(es) > 1]
    bad = {c["email"] for c in conflicts if "email" in c} | {e for c in conflicts for e in c.get("emails", [])}
    add = {e: u for e, u in users.items() if e not in bad and e not in have}
    if write:
        for e, u in add.items():
            save(e, u)
    print(json.dumps({"add": add, "exists": sorted(have & set(users)), "conflicts": conflicts, "bare_slack": bare,
                      "written": write}, indent=1))


def save(email, fields):
    """Insert or change one user and audit each changed field. Raises ValueError for a bad value."""
    if os.environ.get("FXA_TEAM_ROLE") == "team":
        raise ValueError("only a platform admin changes users")
    actor = os.environ.get("FXA_TEAM_ACTOR") or "cli"
    email = str(email).strip().lower()
    if not EMAIL.fullmatch(email):
        raise ValueError(f"not an email: {email[:80]}")
    new = {}
    for k, v in fields.items():
        if k == "roles":
            if not isinstance(v, list) or any(r not in ROLES for r in v):
                raise ValueError(f"roles are a list of {', '.join(ROLES)}")
            new[k] = json.dumps(sorted(set(v)))
        elif k in FIELDS:
            if v in (None, ""):
                new[k] = "" if k == "name" else None
            elif not isinstance(v, str) or not FIELDS[k].fullmatch(v):
                raise ValueError(f"bad {k}: {str(v)[:80]}")
            else:
                new[k] = v.lower() if k == "google" else v
        else:
            raise ValueError(f"unknown field {k}")
    con, now = db(), int(time.time())
    with con:
        old = con.execute("SELECT * FROM users WHERE email = ?", (email,)).fetchone()
        old = dict(old) if old else {}
        if not old:
            con.execute("INSERT INTO users (email, at, actor) VALUES (?, ?, ?)", (email, now, actor))
            con.execute("INSERT INTO user_audit (at, actor, email, field, old, new) VALUES (?, ?, ?, 'created', NULL, NULL)", (now, actor, email))
        for k, v in new.items():
            if old.get(k) != v:
                con.execute(f"UPDATE users SET {k} = ?, at = ?, actor = ? WHERE email = ?", (v, now, actor, email))
                con.execute("INSERT INTO user_audit (at, actor, email, field, old, new) VALUES (?, ?, ?, ?, ?, ?)",
                            (now, actor, email, k, old.get(k), v))


def main(argv):
    try:
        if len(argv) >= 3 and argv[1] == "list":
            cmd_list(argv[2])
        elif len(argv) >= 3 and argv[1] == "backfill":
            cmd_backfill(argv[2], "--write" in argv[3:])
        elif len(argv) == 4 and argv[1] == "set":
            with open(argv[3], encoding="utf-8") as h:
                fields = json.load(h)
            if not isinstance(fields, dict):
                raise ValueError("send the fields as a JSON object")
            save(argv[2], fields)
            print(f"saved {argv[2].lower()}")
        else:
            sys.exit(__doc__)
    except sqlite3.IntegrityError as e:
        sys.exit(f"ERROR: {'another user has that Slack user or GitHub login' if 'UNIQUE' in str(e) else e}")
    except (ValueError, OSError, sqlite3.Error) as e:
        sys.exit(f"ERROR: {e}")


if __name__ == "__main__":
    main(sys.argv)
