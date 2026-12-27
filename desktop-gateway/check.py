"""Offline check: python check.py (needs the requirements). Fakes IAP, GCS and the runner."""
import asyncio
import contextlib
import io
import json
import os
import warnings

os.environ.setdefault("IAP_AUDIENCE", "test")
os.environ.setdefault("DESKTOP_BUCKET", "test")
os.environ["MANAGER_URL"] = "http://127.0.0.1:18767"
import google.auth
google.auth.default = lambda scopes=None: (type("C", (), {"valid": True, "token": "t"})(), None)
import aiohttp
import yarl
from aiohttp import web
import main

RUNNER = 18765
fail = 0


class FakeHttp:
    """Stands in for app["http"].get: answers with a status and a JSON body."""
    def __init__(self, status, body):
        self.status, self.body, self.calls = status, body, 0
    def get(self, *_, **__):
        self.calls += 1
        fake = self
        class R:
            status = fake.status
            async def __aenter__(self): return self
            async def __aexit__(self, *_): pass
            def raise_for_status(self):
                if self.status != 200: raise aiohttp.ClientError(self.status)
            async def json(self): return fake.body
            async def text(self): return json.dumps(fake.body)
        return R()


def check(name, want, got):
    global fail
    ok = want == got
    fail |= not ok
    print(("ok   " if ok else "FAIL ") + name + ("" if ok else f": want {want!r} got {got!r}"))


async def runner():
    async def evil(_):
        return web.Response(text="<script>fetch('/api/teams')</script>RUNNER" * 50, content_type="text/html")
    async def ws(request):
        w = web.WebSocketResponse(protocols=("binary",))
        await w.prepare(request)
        async for m in w:
            await w.send_bytes(b"echo:" + m.data)
        return w
    app = web.Application()
    app.router.add_get("/websockify", ws)
    app.router.add_get("/{tail:.*}", evil)
    r = web.AppRunner(app); await r.setup(); await web.TCPSite(r, "127.0.0.1", RUNNER).start()


async def jwt_check():
    import time
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.hazmat.primitives import serialization
    from google.auth import crypt, jwt
    k = ec.generate_private_key(ec.SECP256R1())
    pem = k.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption())
    pub = k.public_key().public_bytes(serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo).decode()
    signer = crypt.ES256Signer.from_string(pem, key_id="k1")
    main._certs.update(at=time.time(), keys={"k1": pub})
    now = int(time.time())
    def req(claims):
        tok = jwt.encode(signer, {"iat": now, "exp": now + 600, **claims}).decode()
        return type("R", (), {"headers": {"x-goog-iap-jwt-assertion": tok}, "app": None})()
    good = {"aud": "test", "iss": "https://cloud.google.com/iap", "email": "Owner@Example.com"}
    check("a signed IAP token gives the email", "owner@example.com", await main.iap_email(req(good)))
    check("wrong audience is refused", None, await main.iap_email(req({**good, "aud": "other"})))
    check("wrong issuer is refused", None, await main.iap_email(req({**good, "iss": "https://evil.test"})))
    other = crypt.ES256Signer.from_string(ec.generate_private_key(ec.SECP256R1()).private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()), key_id="k1")
    forged = jwt.encode(other, {"iat": now, "exp": now + 600, **good}).decode()
    check("a token signed by another key is refused", None, await main.iap_email(type("R", (), {"headers": {"x-goog-iap-jwt-assertion": forged}, "app": None})()))
    # A rotated key: an unknown kid fetches the keys again, once a minute at most.
    k2 = ec.generate_private_key(ec.SECP256R1())
    pub2 = k2.public_key().public_bytes(serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo).decode()
    signer2 = crypt.ES256Signer.from_string(k2.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()), key_id="k2")
    http = FakeHttp(200, {"k1": pub, "k2": pub2})
    rotated = type("R", (), {"headers": {"x-goog-iap-jwt-assertion": jwt.encode(signer2, {"iat": now, "exp": now + 600, **good}).decode()}, "app": {"http": http}})()
    check("a new kid inside a minute does not fetch", None, await main.iap_email(rotated))
    main._certs["at"] = time.time() - 120
    check("a new kid after a minute fetches the keys again", "owner@example.com", await main.iap_email(rotated))
    main._certs.update(at=0.0, keys={})
    check("a failed key fetch is a refusal, not a crash", None, await main.iap_email(type("R", (), {"headers": rotated.headers, "app": {"http": FakeHttp(500, {})}})()))
    check("a garbage token is refused", None, await main.iap_email(type("R", (), {"headers": {"x-goog-iap-jwt-assertion": "x.y.z"}, "app": None})()))


async def record_check():
    app = {"http": FakeHttp(500, {})}
    try:
        await main.record(app, "agent-gcs500")
        got = None
    except web.HTTPServiceUnavailable:
        got = 503
    check("a GCS error is a 503, not 'no desktop'", 503, got)
    app["http"] = FakeHttp(200, {"owner_email": "o@example.com"})
    check("a GCS error is not cached", "o@example.com", (await main.record(app, "agent-gcs500"))["owner_email"])
    app["http"] = FakeHttp(404, {})
    check("a 404 is no desktop", None, await main.record(app, "agent-gone12"))
    await main.record(app, "agent-gone12")
    check("a 404 is cached", 1, app["http"].calls)


async def dashboard_check():
    seen, go = {}, asyncio.Event()
    async def dash(request):
        seen.update(host=request.headers.get("Host"), origin=request.headers.get("Origin"), method=request.method, query=request.query.get("thread"),
                    user=request.headers.get("X-Fxa-User"), ts=request.headers.get("X-Fxa-Time"), sig=request.headers.get("X-Fxa-Sig"), path=request.path,
                    last_id=request.headers.get("Last-Event-ID"), since=request.query.get("since"), site=request.headers.get("Sec-Fetch-Site"))
        if request.path == "/api/live":
            s = web.StreamResponse(headers={"Content-Type": "text/event-stream", "Cache-Control": "no-cache"})
            await s.prepare(request)
            await s.write(b'event: hello\ndata: {"v": 1}\n\n')
            # The second frame waits until the client has the first; a gateway that buffers never gives it.
            try:
                await asyncio.wait_for(go.wait(), 3)
                await s.write(b'id: e1-2\nevent: ping\ndata: {}\n\n')
            except asyncio.TimeoutError:
                await s.write(b"event: buffered\n\n")
            return s
        if request.path == "/app.js":
            return web.Response(text="export default 1;\n" * 200, content_type="text/javascript")
        if request.path == "/api/errors":
            if request.headers.get("If-None-Match") == '"e1"':
                return web.Response(status=304, headers={"ETag": '"e1"'})
            return web.Response(text="[]", content_type="application/json", headers={"ETag": '"e1"', "Cache-Control": "no-cache"})
        if request.path == "/api/big":
            return web.json_response({"rows": "x" * 1_300_000})
        if request.path.startswith("/api/media"):
            return web.Response(body=b"\x89PNG" + b"0" * 2000, content_type="image/png")
        return web.Response(text="dash " + request.path, content_type="text/html", headers={"Content-Security-Policy": "default-src 'self'"})
    app = web.Application(); app.router.add_route("*", "/{tail:.*}", dash)
    r = web.AppRunner(app); await r.setup(); await web.TCPSite(r, "127.0.0.1", 18767).start()
    who = {"email": "owner@example.com"}
    async def fake_email(_):
        return who["email"]
    keep = main.iap_email; main.iap_email = fake_email
    g = web.Application(); g.cleanup_ctx.append(main.session)
    g.router.add_get("/desktop/{key}", main.desktop_link)
    g.router.add_get("/w/{thread}", main.watch); g.router.add_get("/w/{thread}/{events:events}", main.watch)
    g.router.add_route("GET", "/{tail:.*}", main.dashboard); g.router.add_route("POST", "/{tail:.*}", main.dashboard)
    gr = web.AppRunner(g); await gr.setup(); await web.TCPSite(gr, "127.0.0.1", 18768).start()
    base = "http://127.0.0.1:18768"
    async with aiohttp.ClientSession() as c:
        async with c.get(f"{base}/api/snapshot") as x:
            check("the dashboard comes through", "dash /api/snapshot", await x.text())
            check("its CSP comes through", "default-src 'self'", x.headers.get("Content-Security-Policy"))
        async with c.get(f"{base}/api/snapshot", headers={"Accept-Encoding": "gzip"}) as x:
            check("the page and its JSON are gzipped for a browser that takes gzip", ("gzip", "dash /api/snapshot"), (x.headers.get("Content-Encoding"), await x.text()))
        with warnings.catch_warnings(record=True) as w:
            warnings.simplefilter("always")
            async with c.get(f"{base}/api/big", headers={"Accept-Encoding": "gzip"}) as x:
                big = await x.json()
            check("a large JSON body is gzipped off the event loop", ("gzip", 1_300_000, []),
                  (x.headers.get("Content-Encoding"), len(big["rows"]), [str(m.message)[:60] for m in w if "compression" in str(m.message)]))
        async with c.get(f"{base}/api/errors") as x:
            check("the dashboard's ETag comes through", '"e1"', x.headers.get("ETag"))
        async with c.get(f"{base}/api/errors", headers={"If-None-Match": '"e1"'}) as x:
            check("If-None-Match goes up, and an unchanged list comes back as a 304", (304, '"e1"'), (x.status, x.headers.get("ETag")))
        async with c.get(f"{base}/api/media?k=1", headers={"Accept-Encoding": "gzip"}) as x:
            check("media is not compressed again", None, x.headers.get("Content-Encoding"))
        check("Host is loopback for the dashboard", "localhost", seen["host"])
        async with c.post(f"{base}/api/refresh", headers={"Origin": base}) as x:
            check("a same-site POST drops the gateway's own origin", None, seen["origin"])
        async with c.post(f"{base}/api/refresh", headers={"Origin": "https://evil.test"}) as x:
            check("a cross-site origin passes through for the dashboard to refuse", "https://evil.test", seen["origin"])
        check("with no key, no user is signed", None, seen["user"])
        main.DASHBOARD_HMAC = b"k1"
        async with c.post(f"{base}/api/teams", headers={"Origin": base, "X-Fxa-User": "evil@example.com", "X-Fxa-Sig": "forged"}) as x:
            check("the gateway signs the IAP user for this method and path, not the client's copy",
                  ("owner@example.com", main.sign_user(b"k1", "owner@example.com", seen["ts"], "POST", "/api/teams")), (seen["user"], seen["sig"]))
        async with c.get(f"{base}/api/teams/people/pat%20doe") as x:
            check("the gateway signs the path as the dashboard gets it, still encoded, so a query with a space verifies",
                  main.sign_user(b"k1", "owner@example.com", seen["ts"], "GET", "/api/teams/people/pat%20doe"), seen["sig"])
        async with c.get(f"{base}/api/live?since=e1-1", headers={"Last-Event-ID": "e1-5", "Sec-Fetch-Site": "same-origin", "Origin": "https://evil.test", "Accept-Encoding": "gzip"}) as x:
            check("a live stream gives its first frame", b'event: hello\ndata: {"v": 1}\n\n', await x.content.readuntil(b"\n\n"))
            go.set()
            check("the first frame came before the dashboard sent more, so the gateway does not buffer",
                  b'id: e1-2\nevent: ping\ndata: {}\n\n', await x.content.read())
            check("a live stream is not cached, buffered or gzipped", ("text/event-stream", "no-store", "no", None),
                  (x.headers.get("Content-Type"), x.headers.get("Cache-Control"), x.headers.get("X-Accel-Buffering"), x.headers.get("Content-Encoding")))
        check("the live stream gets Last-Event-ID, the since query, Sec-Fetch-Site and a cross-site Origin",
              ("e1-5", "e1-1", "same-origin", "https://evil.test"), (seen["last_id"], seen["since"], seen["site"], seen["origin"]))
        check("the gateway signs GET|/api/live, with no query in the signature",
              ("owner@example.com", main.sign_user(b"k1", "owner@example.com", seen["ts"], "GET", "/api/live")), (seen["user"], seen["sig"]))
        async with c.get(f"{base}/app.js", headers={"Accept-Encoding": "gzip"}) as x:
            check("the v2 scripts are gzipped", "gzip", x.headers.get("Content-Encoding"))
        main.DASHBOARD_HMAC = b""
        async with c.get(f"{base}/desktop/agent-abcd12", allow_redirects=False) as x:
            check("the dashboard's desktop link goes to /d/", "/d/agent-abcd12", x.headers.get("Location"))
        main.DASHBOARD_USERS = {"someone@example.com"}
        async with c.get(f"{base}/") as x:
            check("an account not on the list: 403", 403, x.status)
        main.DASHBOARD_USERS = {"someone@example.com", "@example.org"}
        for e, want in (("viewer@example.org", 200), ("x@notexample.org", 403), ("x@example.org.evil.test", 403)):
            who["email"] = e
            async with c.get(f"{base}/") as x:
                check(f"@example.org on the list: {e} gets {want}", want, x.status)
        main.DASHBOARD_HMAC, who["email"] = b"k1", "viewer@example.org"
        async with c.get(f"{base}/w/C0AB12CD3:1791135361.015169/events") as x:
            check("a watcher is signed whatever DASHBOARD_USERS says: the dashboard checks the team's access", "viewer@example.org", seen["user"])
        main.DASHBOARD_HMAC, who["email"], main.DASHBOARD_USERS = b"", "owner@example.com", {"someone@example.com"}
        t = "C0AB12CD3:1791135361.015169"
        async with c.get(f"{base}/w/{t}") as x:
            check("the watch page is open to any IAP account", (200, True), (x.status, "<title>FxAgent</title>" in await x.text()))
        async with c.get(f"{base}/w/{t}/events") as x:
            check("the watch events stream from the dashboard for that thread", ("dash /api/watch/events", t, "text/event-stream"),
                  (await x.text(), seen["query"], x.headers.get("Content-Type")))
        main.DASHBOARD_HMAC, who["email"] = b"k1", "someone@example.com"
        async with c.get(f"{base}/w/{t}/events") as x:
            check("a watcher is signed for the watch stream",
                  ("someone@example.com", main.sign_user(b"k1", "someone@example.com", seen["ts"], "GET", "/api/watch/events")), (seen["user"], seen["sig"]))
        main.DASHBOARD_HMAC, who["email"] = b"", "owner@example.com"
        async with c.get(f"{base}/w/not-a-thread") as x:
            check("a bad thread: 404", 404, x.status)
        main.DASHBOARD_USERS = set()
        who["email"] = None
        async with c.get(f"{base}/") as x:
            check("no IAP identity: 403", 403, x.status)
        async with c.get(f"{base}/w/C0AB12CD3:1791135361.015169") as x:
            check("no IAP identity: no watch page", 403, x.status)
    main.iap_email = keep
    await gr.cleanup(); await r.cleanup()


async def log_check():
    """main()'s own app: a view gives one line with the IAP email, and nothing secret from the request."""
    async def fake_email(_):
        return "viewer@example.com"
    async def fake_record(_, key, fresh=False):
        return {"owner_email": "owner@example.com", "ip": "127.0.0.1", "vnc_password": "pw123456", "expires": 4e9}
    keep, apps = (main.iap_email, main.record, web.run_app, main.MANAGER_URL), []
    main.iap_email, main.record, main.MANAGER_URL = fake_email, fake_record, "http://127.0.0.1:18769"
    web.run_app = lambda app, **_: apps.append(app)
    main.main()
    async def dash(request):
        return web.Response(text="ok") if request.path != "/api/live" else web.Response(text="data: x\n\n", content_type="text/event-stream")
    up = web.Application(); up.router.add_route("*", "/{tail:.*}", dash)
    ur = web.AppRunner(up); await ur.setup(); await web.TCPSite(ur, "127.0.0.1", 18769).start()
    r = web.AppRunner(apps[0]); await r.setup(); await web.TCPSite(r, "127.0.0.1", 18770).start()
    base, out = "http://127.0.0.1:18770", io.StringIO()
    async with aiohttp.ClientSession(headers={"x-goog-iap-jwt-assertion": "TOPSECRET", "Cookie": "c=TOPSECRET"}) as c:
        with contextlib.redirect_stdout(out):
            for p in ("/api/history?key=agent-abcd12&q=TOPSECRET", "/api/live?since=TOPSECRET", "/w/C0AB12CD3:1791135361.015169", "/d/agent-abcd12/vnc.html",
                      "/api/tail?key=TOPSECRET%0Aforged", "/v2/assets/app.js", "/healthz"):
                async with c.get(base + p) as x:
                    await x.read()
            async with c.post(f"{base}/api/refresh", data="TOPSECRET") as x:
                await x.read()
    main.iap_email, main.record, web.run_app, main.MANAGER_URL = keep
    await r.cleanup(); await ur.cleanup()
    rows = [json.loads(l) for l in out.getvalue().splitlines() if l.startswith("{")]
    check("each view is logged once with who, what, the status and the key; scripts and health checks are not",
          [("GET", "/api/history", 200, "agent-abcd12"), ("GET", "/api/live", 200, None), ("GET", "/w/C0AB12CD3:1791135361.015169", 200, None),
           ("GET", "/d/agent-abcd12/vnc.html", 403, "agent-abcd12"), ("GET", "/api/tail", 200, None), ("POST", "/api/refresh", 200, None)],
          [(r["method"], r["path"], r["status"], r["key"]) for r in rows])
    check("each line has the IAP email", {"viewer@example.com"}, {r["email"] for r in rows})
    check("the log has no token, cookie, body or query value", False, "TOPSECRET" in out.getvalue())


async def ssh_check():
    """/d/<key>/ssh: raw bytes both ways, for the owner of a record that has ssh, and for nobody else."""
    async def echo(rd, wr):
        while data := await rd.read(65536):
            wr.write(b"echo:" + data); await wr.drain()
        wr.close()
    srv = await asyncio.start_server(echo, "127.0.0.1", 0)
    who, rec = {"email": "owner@example.com"}, {"owner_email": "Owner@example.com", "ip": "127.0.0.1", "expires": 4e9, "ssh": True}
    async def fake_email(_):
        return who["email"]
    async def fake_record(_, key, fresh=False):
        return rec if key == "agent-abcd12" else None
    keep = main.iap_email, main.record, main.SSH_PORT
    main.iap_email, main.record, main.SSH_PORT = fake_email, fake_record, srv.sockets[0].getsockname()[1]
    app = web.Application(); app.cleanup_ctx.append(main.session); app.router.add_get("/d/{key}/ssh", main.ssh)
    r = web.AppRunner(app); await r.setup(); await web.TCPSite(r, "127.0.0.1", 18771).start()
    url = "http://127.0.0.1:18771/d/agent-abcd12/ssh"
    async with aiohttp.ClientSession() as c:
        async def status(u=url, **h):
            try:
                async with c.ws_connect(u, headers=h): return 101
            except aiohttp.WSServerHandshakeError as e: return e.status
        async with c.ws_connect(url) as w:
            await w.send_bytes(b"\x00SSH")
            check("ssh relays raw bytes both ways", b"echo:\x00SSH", (await w.receive()).data)
        check("a browser page gets no ssh", 404, await status(Origin="http://127.0.0.1:18771"))
        check("an unknown sandbox: 404", 404, await status(url.replace("abcd12", "zzzz99")))
        rec["viewers"], who["email"] = ["owner@example.com", "viewer@example.com"], "viewer@example.com"
        check("a viewer of the desktop gets no ssh", 404, await status())
        who["email"] = "other@example.com"
        check("another person gets no ssh", 403, await status())
        who["email"] = None
        check("no IAP identity: no ssh", 403, await status())
        who["email"] = "owner@example.com"; del rec["ssh"]
        check("a Slack session's record gives no ssh", 404, await status())
        rec["ssh"] = True; srv.close(); main.SSH_PORT = 1
        async with c.ws_connect(url) as w:
            m = await w.receive()
            check("a sandbox that does not answer closes with 1011", (aiohttp.WSMsgType.CLOSE, 1011), (m.type, m.data))
    await r.cleanup(); main.iap_email, main.record, main.SSH_PORT = keep


async def main_check():
    await ssh_check()
    await jwt_check()
    await log_check()
    await record_check()
    await dashboard_check()
    await runner()
    who = {"email": "owner@example.com"}
    async def fake_email(_):
        return who["email"]
    async def fake_record(_, key, fresh=False):
        return {"owner_email": "Owner@example.com", "ip": f"127.0.0.1:{RUNNER}".split(":")[0], "vnc_password": "pw123456", "expires": 4e9} if key == "agent-abcd12" else None
    main.iap_email, main.record, main.NOVNC_PORT = fake_email, fake_record, RUNNER
    app = web.Application(); app.cleanup_ctx.append(main.session)
    app.router.add_get("/d/{key}", main.start); app.router.add_get("/d/{key}/", main.start)
    app.router.add_get("/d/{key}/{tail:.+}", main.page)
    r = web.AppRunner(app); await r.setup(); await web.TCPSite(r, "127.0.0.1", 18766).start()
    base = "http://127.0.0.1:18766"
    async with aiohttp.ClientSession() as c:
        async with c.get(f"{base}/d/agent-abcd12", allow_redirects=False) as x:
            check("owner is sent to noVNC with the path and password", True,
                  x.status == 302 and x.headers["Location"] == "/d/agent-abcd12/fxa.html#password=pw123456")
        main.NOVNC = {"core/rfb.js": b"export default 1;\n" * 200}
        async with c.get(f"{base}/d/agent-abcd12/fxa.html") as x:
            check("the desktop page is the gateway's own, never the runner's", (200, main.DESKTOP_PAGE), (x.status, await x.text()))
            check("an html page is not cached", "no-store", x.headers.get("Cache-Control"))
            csp = x.headers.get("Content-Security-Policy", "")
            check("its CSP runs only this image's scripts and reaches only this desktop's WebSocket", (True, True, False),
                  ("default-src 'none'" in csp, "connect-src wss://127.0.0.1:18766/d/agent-abcd12/websockify ws:" in csp, "script-src 'self' 'unsafe-inline'" in csp))
        for p in ("vnc.html", "evil.html", "core/evil.js", "api/teams", "core/../main.py", "..%2Fmain.py"):
            async with c.get(yarl.URL(f"{base}/d/agent-abcd12/{p}", encoded=True)) as x:
                check(f"nothing else comes from the runner or the image: {p}", (404, False), (x.status, "RUNNER" in await x.text()))
        async with c.get(f"{base}/d/agent-abcd12/core/rfb.js", headers={"Accept-Encoding": "gzip"}) as x:
            check("noVNC js is cached", "private, max-age=86400", x.headers.get("Cache-Control"))
            check("noVNC js is gzipped", "gzip", x.headers.get("Content-Encoding"))
        async with c.get(f"{base}/d/agent-abcd12/core/none.js") as x:
            check("a missing file is not cached", (404, None), (x.status, x.headers.get("Cache-Control")))
        async with c.ws_connect(f"{base}/d/agent-abcd12/websockify", protocols=("binary",)) as w:
            await w.send_bytes(b"hi")
            check("websocket relays both ways", b"echo:hi", (await w.receive()).data)
            check("websocket is not deflated again", 0, w.compress)
        main.NOVNC_PORT = RUNNER + 50
        async with c.ws_connect(f"{base}/d/agent-abcd12/websockify", protocols=("binary",)) as w:
            check("a paused runner closes the websocket", aiohttp.WSMsgType.CLOSE, (await w.receive()).type)
        main.NOVNC_PORT = RUNNER
        async with c.get(f"{base}/d/agent-zzzz99/vnc.html") as x:
            check("no record: 404", 404, x.status)
        async with c.get(f"{base}/d/..%2Fetc/vnc.html") as x:
            check("bad key: 404", 404, x.status)
        async def old_record(_, key, fresh=False):
            return {"owner_email": "owner@example.com", "ip": "127.0.0.1", "vnc_password": "x", "expires": 1}
        main.record, keep = old_record, main.record
        async with c.get(f"{base}/d/agent-abcd12/fxa.html") as x:
            check("an expired record: 404", 404, x.status)
        main.record = keep
        who["email"] = "some<b>one@example.com"
        async with c.get(f"{base}/d/agent-abcd12/vnc.html") as x:
            body = await x.text()
            check("another person: 403", 403, x.status)
            check("it is a page for a phone", "text/html", x.content_type)
            check("it names the account, escaped", True, "some&lt;b&gt;one@example.com" in body)
            check("it links to another account", True, "?gcp-iap-mode=CLEAR_LOGIN_COOKIE" in body)
        # Two people opened it: both stay in, and a tap newer than the cached record is read fresh.
        reads = []
        async def two(_, key, fresh=False):
            reads.append(fresh)
            return {"owner_email": "admin@example.com", "viewers": ["Owner@example.com"] + (["admin@example.com"] if fresh else []),
                    "ip": "127.0.0.1", "vnc_password": "pw123456", "expires": 4e9}
        main.record = two
        for e in ("owner@example.com", "admin@example.com"):
            who["email"] = e
            async with c.get(f"{base}/d/agent-abcd12", allow_redirects=False) as x:
                check(f"a viewer on the record's list gets in: {e}", 302, x.status)
        check("only the miss reads the record again, past the cache", [False, False, True], reads)
        main.record = keep
        who["email"] = None
        async with c.get(f"{base}/d/agent-abcd12", allow_redirects=False) as x:
            check("no IAP identity: 403", 403, x.status)
    await r.cleanup()


asyncio.run(main_check())
print("all ok" if not fail else "")
raise SystemExit(fail)
