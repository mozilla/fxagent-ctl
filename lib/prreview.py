#!/usr/bin/env python3
"""A PR review run (routine on='pr-comment'): who may ask, and the GitHub review the host posts from the agent's block.

  prreview.py asked <body>                          exit 0 when the comment body asks for a review
  prreview.py focus <body>                          print the asker's focus: the text after the phrase on its line
  prreview.py starter <teams dir> <team> <login>    exit 0 and print the email when the GitHub login is an active
                                                    person of the team who may start a session
  prreview.py render <report> <diff> <sha> <asker> <footer>
      {review: the POST body for /pulls/<n>/reviews, result: what History keeps}; exit 1 with one ERROR line when the
      report has no good fxa-review block

Run with python3 -I.
"""
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

# A line that starts with the phrase, outside a code block. A quoted line starts with '>' and does not match.
PHRASE = re.compile(r"^[ \t]*@fxagent-app[ \t]+review\b[ \t]*(.*)$", re.I | re.M)
INVISIBLE = re.compile("[\u200b-\u200f\u202a-\u202e\u2060-\u2064\ufeff]")
FENCE = re.compile(r"^[ \t]*(```|~~~).*?^[ \t]*\1[ \t]*$", re.S | re.M)
LOGIN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9-]{0,38}$")
PATH = re.compile(r"^[A-Za-z0-9_.@/+-]{1,300}$")
SHA = re.compile(r"^[0-9a-f]{40}$")
# Most severe first: the body lists the findings in this order.
SEVERITY = ("critical", "major", "minor", "nit")
CATEGORY = ("correctness", "security", "tests", "performance", "maintainability")
RISK = ("low", "medium", "high")
URL = re.compile(r"(?i)(?:[a-z0-9+.-]*://|www\.)\S*")
MDLINK = re.compile(r"\[([^\]]*)\]\([^)]*\)")
MOST = 10
# Below this, the agent is not sure enough for a person to spend time on the finding.
CONFIDENT = 6
SUGGEST_LINES = 10
MARKER = "<!-- fxagent-review:v1 -->"


def asked(body):
    return bool(PHRASE.search(FENCE.sub("", body or "")))


def focus(body):
    """What the asker wants the review to look at, as plain text of at most 200 characters; '' for none."""
    m = PHRASE.search(FENCE.sub("", body or ""))
    s = re.sub(r"\s+", " ", INVISIBLE.sub("", m.group(1) if m else "")).strip()
    return s[:200]


def starter(folder, team, login):
    """The email of the team's person with this GitHub login who may start a session (start or admin), after the
    users table (a disabled user is gone); None otherwise."""
    import team_record
    path = os.path.join(folder, f"{team}.json")
    try:
        with open(path, encoding="utf-8") as f:
            rec = team_record.resolve(team_record.migrate(json.load(f)), team_record.users())
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return None
    for p in rec.get("people") or []:
        if isinstance(p, dict) and str(p.get("github") or "").lower() == login.lower() and (p.get("start") is True or p.get("admin") is True):
            return str(p.get("email") or p.get("slack") or login)
    return None


def lines(diff):
    """{path: {line numbers of the new file that the diff shows}}: GitHub takes a review comment only on those."""
    out, path, n = {}, None, 0
    for ln in (diff or "").split("\n"):
        if ln.startswith("+++ "):
            p = ln[4:].strip()
            path = p[2:] if p.startswith("b/") else None
            continue
        if ln.startswith("--- ") or ln.startswith("diff --git"):
            continue
        m = re.match(r"^@@ -[0-9]+(?:,[0-9]+)? \+([0-9]+)(?:,[0-9]+)? @@", ln)
        if m:
            n = int(m.group(1))
            continue
        if path is None or not n:
            continue
        if ln.startswith("+") or ln.startswith(" "):
            out.setdefault(path, set()).add(n)
            n += 1
    return out


def text(v, most):
    """The agent's text as inert markdown: no link, no raw HTML, no @mention, capped."""
    s = MDLINK.sub(r"\1", v) if isinstance(v, str) else ""
    s = URL.sub("(link removed)", s).replace("<", "&lt;").replace("@", "@\u200b").strip()
    return s if len(s) <= most else s[:most - 1].rstrip() + "…"


def block(report):
    blocks = list(re.finditer(r"```fxa-review[ \t]*\n(.*?)\n[ \t]*```", report or "", re.S))
    if not blocks:
        raise ValueError("the report has no fxa-review block")
    try:
        j = json.loads(blocks[-1].group(1))
    except ValueError:
        raise ValueError("the fxa-review block is not JSON") from None
    if not isinstance(j, dict) or not text(j.get("summary"), 3000):
        raise ValueError("the fxa-review block has no summary")
    return j


def cell(v, most):
    return text(v, most).replace("|", "\\|").replace("\n", " ")


def suggestion(c, path, line, shown):
    """The fields of a GitHub suggested change, or None: at most 10 lines, each line of the range in the diff, and no
    fence in the code. Code in a suggestion block is not rendered, so it needs no link or @mention strip."""
    code, start = c.get("suggestion"), c.get("start_line", line)
    if not isinstance(code, str) or "```" in code or len(code) > 2000 or len(code.split("\n")) > SUGGEST_LINES:
        return None
    if isinstance(start, bool) or not isinstance(start, int) or not 0 < start <= line or line - start >= SUGGEST_LINES:
        return None
    if any(n not in shown.get(path, ()) for n in range(start, line + 1)):
        return None
    return {"code": code.rstrip("\n"), "start": start}


def place(c, shown):
    """(path, line, good, in diff) of a comment's location."""
    path, line = str(c.get("path") or "").removeprefix("./"), c.get("line")
    good = bool(PATH.fullmatch(path)) and ".." not in path.split("/") and isinstance(line, int) and not isinstance(line, bool)
    return path, line, good, good and line in shown.get(path, ())


def render(report, diff, sha, asker, footer):
    """One review in the layout of the common review bots: merge risk and summary, a table of the changes, the findings
    most severe first, and each inline comment headed by its severity, category and title."""
    if not SHA.fullmatch(sha or "") or not LOGIN.fullmatch(asker or ""):
        raise ValueError("bad head SHA or asker")
    j, shown = block(report), lines(diff)
    found, dropped = [], 0
    for c in (j.get("comments") if isinstance(j.get("comments"), list) else [])[:MOST]:
        if not isinstance(c, dict) or not text(c.get("body"), 2000):
            continue
        conf = c.get("confidence")
        if isinstance(conf, (int, float)) and not isinstance(conf, bool) and conf < CONFIDENT:
            dropped += 1
            continue
        sev = c.get("severity") if c.get("severity") in SEVERITY else "minor"
        found.append((SEVERITY.index(sev), sev, c))
    found.sort(key=lambda x: x[0])
    inline, index, other, sec = [], [], [], []
    for n, (_, sev, c) in enumerate(found, 1):
        cat = c.get("category") if c.get("category") in CATEGORY else "correctness"
        if cat == "security":
            sec.append(str(n))
        title = cell(c.get("title"), 120) or cell(c.get("body"), 120)
        head, body = f"**{sev.capitalize()}** · **{cat.capitalize()}**", text(c.get("body"), 2000)
        path, line, good, shows = place(c, shown)
        also = [f"`{p}:{ln}`" for p, ln, g, _ in (place(a, shown) for a in (c.get("also") if isinstance(c.get("also"), list) else [])[:5]
                                                   if isinstance(a, dict)) if g]
        if also:
            body += "\n\nAlso at " + ", ".join(also) + "."
        where = f"`{path}:{line}`" if good else "general"
        if shows:
            post = {"path": path, "line": line, "side": "RIGHT"}
            sg, fix = suggestion(c, path, line, shown), ""
            if sg:
                fix = f"\n\n```suggestion\n{sg['code']}\n```"
                if sg["start"] < line:
                    post.update(start_line=sg["start"], start_side="RIGHT")
            post["body"] = f"{head}\n\n**{title}**\n\n{body}{fix}\n\n<sub>Useful? React 👍 or 👎.</sub>"
            inline.append(post)
            index.append(f"{n}. {head} · {where}: {title}")
        else:
            index.append(f"{n}. {head} · {where}: {title} (outside the diff, see below)")
            other += ["", f"**{n}. {title}** ({where})", "", body]
    risk = j.get("risk") if j.get("risk") in RISK else "medium"
    tests = {True: "yes", False: "no"}.get(j.get("tests"), "not said")
    parts = [f"Review for @{asker}. **Merge risk: {risk.capitalize()}**", "",
             f"Tests in the PR: {tests} · Security: {'see finding ' + ', '.join(sec) if sec else 'no finding'}", "",
             text(j.get("summary"), 3000)]
    rows = [r for r in (j.get("changes") if isinstance(j.get("changes"), list) else [])[:8] if isinstance(r, dict) and cell(r.get("what"), 300)]
    if rows:
        parts += ["", "<details><summary>Changes</summary>", "", "| Files | Change |", "| :-- | :-- |"]
        parts += [f"| {cell(r.get('files'), 200)} | {cell(r.get('what'), 300)} |" for r in rows] + ["", "</details>"]
    if index:
        counts = ", ".join(f"{sum(1 for f in found if f[1] == s)} {s}" for s in SEVERITY if any(f[1] == s for f in found))
        parts += ["", f"**Findings:** {counts}", ""] + index + other
    else:
        parts += ["", "**Findings:** none"]
    checked = [cell(x, 200) for x in (j.get("checked") if isinstance(j.get("checked"), list) else [])[:8] if cell(x, 200)]
    if checked:
        parts += ["", "<details><summary>What was checked</summary>", ""] + [f"- {x}" for x in checked] + ["", "</details>"]
    parts += ["", f"<sub>Reviewed commit `{sha[:7]}`. {footer}</sub>", MARKER]
    review = {"commit_id": sha, "event": "COMMENT", "body": "\n".join(parts), "comments": inline}
    count = lambda xs: {k: xs.count(k) for k in dict.fromkeys(xs)}
    cats = [c.get("category") if c.get("category") in CATEGORY else "correctness" for _, _, c in found]
    return {"review": review, "result": {
        "inline": len(inline), "other": len(found) - len(inline), "dropped": dropped, "risk": risk, "tests": j.get("tests") if isinstance(j.get("tests"), bool) else None,
        "severity": count([s for _, s, _ in found]), "category": count(cats),
        "suggestions": sum(1 for x in inline if "```suggestion" in x["body"]), "checked": len(checked), "sha": sha}}


def main(argv):
    if len(argv) == 3 and argv[1] == "asked":
        return 0 if asked(argv[2]) else 1
    if len(argv) == 3 and argv[1] == "focus":
        print(focus(argv[2]))
        return 0
    if len(argv) == 5 and argv[1] == "starter":
        if not LOGIN.fullmatch(argv[4]):
            return 1
        who = starter(argv[2], argv[3], argv[4])
        if not who:
            return 1
        print(who)
        return 0
    if len(argv) == 7 and argv[1] == "render":
        try:
            with open(argv[2], encoding="utf-8", errors="replace") as f:
                report = f.read()
            with open(argv[3], encoding="utf-8", errors="replace") as f:
                diff = f.read()
            print(json.dumps(render(report, diff, argv[4], argv[5], argv[6])))
        except (OSError, ValueError) as e:
            print(f"ERROR: {e}", file=sys.stderr)
            return 1
        return 0
    sys.exit(__doc__)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
