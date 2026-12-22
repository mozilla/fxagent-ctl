#!/usr/bin/env python3
"""A skill version for the skill store: check a folder, pack it, unpack an archive.

  skill_store.py check <dir> <name>      errors on stderr, exit 1 when any
  skill_store.py pack <dir> <out.tgz>    the same bytes for the same files; prints the version
  skill_store.py unpack <tgz> <dir>      checks each member before it writes
  skill_store.py describe                JSON for a page, from name<TAB>source<TAB>version<TAB>dir lines on stdin
  skill_store.py show <dir>              JSON of a skill's files with their text
  skill_store.py apply <base|''> <record.json> <out> <ext>...   a new folder from a base and a page's edits
"""
import gzip, hashlib, io, json, os, re, subprocess, sys, tarfile

MAX_BYTES, MAX_FILES, MAX_DESC = 200 * 1024, 40, 1024
NAME = re.compile(r"^[a-z][a-z0-9-]{1,40}$")
PART = re.compile(r"^[A-Za-z0-9._-]+$")


def rel_ok(rel):
    parts = rel.split("/")
    return 1 <= len(parts) <= 2 and all(PART.match(p) and p not in (".", "..") for p in parts)


def files(root):
    out = []
    for d, dirs, names in os.walk(root):
        dirs.sort()
        for n in sorted(dirs + names):
            p = os.path.join(d, n)
            out.append((os.path.relpath(p, root).replace(os.sep, "/"), p))
    return out


def check(root, name):
    bad = []
    if not NAME.match(name):
        return [f"skill name {name!r}: lower-case letters, digits and -, 2 to 41 characters"]
    if not os.path.isdir(root):
        return [f"{root} is not a folder"]
    total, count = 0, 0
    for rel, p in files(root):
        if os.path.islink(p):
            bad.append(f"{rel}: a link is not allowed"); continue
        if os.path.isdir(p):
            if "/" in rel or not PART.match(rel):
                bad.append(f"{rel}: one folder level at most, and only letters, digits, . _ -")
            continue
        if not os.path.isfile(p) or not rel_ok(rel):
            bad.append(f"{rel}: only plain files, one folder level at most, and only letters, digits, . _ -"); continue
        count += 1; total += os.path.getsize(p)
        if rel.endswith(".sh"):
            r = subprocess.run(["bash", "-n", p], capture_output=True, text=True)
            if r.returncode:
                bad.append(f"{rel}: bash syntax: {r.stderr.strip().splitlines()[-1] if r.stderr.strip() else 'error'}")
        if rel.endswith(".py"):
            try:
                with open(p, encoding="utf-8") as f:
                    compile(f.read(), rel, "exec")
            except (SyntaxError, ValueError) as e:
                bad.append(f"{rel}: python syntax: {e}")
    if count > MAX_FILES:
        bad.append(f"{count} files; the limit is {MAX_FILES}")
    if total > MAX_BYTES:
        bad.append(f"{total} bytes; the limit is {MAX_BYTES}")
    md = os.path.join(root, "SKILL.md")
    if not os.path.isfile(md) or os.path.islink(md):
        bad.append("SKILL.md is missing")
    else:
        with open(md, encoding="utf-8", errors="replace") as f:
            m = re.match(r"---\n(.*?)\n---\n", f.read(), re.S)
        if not m:
            bad.append("SKILL.md: no frontmatter (--- at the top, then name and description)")
        else:
            fm = m.group(1)
            n = re.search(r"^name:\s*(.+?)\s*$", fm, re.M)
            d = re.search(r"^description:\s*(.*?)(?=^\S[^\n:]*:|\Z)", fm, re.M | re.S)
            if not n or n.group(1).strip("\"'") != name:
                bad.append(f"SKILL.md: name must be {name}")
            if not d or not d.group(1).strip():
                bad.append("SKILL.md: description is missing")
            elif len(d.group(1).strip().encode()) > MAX_DESC:
                bad.append(f"SKILL.md: description is over {MAX_DESC} bytes")
    return bad


def pack(root, out):
    buf = io.BytesIO()
    # No times, owners or gzip header time: the same files give the same version.
    with gzip.GzipFile(fileobj=buf, mode="wb", mtime=0) as gz, tarfile.open(fileobj=gz, mode="w", format=tarfile.PAX_FORMAT) as tar:
        for rel, p in files(root):
            if not os.path.isfile(p) or os.path.islink(p):
                continue
            ti = tarfile.TarInfo(rel)
            ti.size = os.path.getsize(p)
            ti.mode = 0o755 if os.access(p, os.X_OK) else 0o644
            with open(p, "rb") as f:
                tar.addfile(ti, f)
    data = buf.getvalue()
    with open(out, "wb") as f:
        f.write(data)
    return hashlib.sha256(data).hexdigest()[:12]


def unpack(tgz, dest):
    with tarfile.open(tgz, "r:gz") as tar:
        members = tar.getmembers()
        if len(members) > MAX_FILES or sum(m.size for m in members) > MAX_BYTES:
            raise SystemExit("unpack: the archive is over the limits")
        for m in members:
            if not m.isreg() or not rel_ok(m.name):
                raise SystemExit(f"unpack: {m.name!r} is not allowed")
        os.makedirs(dest, exist_ok=True)
        for m in members:
            p = os.path.join(dest, m.name)
            os.makedirs(os.path.dirname(p), exist_ok=True)
            with tar.extractfile(m) as src, open(p, "wb") as f:
                f.write(src.read())
            os.chmod(p, 0o755 if m.mode & 0o100 else 0o644)


def describe(rows):
    """[{name, source, version, description, files: [{path, size}]}] from name<TAB>source<TAB>version<TAB>dir lines."""
    out = []
    for line in rows:
        name, source, version, root = (line.rstrip("\n").split("\t") + ["", "", ""])[:4]
        if not name or not os.path.isdir(root):
            continue
        fs = _plain(root)
        desc = ""
        try:
            with open(os.path.join(root, "SKILL.md"), encoding="utf-8", errors="replace") as f:
                m = re.match(r"---\n(.*?)\n---", f.read(8192), re.S)
            d = re.search(r"^description:[ \t]*(.*(?:\n[ \t]+.*)*)", m.group(1), re.M) if m else None
            desc = " ".join(d.group(1).split()).strip("\"'>|- ") if d else ""
        except OSError:
            pass
        out.append({"name": name, "source": source, "version": version, "description": desc[:1024],
                    "files": [{"path": f, "size": os.path.getsize(p)} for f, p in fs]})
    return out


def _plain(root):
    """A skill's regular files, for a page: no version mark, no installed packages."""
    return [(f, p) for f, p in files(root) if os.path.isfile(p) and f != ".version" and "node_modules/" not in f]


def show(root):
    """A skill's files with their text; a file that is not UTF-8 text, or is past the limit, has none."""
    out = []
    for f, p in _plain(root):
        size, text = os.path.getsize(p), None
        if size <= MAX_BYTES and not os.path.islink(p):
            try:
                with open(p, encoding="utf-8") as fh:
                    text = fh.read()
            except (UnicodeDecodeError, OSError):
                text = None
        out.append({"path": f, "size": size, "exec": os.access(p, os.X_OK), "text": text})
    return out


def apply(base, record, out, ext):
    """Make <out> from the files of <base> (may be empty) and a save record {files: [{path, text}], remove: [path]}.
    Only a path that ends in one of <ext> can change. Errors are returned, and then <out> is not complete."""
    import shutil
    with open(record, encoding="utf-8") as f:
        rec = json.load(f)
    if base:
        shutil.copytree(base, out, symlinks=True, ignore=shutil.ignore_patterns(".version"))
    else:
        os.makedirs(out)
    bad = []
    edits = [(str(x.get("path") or ""), x.get("text")) for x in rec.get("files") or [] if isinstance(x, dict)]
    for rel, text in edits + [(str(r), None) for r in rec.get("remove") or []]:
        if not rel_ok(rel) or not rel.endswith(tuple(ext)):
            bad.append(f"{rel or '?'}: only a file that ends in {' or '.join(ext)} can change here")
        elif text is None:
            if os.path.isfile(os.path.join(out, rel)):
                os.remove(os.path.join(out, rel))
        elif not isinstance(text, str):
            bad.append(f"{rel}: the text is not a string")
        else:
            p = os.path.join(out, rel)
            os.makedirs(os.path.dirname(p), exist_ok=True)
            mode = os.stat(p).st_mode & 0o777 if os.path.isfile(p) else 0o755 if rel.endswith((".sh", ".py")) else 0o644
            with open(p, "w", encoding="utf-8", newline="\n") as f:
                f.write(text if text.endswith("\n") or not text else text + "\n")
            os.chmod(p, mode)
    return bad


def main(a):
    if len(a) >= 5 and a[0] == "apply":
        bad = apply(a[1], a[2], a[3], a[4:])
        for b in bad:
            print(f"ERROR: {b}", file=sys.stderr)
        return 1 if bad else 0
    if a == ["describe"]:
        print(json.dumps(describe(sys.stdin))); return 0
    if len(a) == 2 and a[0] == "show":
        print(json.dumps(show(a[1]))); return 0
    if len(a) == 3 and a[0] == "check":
        bad = check(a[1], a[2])
        for b in bad:
            print(f"ERROR: {b}", file=sys.stderr)
        return 1 if bad else 0
    if len(a) == 3 and a[0] == "pack":
        print(pack(a[1], a[2])); return 0
    if len(a) == 3 and a[0] == "unpack":
        unpack(a[1], a[2]); return 0
    print(__doc__, file=sys.stderr); return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
