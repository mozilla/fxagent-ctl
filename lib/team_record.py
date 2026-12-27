#!/usr/bin/env python3
"""A team record: one JSON object for each team, read as data, never sourced (self-service teams spec, phase 0).

  team_record.py validate <record.json> [<name>]   the problems, one a line; exit 1 when there is one
  team_record.py env <record.json> <name>          KEY<TAB>VALUE lines for pipeline_load (REPO for each repo row)
  team_record.py prompts <record.json> <dir>       write the team's CLAUDE.md, guide.md and goal.md into <dir>
  team_record.py unique <record.json> <dir>        clashes with the other records in <dir> and the built-in teams
  team_record.py stamp <record.json> <actor> <at> [<old record>]   the record with created and updated set
  team_record.py index <dir>                       the index of the records in <dir>, for the bot and the dashboard
  team_record.py migrate <record.json>             the record with admins, access.users and pr.users folded into people roles
  team_record.py hold <record.json> [<old record>] a team admin's record: the platform keys it changes go to pending
  team_record.py proposed <record.json>            the record with its pending values applied

A record names no host key (state, lock, URIs, credentials): pipeline_load derives those from the name.
"""
import hashlib
import json
import os
import re
import sys

NAME = re.compile(r"^[a-z][a-z0-9-]{1,30}$")
SLUG = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
PATH = re.compile(r"^/home/agent/[a-z0-9-]+$")
BRANCH = re.compile(r"^[A-Za-z0-9._/-]{1,60}$")
LABEL = re.compile(r"^[A-Za-z0-9 ._()-]{1,40}$")
USER = re.compile(r"^[UW][A-Z0-9]{6,}$")
CHANNEL = re.compile(r"^C[A-Z0-9]{6,}$")
EMAIL = re.compile(r"^[^@\s]{1,64}@[A-Za-z0-9.-]{1,190}\.[A-Za-z]{2,}$")
GH_LOGIN = re.compile(r"^[A-Za-z0-9-]{1,39}$")
PROJECT = re.compile(r"^[A-Z][A-Z0-9]{1,9}$")
HOST = re.compile(r"^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$")
CONNECTOR = re.compile(r"^[a-z0-9-]{1,30}$")
REVIEWERS = re.compile(r"^([A-Za-z0-9_.-]+/)?[A-Za-z0-9_.-]{0,60}$")
GH_LABEL = re.compile(r"^[A-Za-z0-9][A-Za-z0-9 ._:/-]{0,49}$")
DESKTOP = re.compile(r"^http://localhost:[0-9]{2,5}/$")
STAMP = re.compile(r"^[0-9T:.Z+-]{10,32}$")
BOARD = re.compile(r"^[0-9]{1,9}$")
# A repo's other names in a plain @mention ("docs"): one word each, which the bot matches as a whole word.
ALIAS = re.compile(r"^[a-z0-9][a-z0-9-]{1,29}$")
# The sprint name is read with jq test() and an infra rule's log part with grep -E: no regex is compiled
# here, so both take only a literal subset that means the same in every dialect and cannot be slow.
SPRINT = re.compile(r"^\^?[A-Za-z0-9 ._:/()-]{1,60}$")
INFRA = re.compile(r"^[A-Za-z0-9 ._:/()-]{1,80}=[A-Za-z0-9 ._:/()-]{1,120}$")
WORKFLOW = re.compile(r"^[A-Za-z0-9._-]{1,60}\.ya?ml$")

KEYS = {"schema", "name", "label", "status", "admins", "access", "repos", "stack", "runner",
        "egress", "mcp", "jira", "pr", "caps", "prompts", "skills", "boot", "secrets", "created", "updated", "people",
        "release", "pending", "setup"}
# The platform keys decide what code and data a runner reaches, so a team admin's change to one waits in
# pending until a platform admin approves it. Every other key is the team's own.
PLATFORM = ("repos", "stack", "runner", "egress", "mcp", "boot", "secrets", "setup")
JIRA_PLATFORM = ("project", "queue", "secret", "site")
# A record names code only from this repo, where it is reviewed: skills/<name> on the catalog, and
# boot/<script>.sh pinned by its SHA-256, so an edit to the script needs a new pin.
REPO = os.environ.get("FXA_TEAM_REPO") or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = re.compile(r"^[a-z0-9][a-z0-9-]{0,39}$")
SHA = re.compile(r"^[0-9a-f]{64}$")
# setup: how a team that is not FxA gets its sandbox ready. Tools are names of tools/<name>.sh of this repo, which
# run as root. Each command is one line that runs on the runner as agent, under the firewall, and never on the host.
COMMAND = re.compile(r"^[\x20-\x7e]{1,200}$")
HEALTH = re.compile(r"^http://localhost:[0-9]{2,5}/[A-Za-z0-9._/-]{0,80}$")
SETUP_ENV = (("install", None, "PIPE_SETUP_INSTALL"), ("services", "up", "PIPE_SETUP_UP"), ("services", "down", "PIPE_SETUP_DOWN"),
             ("run", "command", "PIPE_SETUP_RUN"), ("run", "health", "PIPE_SETUP_HEALTH"), ("verify", "quality", "PIPE_SETUP_QUALITY"),
             ("verify", "unit", "PIPE_SETUP_UNIT"), ("verify", "integration", "PIPE_SETUP_INTEGRATION"))
PROMPTS = {"claude_md": ("CLAUDE.md", 8192), "guide_md": ("guide.md", 16384), "goal_md": ("goal.md", 2560)}
# The goal is the team's steps plus a shared tail, and Claude refuses a /goal that is too long.
# A team's state dir is ~/.claude/state/<name>, so a name the host uses there would give a team the
# host's own store (llm-proxy holds the run tokens) and each pass would mirror it to GCS.
# new, all and routines are words in the dashboard's #teams/<team> routes, so no team may take them.
# fxa is a record name: the host keeps FxA's state under the alias name fxa-ai-fixme.
RESERVED = {"index", "agent-sessions", "agent-sessions-dev", "fxa-ai-fixme", "llm-proxy", "mcp-gateway", "teams", "new", "all", "routines",
            "options", "people"}
# Hosts that take data out with no account: paste sites, file drops, tunnels and request catchers.
# An admin may approve other hosts; these are refused even then, with every subdomain.
EGRESS_DENY = ("pastebin.com", "paste.ee", "hastebin.com", "termbin.com", "ix.io", "dpaste.org", "rentry.co",
               "transfer.sh", "file.io", "0x0.st", "tmpfiles.org", "gofile.io", "wetransfer.com",
               "ngrok.io", "ngrok.app", "ngrok-free.app", "trycloudflare.com", "serveo.net", "localhost.run",
               "webhook.site", "requestbin.com", "pipedream.net", "beeceptor.com", "requestcatcher.com", "interact.sh", "oast.fun")


def tools():
    d = os.path.join(REPO, "tools")
    return {f[:-3] for f in os.listdir(d) if f.endswith(".sh") and SCRIPT.fullmatch(f[:-3])} if os.path.isdir(d) else set()


def catalog():
    try:
        with open(os.path.join(REPO, "skills", "team-catalog.txt"), encoding="utf-8") as f:
            return {l.strip() for l in f if l.strip() and not l.startswith("#")}
    except OSError:
        return set()


def file_sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        h.update(f.read())
    return h.hexdigest()


def ceiling(key, default):
    try:
        return int(os.environ.get(key, default))
    except ValueError:
        return default


def check(rec, name=None):
    """The problems with a record, as short sentences. Empty means valid."""
    bad = []

    def obj(v, where, keys):
        if not isinstance(v, dict):
            bad.append(f"{where} must be an object")
            return {}
        for k in sorted(set(v) - keys):
            bad.append(f"{where}.{k} is not a known key")
        return v

    def strs(v, where, pat, most):
        if not isinstance(v, list) or not all(isinstance(x, str) for x in v):
            bad.append(f"{where} must be a list of strings")
            return []
        if len(v) > most:
            bad.append(f"{where} has more than {most} items")
        for x in v:
            if not pat.fullmatch(x):
                bad.append(f"{where}: {x!r} is not valid")
        if len(set(v)) != len(v):
            bad.append(f"{where} lists an item twice")
        return v

    def flag(v, where):
        if not isinstance(v, bool):
            bad.append(f"{where} must be true or false")

    if not isinstance(rec, dict):
        return ["the record must be a JSON object"]
    for k in sorted(set(rec) - KEYS):
        bad.append(f"{k} is not a known key (host keys such as the state dir come from the name)")
    if rec.get("schema") != 1:
        bad.append("schema must be 1")

    n = rec.get("name")
    if not isinstance(n, str) or not NAME.fullmatch(n) or "--" in n:
        bad.append("name must match ^[a-z][a-z0-9-]{1,30}$, with no -- (it separates a team's secrets)")
    else:
        if name is not None and n != name:
            bad.append(f"name {n!r} does not match the record's file name {name!r}")
        reserved = RESERVED | set(os.environ.get("FXA_RESERVED_TEAMS", "").split())
        if n in reserved:
            bad.append(f"name {n!r} is reserved (a built-in team, or a folder the host keeps under ~/.claude/state)")
        # A non-active fxa record stops every FxA routine, and its admins replace the bot's env list.
        if n == "fxa" and rec.get("status", "draft") != "active":
            bad.append("the FxA team record must be active: create it with FXA_TEAMS_SKIP_TEST=1 profile create")

    if "label" in rec and (not isinstance(rec["label"], str) or not LABEL.fullmatch(rec["label"])):
        bad.append("label must be 1 to 40 letters, digits, spaces or ._()-")
    if rec.get("status", "draft") not in ("draft", "active", "disabled"):
        bad.append("status must be draft, active or disabled")

    admins = rec.get("admins", [])
    if not isinstance(admins, list):
        bad.append("admins must be a list")
        admins = []
    for i, a in enumerate(admins):
        a = obj(a, f"admins[{i}]", {"slack", "email"})
        if not USER.fullmatch(str(a.get("slack", ""))):
            bad.append(f"admins[{i}].slack must be a Slack user ID")
        if not EMAIL.fullmatch(str(a.get("email", ""))):
            bad.append(f"admins[{i}].email must be an email address")

    # people: each person's Slack user and GitHub login, found by email.
    people = rec.get("people", [])
    if not isinstance(people, list) or len(people) > 500:
        bad.append("people must be a list of at most 500 people")
        people = []
    # A person is an email, a Slack user or both; the roles admin, start and pr feed admins, access.users and pr.users.
    emails, slacks = set(), set()
    for i, p in enumerate(people):
        p = obj(p, f"people[{i}]", {"email", "slack", "github", "admin", "start", "pr"})
        e = p.get("email")
        if e is None and "slack" in p:
            pass
        elif not isinstance(e, str) or not EMAIL.fullmatch(e):
            bad.append(f"people[{i}].email must be an email address")
        elif e.lower() in emails:
            bad.append(f"people lists {e} twice")
        else:
            emails.add(e.lower())
        if "slack" in p and not USER.fullmatch(str(p["slack"])):
            bad.append(f"people[{i}].slack must be a Slack user ID")
        elif "slack" in p and p["slack"] in slacks:
            bad.append(f"people lists the Slack user {p['slack']} twice")
        elif "slack" in p:
            slacks.add(p["slack"])
        for role in ("admin", "start", "pr"):
            if role in p and p[role] is not True:
                bad.append(f"people[{i}].{role} must be true, or left out")
            elif p.get(role) is True and "slack" not in p:
                bad.append(f"people[{i}] needs a Slack user to be {ROLE_WORDS[role]}")
        if "github" in p and (not isinstance(p["github"], str) or not GH_LOGIN.fullmatch(p["github"])):
            bad.append(f"people[{i}].github must be a GitHub login (letters, digits and -)")

    acc = obj(rec.get("access", {}), "access", {"open", "users", "channels", "jira_prefixes"})
    if "open" in acc:
        flag(acc["open"], "access.open")
    strs(acc.get("users", []), "access.users", USER, 200)
    strs(acc.get("channels", []), "access.channels", CHANNEL, 20)
    strs(acc.get("jira_prefixes", []), "access.jira_prefixes", PROJECT, 5)

    # pending: the platform values a team admin asked for. The record's own values stay live until an approval.
    pend = rec.get("pending", {})
    if not isinstance(pend, dict) or set(pend) - set(PLATFORM) - {"jira"} or not pend and "pending" in rec:
        bad.append("pending holds only platform keys: " + ", ".join(PLATFORM) + ", jira")
        pend = {}
    if "jira" in pend and (not isinstance(pend["jira"], dict) or set(pend["jira"]) - set(JIRA_PLATFORM)):
        bad.append("pending.jira holds only " + ", ".join(JIRA_PLATFORM))

    repos = rec.get("repos")
    # A team that no platform admin approved yet has its repos only in pending, and runs nothing.
    if repos is None and isinstance(pend.get("repos"), list) and rec.get("status", "draft") == "draft":
        repos = []
    elif not isinstance(repos, list) or not 1 <= len(repos) <= 8:
        bad.append("repos must list 1 to 8 repos")
        repos = []
    slugs, paths, work, names = set(), set(), set(), set()
    for i, r in enumerate(repos):
        r = obj(r, f"repos[{i}]", {"slug", "path", "role", "base", "default", "aliases", "commits"})
        if "aliases" in r:
            for a in strs(r["aliases"], f"repos[{i}].aliases", ALIAS, 5):
                if a in names:
                    bad.append(f"repos[{i}].aliases: {a!r} names two repos")
                names.add(a)
        s = r.get("slug")
        if not isinstance(s, str) or not SLUG.fullmatch(s) or any(x in (".", "..") for x in s.split("/")):
            bad.append(f"repos[{i}].slug must be owner/name")
            continue
        p = r.get("path", default_path(s))
        if not isinstance(p, str) or not PATH.fullmatch(p):
            bad.append(f"repos[{i}].path must match ^/home/agent/[a-z0-9-]+$")
        if r.get("role") not in ("work", "dep", "data", "ref"):
            bad.append(f"repos[{i}].role must be work, dep, data or ref")
        if not BRANCH.fullmatch(str(r.get("base", "main"))):
            bad.append(f"repos[{i}].base is not a branch name")
        if "default" in r:
            flag(r["default"], f"repos[{i}].default")
        # commits: squash rewrites the PR into one commit; append adds each round's commit on the PR head.
        if r.get("commits", "squash") not in ("squash", "append"):
            bad.append(f"repos[{i}].commits must be squash or append")
        if s.lower() in slugs:
            bad.append(f"repos lists {s} twice")
        if p in paths:
            bad.append(f"two repos use {p}")
        slugs.add(s.lower())
        paths.add(p)
        if r.get("role") == "work":
            work.add(p)
    if repos and not any(isinstance(r, dict) and r.get("role") == "work" for r in repos):
        bad.append("repos needs at least one work repo")

    stack = obj(rec.get("stack", {}), "stack", {"kind", "repo"})
    if stack.get("kind", "none") not in ("fxa", "none"):
        bad.append("stack.kind must be fxa or none")
    # stack.repo names the row the FxA stack runs from: a private fork of FxA, else mozilla/fxa.
    if "repo" in stack and str(stack["repo"]).lower() not in slugs:
        bad.append("stack.repo must be the slug of one of the record's repos")
    elif stack.get("kind") == "fxa" and str(stack.get("repo", "mozilla/fxa")).lower() not in slugs:
        bad.append("stack.kind fxa needs a mozilla/fxa repo row")
    if stack.get("kind", "none") != "fxa" and "stack" not in pend and not str(rec.get("prompts", {}).get("goal_md", "")).strip():
        bad.append("a team without the FxA stack needs prompts.goal_md: FxA's goal names FxA's skills, lint and PR template")

    run = obj(rec.get("runner", {}), "runner", {"backend", "android", "ios", "desktop_url", "runtime"})
    if run.get("backend", "gce") not in ("gce", "firecracker"):
        bad.append("runner.backend must be gce or firecracker")
    if run.get("runtime", "claude") not in ("claude", "codex"):
        bad.append("runner.runtime must be claude or codex")
    if "android" in run:
        flag(run["android"], "runner.android")
    if "ios" in run:
        flag(run["ios"], "runner.ios")
        # An iOS run drives a Mac VM beside its Linux runner: one device per run, and the simulator signs in to the run's FxA stack.
        if run["ios"] is True and run.get("android") is True:
            bad.append("runner.ios and runner.android cannot both be on: a run drives one device")
        if run["ios"] is True and stack.get("kind") != "fxa":
            bad.append("runner.ios needs stack.kind fxa: the simulator signs in to the run's FxA stack")
    if "desktop_url" in run and not DESKTOP.fullmatch(str(run["desktop_url"])):
        bad.append("runner.desktop_url must be http://localhost:<port>/")

    eg = obj(rec.get("egress", {}), "egress", {"requested", "approved"})
    strs(eg.get("requested", []), "egress.requested", HOST, 30)
    for h in strs(eg.get("approved", []), "egress.approved", HOST, 30):
        if any(h == d or h.endswith("." + d) for d in EGRESS_DENY):
            bad.append(f"egress host {h} can take data out with no account, so it is refused")
    strs(rec.get("mcp", []), "mcp", CONNECTOR, 10)

    jira = obj(rec.get("jira", {}), "jira", {"project", "queue", "secret", "usage", "board", "sprint", "done_status", "site", "sprint_field", "core"})
    # jira.core: how a ticket runs. launch: one runner and one /goal for each run. session: one session for the ticket's life.
    if "core" in jira and jira["core"] not in ("launch", "session"):
        bad.append("jira.core must be launch or session")
    # jira.site: the Jira login goes to this host, so only an Atlassian cloud site.
    if "site" in jira and (not isinstance(jira["site"], str) or not re.fullmatch(r"https://[a-z0-9][a-z0-9-]{0,40}\.atlassian\.net", jira["site"])):
        bad.append("jira.site must be https://<name>.atlassian.net")
    if "sprint_field" in jira and (not isinstance(jira["sprint_field"], str) or not re.fullmatch(r"customfield_[0-9]{1,9}", jira["sprint_field"])):
        bad.append("jira.sprint_field must be customfield_<digits>")
    # jira.done_status: the status a merged ticket gets, for a project whose workflow has no "Done".
    if "done_status" in jira and (not isinstance(jira["done_status"], str) or not re.fullmatch(r"[A-Za-z][A-Za-z0-9 ]{0,30}", jira["done_status"])):
        bad.append("jira.done_status must be a Jira status name: 1 to 31 letters, digits or spaces")
    if "project" in jira and not PROJECT.fullmatch(str(jira["project"])):
        bad.append("jira.project must be a Jira project key")
    # jira.board and jira.sprint: a merged ticket goes into the board's active sprint whose name matches.
    if "board" in jira and (not isinstance(jira["board"], str) or not BOARD.fullmatch(jira["board"])):
        bad.append("jira.board must be a Jira board id (digits)")
    if "sprint" in jira:
        if not isinstance(jira["sprint"], str) or not SPRINT.fullmatch(jira["sprint"]):
            bad.append("jira.sprint must be an optional ^ and then 1 to 60 letters, digits, spaces or ._:/()-")
        if "board" not in jira:
            bad.append("jira.sprint needs jira.board")
    if "queue" in jira:
        flag(jira["queue"], "jira.queue")
    if jira.get("queue") and "project" not in jira:
        bad.append("jira.queue needs jira.project")
    if "usage" in jira:
        flag(jira["usage"], "jira.usage")
    # The secret tickets of a project (a level or a secret label) go to this team's private repos.
    if "secret" in jira:
        flag(jira["secret"], "jira.secret")
    if jira.get("secret") is True:
        if jira.get("queue") is not True:
            bad.append("jira.secret needs jira.project and jira.queue: true")
        if acc.get("open") is True:
            bad.append("a team that takes secret tickets cannot be open: set access.open to false and list access.users")
        if acc.get("jira_prefixes"):
            bad.append("a team that takes secret tickets cannot list access.jira_prefixes: a Slack tag of a key starts the public team's session")

    pr = obj(rec.get("pr", {}), "pr", {"open", "reviewers", "users", "labels", "infra_checks", "review_rounds", "rerun_infra",
                                        "admin_review_rounds", "review_quiet_minutes", "squash_rebase", "title_key"})
    # pr.title_key: true puts the ticket's key first in a PR title, as "[KEY-1] fix(x): ...", for a repo whose template asks for it.
    if "title_key" in pr:
        flag(pr["title_key"], "pr.title_key")
    # pr.squash_rebase: true makes a rebase round push one commit on the base, not a "Merge main into" commit.
    if "squash_rebase" in pr:
        flag(pr["squash_rebase"], "pr.squash_rebase")
    # pr.rerun_infra: false stops the one rerun of a red CI job that logs an outside fault.
    if "rerun_infra" in pr:
        flag(pr["rerun_infra"], "pr.rerun_infra")
    # pr.review_rounds: the automatic fix rounds the bot runs on a PR for review bots and CI; 0 always asks.
    if "review_rounds" in pr:
        v = pr["review_rounds"]
        if not isinstance(v, int) or isinstance(v, bool) or not 0 <= v <= 5:
            bad.append("pr.review_rounds must be 0 to 5")
    # pr.admin_review_rounds: rounds for a team admin's comments; pr.review_quiet_minutes: no round while a person still reviews.
    for k, most in (("admin_review_rounds", 20), ("review_quiet_minutes", 120)):
        if k in pr:
            v = pr[k]
            if not isinstance(v, int) or isinstance(v, bool) or not 0 <= v <= most:
                bad.append(f"pr.{k} must be 0 to {most}")
    # pr.infra_checks: "check=log text" rules; a failed check whose log has the text is the repo's fault, not the PR's.
    if "infra_checks" in pr:
        strs(pr["infra_checks"], "pr.infra_checks", INFRA, 5)
    # pr.labels: GitHub labels added to the team's PRs beside "auto", which the pipeline tracks its PRs by.
    if "labels" in pr:
        strs(pr["labels"], "pr.labels", GH_LABEL, 5)
    if "open" in pr:
        flag(pr["open"], "pr.open")
    # pr.users: the Slack users who may open a PR from Slack, beside the team admins. None listed: anyone who can steer.
    if "users" in pr:
        strs(pr["users"], "pr.users", USER, 200)
    if "reviewers" in pr and not REVIEWERS.fullmatch(str(pr["reviewers"])):
        bad.append("pr.reviewers must be a GitHub team or user name")

    # release: the only workflows of the work repo that the host dispatches for an agent's release ask.
    if "release" in rec:
        rel = obj(rec["release"], "release", {"workflow", "smoke_workflow"})
        for k in ("workflow", "smoke_workflow"):
            if (k in rel or k == "workflow") and (not isinstance(rel.get(k), str) or not WORKFLOW.fullmatch(rel[k])):
                bad.append(f"release.{k} must be a workflow file name, for example release-stage.yml")

    caps = obj(rec.get("caps", {}), "caps", {"launches_per_day", "usd_per_day", "usd_per_month", "usd_per_run", "runners", "run_minutes", "stall_minutes"})
    # caps.run_minutes: when Google deletes a pipeline runner. caps.stall_minutes: a run with no new file for this long is stalled.
    for k, least, most in (("run_minutes", 30, 240), ("stall_minutes", 10, 60)):
        if k in caps and (not isinstance(caps[k], int) or isinstance(caps[k], bool) or not least <= caps[k] <= most):
            bad.append(f"caps.{k} must be {least} to {most}")
    if "runners" in caps:
        most, v = ceiling("TEAM_CAP_RUNNERS", 8), caps["runners"]
        if not isinstance(v, int) or isinstance(v, bool) or not 1 <= v <= most:
            bad.append(f"caps.runners must be 1 to {most}")
    # caps.usd_per_run: one run's or one session's spend. A team sets it below the host's cap, never above.
    for k, env_key, default in (("usd_per_day", "TEAM_CAP_USD_PER_DAY", 200), ("usd_per_month", "TEAM_CAP_USD_PER_MONTH", 3000), ("usd_per_run", "FXA_LLM_RUN_CAP_USD", 50)):
        if k in caps:
            most, v = ceiling(env_key, default), caps[k]
            if not isinstance(v, (int, float)) or isinstance(v, bool) or not 0 < v <= most:
                bad.append(f"caps.{k} must be more than 0 and at most {most}")
    if "launches_per_day" in caps:
        most = ceiling("TEAM_CAP_LAUNCHES_PER_DAY", 40)
        v = caps["launches_per_day"]
        if not isinstance(v, int) or isinstance(v, bool) or not 0 <= v <= most:
            bad.append(f"caps.launches_per_day must be 0 to {most}")

    pro = obj(rec.get("prompts", {}), "prompts", set(PROMPTS))
    for k, (_, most) in PROMPTS.items():
        if k in pro and (not isinstance(pro[k], str) or len(pro[k].encode()) > most):
            bad.append(f"prompts.{k} must be text of at most {most} bytes")

    skills = strs(rec.get("skills", []), "skills", SCRIPT, 20)
    for k in sorted(set(skills) - catalog()):
        bad.append(f"skill {k!r} is not on skills/team-catalog.txt")
    if "boot" in rec:
        boot = obj(rec["boot"], "boot", {"script", "sha256"})
        sc, pin = str(boot.get("script", "")), str(boot.get("sha256", ""))
        path = os.path.join(REPO, "boot", sc + ".sh")
        if not SCRIPT.fullmatch(sc) or not os.path.isfile(path):
            bad.append("boot.script must name a script in boot/ of this repo")
        elif not SHA.fullmatch(pin):
            bad.append("boot.sha256 must be the script's SHA-256")
        elif file_sha(path) != pin:
            bad.append(f"boot/{sc}.sh changed since it was pinned: review it, then pin {file_sha(path)}")

    if "setup" in rec:
        su = obj(rec["setup"], "setup", {"tools", "install", "services", "run", "verify"})
        for k in sorted(set(strs(su.get("tools", []), "setup.tools", SCRIPT, 10)) - tools()):
            bad.append(f"tool {k!r} is not in tools/ of this repo")
        parts = {"services": obj(su.get("services", {}), "setup.services", {"up", "down"}), "run": obj(su.get("run", {}), "setup.run", {"command", "health"}),
                 "verify": obj(su.get("verify", {}), "setup.verify", {"quality", "unit", "integration"})}
        for a, b, _ in SETUP_ENV:
            v = su.get(a) if b is None else parts[a].get(b)
            if v is not None and (not isinstance(v, str) or not (HEALTH if b == "health" else COMMAND).fullmatch(v)):
                bad.append(f"setup.{a}{'.' + b if b else ''} must be " + ("http://localhost:<port>/<path>" if b == "health" else "one line of at most 200 printable ASCII characters"))
        if stack.get("kind") == "fxa":
            bad.append("setup is for a team without the FxA stack: the FxA stack sets itself up")

    # Secrets are names in Secret Manager, never values, and only the team's own: fxa-team-<name>--<what>.
    # The -- is not allowed in a team name, so team pay cannot name a secret of team pay-x.
    sec = obj(rec.get("secrets", {}), "secrets", {"jira", "runtime"})
    if "jira" in sec and isinstance(n, str):
        if not re.fullmatch(rf"^fxa-team-{re.escape(n)}--[a-z0-9]+(-[a-z0-9]+)*$", str(sec["jira"])):
            bad.append(f"secrets.jira must be a Secret Manager name fxa-team-{n}--<what>")
    runtime = sec.get("runtime", [])
    if not isinstance(runtime, list) or len(runtime) > 10:
        bad.append("secrets.runtime must list at most 10 secrets")
        runtime = []
    for i, r in enumerate(runtime):
        r = obj(r, f"secrets.runtime[{i}]", {"secret", "path"})
        sp, pp = str(r.get("secret", "")), str(r.get("path", ""))
        if not isinstance(n, str) or not re.fullmatch(rf"^fxa-team-{re.escape(n)}--[a-z0-9]+(-[a-z0-9]+)*$", sp):
            bad.append(f"secrets.runtime[{i}].secret must be a Secret Manager name fxa-team-{n}--<what>")
        # Inside one of the team's own repo folders, so it lands where the stack reads it and nowhere else.
        if not re.fullmatch(r"^/home/agent/[a-z0-9-]+/[A-Za-z0-9._/-]{1,150}$", pp) or ".." in pp \
                or "/".join(pp.split("/")[:4]) not in paths:
            bad.append(f"secrets.runtime[{i}].path must be a file inside one of the team's repo folders")
        # A work repo's files go back to the host and into its PR; a runner's .git/info/exclude does not.
        elif "/".join(pp.split("/")[:4]) in work:
            bad.append(f"secrets.runtime[{i}].path is in a work repo, whose files can ship in a PR: use a dep, data or ref repo")

    for k in ("created", "updated"):
        if k in rec:
            st = obj(rec[k], k, {"by", "at"})
            if not EMAIL.fullmatch(str(st.get("by", ""))) or not STAMP.fullmatch(str(st.get("at", ""))):
                bad.append(f"{k} needs by (an email) and at (a UTC time)")
    if pend:
        bad += [f"pending: {b}" for b in check(proposed(rec), name) if b not in bad]
    return bad


def platform(rec):
    out = {k: rec[k] for k in PLATFORM if k in rec}
    jira = {k: v for k, v in rec["jira"].items() if k in JIRA_PLATFORM} if isinstance(rec.get("jira"), dict) else {}
    return {**out, **({"jira": jira} if jira else {})}


def proposed(rec):
    """The record as it is after an approval: each pending value in place (null removes the key)."""
    out = {k: v for k, v in rec.items() if k != "pending"}
    pend = rec.get("pending")
    for k, v in (pend.items() if isinstance(pend, dict) else ()):
        if k == "jira":
            out["jira"] = {**{a: b for a, b in (out.get("jira") or {}).items() if a not in JIRA_PLATFORM}, **(v if isinstance(v, dict) else {})}
            if not out["jira"]:
                del out["jira"]
        elif v is None:
            out.pop(k, None)
        else:
            out[k] = v
    return out


def hold(new, old=None):
    """A team admin's write: the team's own keys from new, the platform keys from old, and each platform
    value that new changes in pending. new is the record the admin wants, with or without a pending block."""
    new = proposed(new)
    want, live = platform(new), platform(old or {})
    out = {k: v for k, v in new.items() if k not in PLATFORM}
    jira = {**{a: b for a, b in (new.get("jira") or {}).items() if a not in JIRA_PLATFORM}, **live.get("jira", {})}
    out.pop("jira", None)
    if jira:
        out["jira"] = jira
    out.update({k: live[k] for k in PLATFORM if k in live})
    pend = {k: want.get(k, {} if k == "jira" else None) for k in PLATFORM + ("jira",) if want.get(k) != live.get(k)}
    if pend:
        out["pending"] = pend
    return out


def default_path(slug):
    return "/home/agent/" + re.sub(r"[^a-z0-9-]", "-", slug.split("/")[-1].lower())


ROLE_WORDS = {"admin": "a team admin", "start": "able to start the team", "pr": "able to open a PR"}


def effective(rec):
    """The record with admins, access.users and pr.users derived from the people roles, joined with the old fields,
    so the bot's index and every reader keep their shape while a record moves to roles."""
    people = [p for p in rec.get("people") or [] if isinstance(p, dict)]
    out = dict(rec)
    admins = [a for a in rec.get("admins") or [] if isinstance(a, dict)]
    have = {a.get("slack") for a in admins}
    out["admins"] = admins + [{"slack": p["slack"], "email": p.get("email", "")} for p in people if p.get("admin") is True and p["slack"] not in have]

    def ids(old, role):
        seen = list(old or [])
        return seen + [p["slack"] for p in people if p.get(role) is True and p["slack"] not in seen]
    out["access"] = {**(rec.get("access") or {}), "users": ids((rec.get("access") or {}).get("users"), "start")}
    out["pr"] = {**(rec.get("pr") or {}), "users": ids((rec.get("pr") or {}).get("users"), "pr")}
    return out


def migrate(rec):
    """Fold the old admins, access.users and pr.users into people roles, and drop the old fields."""
    people = [dict(p) for p in rec.get("people") or [] if isinstance(p, dict)]

    def row(slack, email=""):
        for p in people:
            if p.get("slack") == slack or (email and str(p.get("email", "")).lower() == email.lower()):
                p.setdefault("slack", slack)
                return p
        p = {**({"email": email} if email else {}), "slack": slack}
        people.append(p)
        return p
    for a in rec.get("admins") or []:
        row(a["slack"], a.get("email", ""))["admin"] = True
    for u in (rec.get("access") or {}).get("users") or []:
        row(u)["start"] = True
    for u in (rec.get("pr") or {}).get("users") or []:
        row(u)["pr"] = True
    out = {k: v for k, v in rec.items() if k != "admins"}
    out["people"] = people
    if "access" in rec:
        out["access"] = {k: v for k, v in rec["access"].items() if k != "users"}
    if "pr" in rec:
        out["pr"] = {k: v for k, v in rec["pr"].items() if k != "users"}
    return out


def env(rec):
    """The PIPE_* values the controller reads today, from a valid record."""
    # FxA's slug goes out as mozilla/fxa however the record wrote it: the runner's tree setup compares it as written.
    repos = [dict(r, slug="mozilla/fxa") if r["slug"].lower() == "mozilla/fxa" else r for r in rec["repos"]]
    yield "PIPE_LABEL", rec.get("label", rec["name"])
    for r in repos:
        base = f" {r['base']}" if r.get("base") else ""
        yield "REPO", f"{r['slug']} {r.get('path', default_path(r['slug']))} {r['role']}{base}"
    work = [r for r in repos if r["role"] == "work"]
    yield "PIPE_BASE_BRANCH", work[0].get("base", "main")
    # Only rows marked default: a value makes every session a trees session, which a one-repo team is not.
    default = " ".join(r["slug"] for r in repos if r.get("default"))
    if default:
        yield "PIPE_STACK_DEFAULT", default
    append = " ".join(r["slug"] for r in repos if r.get("commits") == "append")
    if append:
        yield "PIPE_APPEND_REPOS", append
    alias = " ".join(f"{r['slug']}={','.join(r['aliases'])}" for r in work if r.get("aliases"))
    if alias:
        yield "PIPE_REPO_ALIASES", alias
    if rec.get("stack", {}).get("kind") == "fxa":
        want = str(rec["stack"].get("repo", "mozilla/fxa")).lower()
        fxa = next(r for r in repos if r["slug"].lower() == want)  # check() compares lowercase too
        yield "PIPE_STACK_DIR", fxa.get("path", default_path(fxa["slug"]))
    else:
        yield "PIPE_NO_STACK", "1"
    run = rec.get("runner", {})
    yield "PIPE_VM_BACKEND", run.get("backend", "gce")
    if run.get("android"):
        yield "PIPE_ANDROID", "1"
    if run.get("ios"):
        yield "PIPE_IOS", "1"
    if run.get("desktop_url"):
        yield "PIPE_DESKTOP_URL", run["desktop_url"]
    if run.get("runtime"):
        yield "PIPE_AGENT_RUNTIME", run["runtime"]
    yield "PIPE_EGRESS_EXTRA", " ".join(rec.get("egress", {}).get("approved", []))
    # Always set, so a team without connectors gets none, not the bot's FxA set.
    yield "PIPE_MCP", ",".join(rec.get("mcp", []))
    # The Slack connector reads the team's own channels, not FxA's.
    if rec.get("access", {}).get("channels"):
        yield "PIPE_SLACK_CHANNELS", " ".join(rec["access"]["channels"])
    # The release and smoke ask verbs dispatch only these.
    if rec.get("release"):
        yield "PIPE_RELEASE_WORKFLOW", rec["release"]["workflow"]
        if rec["release"].get("smoke_workflow"):
            yield "PIPE_SMOKE_WORKFLOW", rec["release"]["smoke_workflow"]
    jira = rec.get("jira", {})
    if jira.get("project"):
        yield "PIPE_JIRA_PROJECT", jira["project"]
    if jira.get("site"):
        yield "PIPE_JIRA_SITE", jira["site"]
    if jira.get("sprint_field"):
        yield "PIPE_JIRA_SPRINT_FIELD", jira["sprint_field"]
    if jira.get("board"):
        yield "PIPE_JIRA_BOARD", jira["board"]
    if jira.get("sprint"):
        yield "PIPE_JIRA_SPRINT_MATCH", jira["sprint"]
    if jira.get("done_status"):
        yield "PIPE_JIRA_DONE_STATUS", jira["done_status"]
    if jira.get("core") == "session":
        yield "PIPE_CORE", "session"

    # The engineer adds ai-fixme to any ticket; a secret team's states are ai-fixme-private-<state>.
    if jira.get("secret") is True:
        yield "PIPE_SECRET_TICKETS", "1"
        yield "PIPE_QUEUE_LABEL", "ai-fixme"
        yield "PIPE_LABEL_PREFIX", "ai-fixme-private"
    # A team whose Jira comments sync to a public place keeps time, tokens and cost out of the merged comment.
    if jira.get("usage") is False:
        yield "PIPE_MERGE_USAGE", "0"
    pr = rec.get("pr", {})
    yield "PIPE_PR_OPEN", "1" if pr.get("open", True) else "0"
    if pr.get("reviewers"):
        yield "PIPE_PR_TEAM", pr["reviewers"]
    if pr.get("labels"):
        yield "PIPE_PR_LABELS", ",".join(pr["labels"])
    if pr.get("infra_checks"):
        yield "PIPE_INFRA_CHECKS", ",".join(pr["infra_checks"])
    if pr.get("rerun_infra") is False:
        yield "PIPE_RERUN_INFRA", "0"
    if pr.get("title_key") is True:
        yield "PIPE_PR_TITLE_KEY", "1"
    if pr.get("squash_rebase") is True:
        yield "PIPE_SQUASH_REBASE", "1"
    yield "PIPE_REVIEW_ROUNDS", str(pr.get("review_rounds", 2))
    yield "PIPE_ADMIN_REVIEW_ROUNDS", str(pr.get("admin_review_rounds", 10))
    yield "PIPE_REVIEW_QUIET_S", str(pr.get("review_quiet_minutes", 15) * 60)
    if rec.get("skills"):
        yield "PIPE_TEAM_SKILLS", " ".join(rec["skills"])
    su = rec.get("setup", {})
    if su.get("tools"):
        yield "PIPE_SETUP_TOOLS", " ".join(su["tools"])
    for a, b, key in SETUP_ENV:
        v = su.get(a) if b is None else su.get(a, {}).get(b)
        if v:
            yield key, v
    if rec.get("boot"):
        yield "PIPE_BOOT_SCRIPT", rec["boot"]["script"]
        yield "PIPE_BOOT_SHA256", rec["boot"]["sha256"]
    if rec.get("secrets", {}).get("runtime"):
        yield "PIPE_RUNTIME_SECRETS", " ".join(f"{r['secret']}={r['path']}" for r in rec["secrets"]["runtime"])
    if rec.get("secrets", {}).get("jira"):
        yield "PIPE_JIRA_SECRET", rec["secrets"]["jira"]
    if "launches_per_day" in rec.get("caps", {}):
        yield "PIPE_MAX_LAUNCHES_PER_DAY", str(rec["caps"]["launches_per_day"])
    if "run_minutes" in rec.get("caps", {}):
        yield "PIPE_RUN_SECONDS", str(rec["caps"]["run_minutes"] * 60)
    if "stall_minutes" in rec.get("caps", {}):
        yield "PIPE_STALL_MINUTES", str(rec["caps"]["stall_minutes"])
    if "usd_per_run" in rec.get("caps", {}):
        yield "PIPE_TEAM_USD_RUN", str(rec["caps"]["usd_per_run"])
    if "usd_per_day" in rec.get("caps", {}):
        yield "PIPE_TEAM_USD_DAY", str(rec["caps"]["usd_per_day"])
    if "usd_per_month" in rec.get("caps", {}):
        yield "PIPE_TEAM_USD_MONTH", str(rec["caps"]["usd_per_month"])
    if "runners" in rec.get("caps", {}):
        yield "PIPE_MAX_LAUNCHES_GCE", str(rec["caps"]["runners"])


def unique(rec, folder):
    """Clashes with the other teams. FXA_BUILTIN_JIRA holds the built-in teams' "PROJECT:team" pairs."""
    bad, mine = [], rec["name"]
    taken = dict(p.split(":", 1) for p in os.environ.get("FXA_BUILTIN_JIRA", "").split() if ":" in p)
    secret = {}  # project -> the one team that takes its secret tickets
    chans = {}
    for f in sorted(os.listdir(folder)) if os.path.isdir(folder) else []:
        if not f.endswith(".json") or f == "index.json" or f[:-5] == mine:
            continue
        try:
            other = load(os.path.join(folder, f))
        except SystemExit:
            continue
        oj = other.get("jira", {})
        if oj.get("secret") is True and oj.get("project"):
            secret.setdefault(oj["project"], other.get("name", f[:-5]))
            oj = {}
        for p in [oj.get("project")] + other.get("access", {}).get("jira_prefixes", []):
            if p:
                taken.setdefault(p, other.get("name", f[:-5]))
        for c in other.get("access", {}).get("channels", []):
            chans.setdefault(c, other.get("name", f[:-5]))
    acc, mj = rec.get("access", {}), rec.get("jira", {})
    if mj.get("secret") is True:
        p = mj.get("project")
        if p and secret.get(p, mine) != mine:
            bad.append(f"Jira project {p}'s secret tickets belong to team {secret[p]}: remove jira.secret, or use a different jira.project")
        mj = {}
    for p in {mj.get("project")} | set(acc.get("jira_prefixes", [])):
        if p and taken.get(p, mine) != mine:
            bad.append(f"Jira project {p} belongs to team {taken[p]}")
    for c in acc.get("channels", []):
        if chans.get(c, mine) != mine:
            bad.append(f"channel {c} belongs to team {chans[c]}")
    return bad


def stamp(rec, actor, at, old=None):
    by = {"by": actor, "at": at} if EMAIL.fullmatch(actor) and STAMP.fullmatch(at) else None
    if old and "created" in old:
        rec["created"] = old["created"]
    elif by:
        rec["created"] = by
    if by:
        rec["updated"] = by
    return rec


def users(db=None):
    """The users table of fxa.db by email: {email: {slack, github, status}}. No store or no table gives {}, and
    every record then reads as it is stored."""
    import sqlite3
    db = db or os.environ.get("FXA_DB") or os.path.expanduser("~/.claude/state/fxa.db")
    try:
        con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=5)
        try:
            rows = con.execute("SELECT email, slack, github, status, slack_dev FROM users").fetchall()
        finally:
            con.close()
    except sqlite3.Error:
        return {}
    return {e: {"slack": s, "github": g, "status": st, "slack_dev": d} for e, s, g, st, d in rows}


def resolve(rec, known):
    """The record joined with the users table: a person's Slack user and GitHub login come from their user row, and
    a disabled user has no role on the team, in people or in the old admins, access.users and pr.users. The dev bot
    reads the same index, so a user with a dev Slack user gets a second row with the same roles."""
    if not known:
        return rec
    off = {s for u in known.values() if u["status"] == "disabled" for s in (u["slack"], u.get("slack_dev")) if s}
    by_slack = {s: u for u in known.values() for s in (u["slack"], u.get("slack_dev")) if s}
    gone = {e for e, u in known.items() if u["status"] == "disabled"}
    people = []
    for p in rec.get("people") or []:
        if not isinstance(p, dict):
            continue
        # A row with no email is the user whose Slack user it names.
        u = known.get(str(p.get("email") or "").lower()) or (None if p.get("email") else by_slack.get(p.get("slack")))
        if u:
            p = {**p, **{k: u[k] for k in ("slack", "github") if u[k]}}
        if (u and u["status"] == "disabled") or p.get("slack") in off:
            continue
        people.append(p)
        if u and u.get("slack_dev") and u["slack_dev"] != p.get("slack"):
            people.append({**p, "slack": u["slack_dev"]})
    out = {**rec, "people": people}
    if "admins" in rec:
        out["admins"] = [a for a in rec["admins"] if isinstance(a, dict) and a.get("slack") not in off and str(a.get("email") or "").lower() not in gone]
    for k in ("access", "pr"):
        if isinstance(rec.get(k), dict) and "users" in rec[k]:
            out[k] = {**rec[k], "users": [s for s in rec[k]["users"] or [] if s not in off]}
    return out


def index(folder, known=None):
    """One entry for each valid record: what the bot and the dashboard read without loading a team."""
    known = users() if known is None else known
    teams = {}
    for f in sorted(os.listdir(folder)) if os.path.isdir(folder) else []:
        if not f.endswith(".json") or f == "index.json":
            continue
        try:
            rec = load(os.path.join(folder, f))
        except SystemExit:
            continue
        if check(rec, f[:-5]):
            continue
        rec = effective(resolve(rec, known))
        gen = ""
        try:
            with open(os.path.join(folder, f[:-5] + ".gen"), encoding="utf-8") as g:
                gen = g.read().strip()
        except OSError:
            pass
        teams[rec["name"]] = {"label": rec.get("label", rec["name"]), "status": rec.get("status", "draft"),
                              "generation": gen, "access": rec.get("access", {}),
                              "admins": [a["slack"] for a in rec.get("admins", [])], "pr_users": rec.get("pr", {}).get("users", []),
                              "review_rounds": rec.get("pr", {}).get("review_rounds", 2),
                              "jira": rec.get("jira", {}).get("project", ""), "queue": rec.get("jira", {}).get("queue") is True,
                              "secret": rec.get("jira", {}).get("secret") is True,
                              "site": rec.get("jira", {}).get("site", ""),
                              "fxa_stack": rec.get("stack", {}).get("kind") == "fxa",
                              "repos": [r["slug"] for r in rec.get("repos", []) if isinstance(r, dict) and r.get("slug")],
                              "pending": sorted(rec.get("pending", {}))}
    # The bot answers none of these, whatever its env lists say.
    return {"schema": 1, "teams": teams, "disabled": sorted(s for u in known.values() if u["status"] == "disabled" for s in (u["slack"], u.get("slack_dev")) if s)}


def load(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError) as e:
        sys.exit(f"{path}: cannot read the record: {e}")


def options():
    """What the dashboard's team forms offer: the cap ceilings, the skill catalog, the boot scripts with their
    pins, and the MCP gateway's connector names (names only, never a URL or a header; None when unread)."""
    conf = os.environ.get("MCP_GATEWAY_CONFIG") or os.path.expanduser("~/.config/fxa/mcp-gateway.json")
    try:
        with open(conf, encoding="utf-8") as f:
            conns = sorted(k for k in (json.load(f).get("connectors") or {}) if CONNECTOR.fullmatch(k))
    except (OSError, ValueError, AttributeError):
        conns = None
    bdir = os.path.join(REPO, "boot")
    boot = [{"script": f[:-3], "sha256": file_sha(os.path.join(bdir, f))} for f in sorted(os.listdir(bdir))
            if f.endswith(".sh") and SCRIPT.fullmatch(f[:-3])] if os.path.isdir(bdir) else []
    return {"caps": {"usd_per_day": ceiling("TEAM_CAP_USD_PER_DAY", 200), "usd_per_month": ceiling("TEAM_CAP_USD_PER_MONTH", 3000), "usd_per_run": ceiling("FXA_LLM_RUN_CAP_USD", 50),
                     "launches_per_day": ceiling("TEAM_CAP_LAUNCHES_PER_DAY", 40), "runners": ceiling("TEAM_CAP_RUNNERS", 8)},
            "skills": sorted(catalog()), "tools": sorted(tools()), "connectors": conns, "boot": boot, "egress_deny": list(EGRESS_DENY)}


def main(argv):
    if argv[1:] == ["options"]:
        print(json.dumps(options()))
        return 0
    if len(argv) < 3 or argv[1] not in ("validate", "env", "prompts", "unique", "stamp", "index", "migrate", "hold", "proposed"):
        sys.exit(__doc__)
    cmd, path = argv[1], argv[2]
    if cmd == "index":
        print(json.dumps(index(path), indent=1, sort_keys=True))
        return 0
    rec = load(path)
    name = argv[3] if len(argv) > 3 and cmd in ("validate", "env") else None
    bad = check(rec, name)
    if bad:
        print("\n".join(f"{os.path.basename(path)}: {b}" for b in bad), file=sys.stderr)
        return 1
    if cmd == "unique":
        clash = unique(rec, argv[3])
        if clash:
            print("\n".join(f"{os.path.basename(path)}: {c}" for c in clash), file=sys.stderr)
            return 1
    elif cmd == "stamp":
        old = load(argv[5]) if len(argv) > 5 and os.path.exists(argv[5]) else None
        print(json.dumps(stamp(rec, argv[3], argv[4], old), indent=1))
    elif cmd == "migrate":
        print(json.dumps(migrate(rec), indent=1))
    elif cmd == "proposed":
        print(json.dumps(proposed(rec), indent=1))
    elif cmd == "hold":
        old = load(argv[3]) if len(argv) > 3 else None
        # A team with no admin has nobody who may change it but a platform admin.
        if not effective(proposed(rec))["admins"]:
            print(f"{os.path.basename(path)}: a team needs at least one team admin", file=sys.stderr)
            return 1
        print(json.dumps(hold(rec, old), indent=1))
    elif cmd == "env" and "repos" not in rec:
        print(f"{os.path.basename(path)}: team {rec['name']} waits for a platform admin's approval, so it runs nothing yet", file=sys.stderr)
        return 1
    elif cmd == "env":
        for k, v in env(rec):
            print(f"{k}\t{v}")
    elif cmd == "prompts":
        out = argv[3]
        os.makedirs(out, exist_ok=True)
        for k, (fname, _) in PROMPTS.items():
            target = os.path.join(out, fname)
            text = rec.get("prompts", {}).get(k, "")
            if text:
                # A launch can read the file while a load rewrites it: write beside it and rename,
                # and leave an unchanged file alone.
                body = text if text.endswith("\n") else text + "\n"
                try:
                    with open(target, encoding="utf-8") as f:
                        if f.read() == body:
                            continue
                except OSError:
                    pass
                tmp = f"{target}.tmp{os.getpid()}"
                with open(tmp, "w", encoding="utf-8") as f:
                    f.write(body)
                os.replace(tmp, target)
            elif os.path.exists(target):
                os.remove(target)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
