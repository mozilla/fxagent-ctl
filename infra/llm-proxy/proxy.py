#!/usr/bin/env python3
"""fxa-llm-proxy: the one process that sends the Anthropic API key.

On the manager the key is in Secret Manager and in this process's own env file
(llm-proxy.env, written by fxa-secrets as root); infra/gce/fxa-secrets.check.sh
fails when another file gets it.

Vertex mode (off unless LLM_PROXY_VERTEX_PROJECT is set): Claude on Vertex AI in
place of the Anthropic API. Runners do not change. The proxy moves the model from
the body into a rawPredict or streamRawPredict URL, adds anthropic_version, and
sends a bearer token of the VM's service account from the metadata server, never
the key. LLM_PROXY_VERTEX_REGION (default global) picks the endpoint;
LLM_PROXY_VERTEX_PREMIUM (default 0.1 off global) adds to the price of each call.
The Models API has no Vertex form: the proxy answers it from its price table.

Runners reach Claude through here with a per-run token (ANTHROPIC_API_KEY in
the runner is that token; ANTHROPIC_BASE_URL points here). The proxy checks
the token, allows only the Messages and Models API, swaps in the real key, and
streams the answer back as it arrives. It counts each run's tokens and cost,
and refuses a run past its cap.

Tokens: <dir>/tokens/<token>.json  {run, thread?, team?, created, expires, cap_usd, spent_usd}
Teams: <dir>/teams/<team>.json {day_usd?, month_usd?} caps from the team's record; <team>.spend.json its UTC day and month totals.
written by the controller (lib/llm-token.sh), updated here. Usage lines go to
<dir>/usage.jsonl. Standard library only.
"""
import http.client
import http.server
import json
import os
import queue
import re
import sys
import threading
import time
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "lib"))
import fxadb  # noqa: E402  the controller's store

DIR = os.environ.get("LLM_PROXY_DIR", os.path.expanduser("~/.claude/state/llm-proxy"))
VERTEX = os.environ.get("LLM_PROXY_VERTEX_PROJECT", "")
REGION = os.environ.get("LLM_PROXY_VERTEX_REGION", "global")
_VHOST = {"global": "aiplatform.googleapis.com", "us": "aiplatform.us.rep.googleapis.com",
          "eu": "aiplatform.eu.rep.googleapis.com"}.get(REGION, REGION + "-aiplatform.googleapis.com")
UPSTREAM = urllib.parse.urlsplit(os.environ.get("LLM_PROXY_UPSTREAM") or ("https://" + _VHOST if VERTEX else "https://api.anthropic.com"))
# Vertex bills multi-region and regional endpoints 10% over global (Claude 4.5 and later).
PREMIUM = float(os.environ.get("LLM_PROXY_VERTEX_PREMIUM") or (0.1 if VERTEX and REGION != "global" else 0))
TOKEN_URL = os.environ.get("LLM_PROXY_TOKEN_URL", "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token")
KEY = os.environ.get("ANTHROPIC_API_KEY", "")
MAX_BODY = 32 << 20  # the API's own limit
LISTEN = os.environ.get("LLM_PROXY_LISTEN", "0.0.0.0:8788")

# Only what Claude Code needs; anything else on the key is refused.
ALLOWED = [("POST", re.compile(r"^/v1/messages(/count_tokens)?$")), ("GET", re.compile(r"^/v1/models(/[\w.-]+)?$"))]
# $ per million tokens: input, output, cache write, cache read.
PRICES = [("claude-fable-5-2", (8, 40, 10, 0.2)), ("claude-fable-5-1", (10, 50, 12.5, 0.25)), ("claude-fable-5", (10, 50, 12.5, 1)),
          ("claude-opus-5-6", (4, 20, 5, 0.2)), ("claude-opus-5-5", (4, 20, 5, 0.2)), ("claude-opus-5", (5, 25, 6.25, 0.5)),
          ("claude-sonnet-5-6", (2, 10, 2.5, 0.1)), ("claude-sonnet-5-5", (2, 10, 2.5, 0.1)), ("claude-sonnet-5", (2, 10, 2.5, 0.2)),
          ("claude-haiku-5-5", (0.1, 0.5, 0.125, 0.01)), ("claude-haiku-4-5", (1, 5, 1.25, 0.1))]
# A prompt (input plus cache reads and writes) over the limit is billed at the long rates.
LONG = {"claude-haiku-5-5": (100000, (0.5, 2.5, 0.625, 0.05))}
UNKNOWN = (10, 50, 12.5, 1)  # the dearest row: an unknown model never looks cheap
HOP = {"connection", "keep-alive", "transfer-encoding", "te", "trailer", "upgrade", "proxy-authorization", "content-length", "host"}
# Not asked for: a compressed stream hides the usage the proxy counts.
DROP = HOP | {"x-api-key", "authorization", "accept-encoding"}
TOKEN_RE = re.compile(r"^fxl_[A-Za-z0-9]{32}$")

# A Slack session waits for a reply longer than the prompt cache lives. While its
# token is valid, resend its last request with max_tokens 0 (a cache read, no output)
# just before the cache goes cold, at most WARM_MAX times: enough to reach the idle
# sweep that pauses the session.
WARM_RUNS = re.compile(os.environ.get("LLM_PROXY_WARM_RUNS", r"^agent-"))
WARM_SECONDS = float(os.environ.get("LLM_PROXY_WARM_SECONDS", "270"))
WARM_MAX = int(os.environ.get("LLM_PROXY_WARM_MAX", "2"))
WARM_TICK = float(os.environ.get("LLM_PROXY_WARM_TICK", "15"))
warm, warm_guard = {}, threading.Lock()  # token -> {body, headers, at, pings}

locks, locks_guard = {}, threading.Lock()
# Idle upstream connections: a call reuses one and skips the TCP and TLS handshake.
POOL = queue.LifoQueue(maxsize=8)


def prompt_tokens(u):
    return u.get("input_tokens", 0) + u.get("cache_creation_input_tokens", 0) + u.get("cache_read_input_tokens", 0)


def price(model, prompt=0):
    for prefix, p in PRICES:
        if model.startswith(prefix):
            limit, long_p = LONG.get(prefix, (None, None))
            return long_p if limit is not None and prompt > limit else p
    return UNKNOWN


def cache_write_usd(p, u):
    """A 1-hour cache write costs twice the base input; the rest are 5-minute writes (p[2])."""
    hour = min((u.get("cache_creation") or {}).get("ephemeral_1h_input_tokens") or 0, u.get("cache_creation_input_tokens", 0))
    return ((u.get("cache_creation_input_tokens", 0) - hour) * p[2] + hour * 2 * p[0]) / 1e6


def cost(model, u):
    p = price(model or "", prompt_tokens(u))
    return (u.get("input_tokens", 0) * p[0] + u.get("output_tokens", 0) * p[1] + u.get("cache_read_input_tokens", 0) * p[3]) / 1e6 + cache_write_usd(p, u)


bearer, bearer_guard = {"token": "", "until": 0}, threading.Lock()


def vertex_token():
    """The service account's access token from the metadata server, kept until a minute before it expires."""
    with bearer_guard:
        if time.time() >= bearer["until"]:
            req = urllib.request.Request(TOKEN_URL, headers={"Metadata-Flavor": "Google"})
            with urllib.request.urlopen(req, timeout=10) as r:
                doc = json.load(r)
            bearer.update(token=doc["access_token"], until=time.time() + int(doc.get("expires_in", 0)) - 60)
        return bearer["token"]


def vertex_model(model):
    """Vertex ids put @ before the date of a model older than 4.6: claude-haiku-4-5-20251001 -> claude-haiku-4-5@20251001."""
    return re.sub(r"-(\d{8})$", r"@\1", model)


def upstream(kind, path, body, headers):
    """The request to send upstream: method path, body and headers, with the credential added."""
    headers = dict(headers)
    if not VERTEX:
        headers["x-api-key"] = KEY
        return path, body, headers
    headers.pop("anthropic-version", None)  # Vertex takes it in the body
    headers["authorization"] = "Bearer " + vertex_token()
    doc = json.loads(body)
    doc.setdefault("anthropic_version", "vertex-2023-10-16")
    base = "/v1/projects/%s/locations/%s/publishers/anthropic/models/" % (VERTEX, REGION)
    if kind == "count":
        doc["model"] = vertex_model(doc.get("model") or "")
        upath = base + "count-tokens:rawPredict"
    else:
        upath = base + vertex_model(doc.pop("model", "") or "") + (":streamRawPredict" if doc.get("stream") else ":rawPredict")
    return upath, json.dumps(doc).encode(), headers


def models_doc(path):
    """The Models API answered from the price table: Vertex has no list of models."""
    m = re.match(r"^/v1/models/([\w.-]+)$", path)
    one = lambda i: {"type": "model", "id": i, "display_name": i, "created_at": "2025-01-01T00:00:00Z"}  # noqa: E731
    if m:
        return (200, one(m.group(1))) if any(m.group(1).startswith(p) for p, _ in PRICES) else (404, None)
    data = [one(p) for p, _ in PRICES]
    return 200, {"data": data, "has_more": False, "first_id": data[0]["id"], "last_id": data[-1]["id"]}


TEAM_RE = re.compile(r"^[a-z][a-z0-9-]{1,30}$")
team_guard = threading.Lock()
# The whole agent's spend each UTC day, every team and run together, in teams/_all.spend.json. 0 turns the cap off.
DAY_USD = float(os.environ.get("LLM_PROXY_DAY_USD", "150"))


def team_files(team):
    d = os.path.join(DIR, "teams")
    return os.path.join(d, team + ".json"), os.path.join(d, team + ".spend.json")


def team_spend(team, now=None):
    """The team's spend this UTC day and month: {day, day_usd, month, month_usd}, reset when either turns."""
    t = time.gmtime(now or time.time())
    day, month = time.strftime("%Y-%m-%d", t), time.strftime("%Y-%m", t)
    try:
        with open(team_files(team)[1]) as f:
            s = json.load(f)
    except (OSError, ValueError):
        s = {}
    return {"day": day, "day_usd": s.get("day_usd", 0) if s.get("day") == day else 0,
            "month": month, "month_usd": s.get("month_usd", 0) if s.get("month") == month else 0}


def team_capped(team):
    """Why the team may spend no more, or None. Its caps come from its record, through the controller."""
    if DAY_USD > 0 and team_spend("_all")["day_usd"] >= DAY_USD:
        return f"the agent reached its daily spend cap of ${DAY_USD:g} for all teams; it resets at 00:00 UTC"
    if not TEAM_RE.match(team or ""):
        return None
    try:
        with open(team_files(team)[0]) as f:
            caps = json.load(f)
    except (OSError, ValueError):
        return None
    s = team_spend(team)
    for k, label in (("day_usd", "daily"), ("month_usd", "monthly")):
        cap = caps.get(k)
        if isinstance(cap, (int, float)) and cap > 0 and s[k] >= cap:
            return f"team {team} reached its {label} spend cap of ${cap}"
    return None


def team_charge(team, usd):
    with team_guard:
        for t in ["_all"] + ([team] if TEAM_RE.match(team or "") else []):
            s = team_spend(t)
            s["day_usd"], s["month_usd"] = round(s["day_usd"] + usd, 6), round(s["month_usd"] + usd, 6)
            path = team_files(t)[1]
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path + ".tmp", "w") as f:
                json.dump(s, f)
            os.replace(path + ".tmp", path)


def token_lock(tok):
    with locks_guard:
        return locks.setdefault(tok, threading.Lock())


def load(tok):
    """The token's record, or None when unknown, revoked or expired."""
    if not TOKEN_RE.match(tok or ""):
        return None
    try:
        with open(os.path.join(DIR, "tokens", tok + ".json")) as f:
            rec = json.load(f)
    except (OSError, ValueError):
        return None
    return rec if rec.get("expires", 0) > time.time() else None


def warmable(doc):
    """A request the API takes with max_tokens 0 (prompt caching guide, rejected combinations)."""
    return (isinstance(doc, dict) and (doc.get("thinking") or {}).get("type") != "enabled"
            and "format" not in (doc.get("output_config") or {})
            and (doc.get("tool_choice") or {}).get("type") not in ("any", "tool"))


def remember(tok, rec, path, body, headers):
    if path != "/v1/messages" or not WARM_RUNS.match(rec.get("run") or ""):
        return
    try:
        doc = json.loads(body)
    except ValueError:
        return
    if warmable(doc):
        doc["max_tokens"] = 0
        doc.pop("stream", None)  # max_tokens 0 rejects stream; streaming is not part of the cached prefix
        with warm_guard:
            warm[tok] = {"body": json.dumps(doc).encode(), "headers": headers, "at": time.time(), "pings": 0}


def warm_once(tok, w):
    conn = connect()
    try:
        conn.request("POST", *upstream("messages", "/v1/messages", w["body"], w["headers"]))
        resp = conn.getresponse()
        doc = json.loads(resp.read())
    except (http.client.HTTPException, OSError, ValueError):
        return False
    finally:
        conn.close()
    if resp.status != 200:
        return False
    if doc.get("usage"):
        charge(tok, doc.get("model"), doc["usage"], warm=True)
    else:
        usage_missing(tok, doc.get("model"))
    return True


def warm_loop():
    while True:
        time.sleep(WARM_TICK)
        with warm_guard:
            due = [(t, w) for t, w in warm.items() if time.time() - w["at"] >= WARM_SECONDS]
        for tok, w in due:
            rec = load(tok)  # None once the session stops and its token is revoked
            live = rec is not None and not (rec.get("cap_usd") and rec.get("spent_usd", 0) >= rec["cap_usd"]) and not team_capped(rec.get("team"))
            ok = live and w["pings"] < WARM_MAX and warm_once(tok, w)
            with warm_guard:
                if warm.get(tok) is not w:
                    continue  # a real call came in meanwhile and starts the count again
                if ok:
                    w["pings"] += 1
                    w["at"] = time.time()
                else:
                    del warm[tok]


def log_line(line):
    with open(os.path.join(DIR, "usage.jsonl"), "a") as f:
        f.write(json.dumps(line) + "\n")
    fxadb.ingest("llm_calls", line)


def usage_missing(tok, model):
    """A 200 Messages answer with no usage: nothing to charge, so say so loudly instead of charging $0 in silence."""
    rec = load(tok) or {}
    sys.stderr.write("fxa-llm-proxy: usage_missing run=%s model=%s\n" % (rec.get("run"), model))
    log_line({"at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "run": rec.get("run"), "thread": rec.get("thread"),
              "team": rec.get("team"), "model": model, "usd": 0, "usage_missing": True})


def charge(tok, model, usage, warm=False):
    usd = cost(model, usage) * (1 + PREMIUM)
    with token_lock(tok):
        rec = load(tok)
        if rec is not None:
            rec["spent_usd"] = round(rec.get("spent_usd", 0) + usd, 6)
            path = os.path.join(DIR, "tokens", tok + ".json")
            with open(path + ".tmp", "w") as f:
                json.dump(rec, f)
            os.replace(path + ".tmp", path)
    team = (rec or {}).get("team")
    team_charge(team, usd)
    line = {"at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "run": (rec or {}).get("run"), "thread": (rec or {}).get("thread"), "team": team, "model": model,
            "usd": round(usd, 6), **({"warm": True} if warm else {}),
            # The cache-write part on its own: the largest share of spend, and what an idle gap costs.
            "usd_cache_write": round(cache_write_usd(price(model or "", prompt_tokens(usage)), usage) * (1 + PREMIUM), 6),
            **{k: usage.get(k, 0) for k in ("input_tokens", "output_tokens",
                                                                   "cache_creation_input_tokens", "cache_read_input_tokens")}}
    log_line(line)


def connect():
    cls = http.client.HTTPSConnection if UPSTREAM.scheme == "https" else http.client.HTTPConnection
    return cls(UPSTREAM.hostname, UPSTREAM.port, timeout=600)


def take():
    try:
        return POOL.get_nowait()
    except queue.Empty:
        return connect()


def give(conn, resp):
    """Keep a connection whose answer was read in full and that the far end keeps open."""
    if resp.will_close or not resp.isclosed():
        conn.close()
        return
    try:
        POOL.put_nowait(conn)
    except queue.Full:
        conn.close()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"  # close after each answer: a streamed body needs no length

    def log_message(self, fmt, *args):  # one short line per call, no headers
        sys.stderr.write("%s %s\n" % (self.command, fmt % args))

    def refuse(self, code, kind, msg):
        # Read the request body first: a close with unread data makes the OS reset the connection, and the client
        # gets "connection reset" in place of this answer. The read has a limit; a larger body is not read.
        try:
            left = int(self.headers.get("content-length", 0) or 0)
        except ValueError:
            left = 0
        while 0 < left <= 64 << 20:
            chunk = self.rfile.read(min(left, 1 << 16))
            if not chunk:
                break
            left -= len(chunk)
        body = json.dumps({"type": "error", "error": {"type": kind, "message": msg}}).encode()
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.end_headers()
        self.wfile.write(body)

    def handle_any(self):
        path = urllib.parse.urlsplit(self.path).path
        if not any(m == self.command and r.match(path) for m, r in ALLOWED):
            return self.refuse(403, "permission_error", "fxa-llm-proxy: only the Messages and Models API are allowed")
        auth = self.headers.get("x-api-key") or self.headers.get("authorization", "").removeprefix("Bearer ").strip()
        rec = load(auth)
        if rec is None:
            return self.refuse(401, "authentication_error", "fxa-llm-proxy: unknown, revoked or expired run token")
        if rec.get("cap_usd") and rec.get("spent_usd", 0) >= rec["cap_usd"]:
            # 403, not 429: a client retries a 429, and a capped run must stop, not hang.
            return self.refuse(403, "permission_error", "fxa-llm-proxy: this run reached its spend cap of $%s" % rec["cap_usd"])
        why = team_capped(rec.get("team"))
        if why:
            return self.refuse(403, "permission_error", "fxa-llm-proxy: " + why)
        try:
            size = int(self.headers.get("content-length", 0) or 0)
        except ValueError:
            size = -1
        if not 0 <= size <= MAX_BODY:
            return self.refuse(413, "request_too_large", "fxa-llm-proxy: the request body is over 32 MB")
        body = self.rfile.read(size)
        # The kind comes from the runner's request, not the upstream URL, which Vertex mode rewrites.
        kind = "models" if path.startswith("/v1/models") else "count" if path.endswith("count_tokens") else "messages"
        if VERTEX and kind == "models":
            code, doc = models_doc(path)
            if doc is None:
                return self.refuse(404, "not_found_error", "fxa-llm-proxy: unknown model")
            out = json.dumps(doc).encode()
            self.send_response(code)
            self.send_header("content-type", "application/json")
            self.end_headers()
            return self.wfile.write(out)
        headers = {k: v for k, v in self.headers.items() if k.lower() not in DROP}
        try:
            upath, ubody, uheaders = upstream(kind, self.path, body, headers)
        except (OSError, ValueError, KeyError) as e:
            sys.stderr.write("fxa-llm-proxy: upstream request not built: %s\n" % type(e).__name__)
            return self.refuse(502, "api_error", "fxa-llm-proxy: could not build the upstream request")
        for attempt in (1, 2):  # a pooled connection the far end closed: retry once on a new one
            conn = take() if attempt == 1 else connect()
            try:
                conn.request(self.command, upath, body=ubody or None, headers=uheaders)
                resp = conn.getresponse()
                break
            except (http.client.HTTPException, OSError):
                conn.close()
                if attempt == 2:
                    return self.refuse(502, "api_error", "fxa-llm-proxy: could not reach the upstream API")
        self.send_response(resp.status)
        for k, v in resp.getheaders():
            if k.lower() not in HOP:
                self.send_header(k, v)
        self.end_headers()
        try:
            self.relay(resp, auth, kind)
        except (http.client.HTTPException, OSError):
            conn.close()
            raise
        give(conn, resp)
        if resp.status == 200:
            remember(auth, rec, path, body, headers)

    def relay(self, resp, tok, kind):
        """Pass the answer through as it arrives, and read its usage on the way."""
        stream = "text/event-stream" in (resp.getheader("content-type") or "")
        model, usage, buf, whole = None, {}, b"", []
        while True:
            chunk = resp.read1(65536)
            if not chunk:
                break
            try:
                self.wfile.write(chunk)
                self.wfile.flush()
            except OSError:
                break  # the runner went away; still count what was used
            if stream:
                buf += chunk
                *lines, buf = buf.split(b"\n")
                for line in lines:
                    if not line.startswith(b"data:"):
                        continue
                    try:
                        ev = json.loads(line[5:])
                    except ValueError:
                        continue
                    if ev.get("type") == "message_start":
                        msg = ev.get("message", {})
                        model, usage = msg.get("model"), dict(msg.get("usage", {}))
                    elif ev.get("type") == "message_delta" and ev.get("usage"):
                        usage.update({k: v for k, v in ev["usage"].items() if isinstance(v, int)})
            else:
                whole.append(chunk)
        resp.read()  # drain, so the connection can go back to the pool
        if not stream and kind == "messages":
            try:
                doc = json.loads(b"".join(whole))
                model, usage = doc.get("model"), doc.get("usage", {})
            except ValueError:
                pass
        if usage:
            charge(tok, model, usage)
        elif kind == "messages" and resp.status == 200:
            usage_missing(tok, model)

    do_GET = do_POST = handle_any

    def do_HEAD(self):
        # Claude Code's reachability check; answered here, nothing forwarded.
        self.send_response(200 if urllib.parse.urlsplit(self.path).path == "/api/hello" else 404)
        self.end_headers()


def main():
    if not KEY and not VERTEX:
        sys.exit("fxa-llm-proxy: ANTHROPIC_API_KEY is not set")
    os.makedirs(os.path.join(DIR, "tokens"), exist_ok=True)
    host, port = LISTEN.rsplit(":", 1)
    server = http.server.ThreadingHTTPServer((host, int(port)), Handler)
    server.daemon_threads = True
    threading.Thread(target=warm_loop, daemon=True).start()
    sys.stderr.write("fxa-llm-proxy on %s, upstream %s\n" % (LISTEN, UPSTREAM.geturl()))
    server.serve_forever()


if __name__ == "__main__":
    main()
