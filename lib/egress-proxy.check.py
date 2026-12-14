#!/usr/bin/env python3
"""Offline check of templates/egress-proxy.py: it lets an allowed server name through, and refuses everything else."""
import asyncio
import importlib.util
import pathlib
import ssl
import sys

spec = importlib.util.spec_from_file_location("ep", pathlib.Path(__file__).parent.parent / "templates/egress-proxy.py")
ep = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ep)
bad = 0


def check(name, want, got):
    global bad
    bad += want != got
    print(f"ok   {name}" if want == got else f"FAIL {name}: want {want!r} got {got!r}")


def hello(name):
    """A real ClientHello, as OpenSSL sends it."""
    ctx, out = ssl.create_default_context(), ssl.MemoryBIO()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    try:
        ctx.wrap_bio(ssl.MemoryBIO(), out, server_hostname=name).do_handshake()
    except ssl.SSLWantReadError:
        pass
    return out.read()


def records(raw, size):
    """The same hello in TLS records of <size> bytes."""
    body = raw[5:]
    return b"".join(b"\x16\x03\x01" + len(body[i:i + size]).to_bytes(2, "big") + body[i:i + size] for i in range(0, len(body), size))


def with_ext(raw, ext):
    """The hello with one more extension at the end, lengths corrected."""
    b = bytearray(raw[5:])
    i = 4 + 34
    i += 1 + b[i]
    i += 2 + int.from_bytes(b[i:i + 2], "big")
    i += 1 + b[i]
    b[i:i + 2] = (int.from_bytes(b[i:i + 2], "big") + len(ext)).to_bytes(2, "big")
    b += ext
    b[1:4] = (len(b) - 4).to_bytes(3, "big")
    return b"\x16\x03\x01" + len(b).to_bytes(2, "big") + bytes(b)


def sni(name):
    n = name.encode()
    body = (len(n) + 3).to_bytes(2, "big") + b"\x00" + len(n).to_bytes(2, "big") + n
    return b"\x00\x00" + len(body).to_bytes(2, "big") + body


async def main():
    got, asked, logs = [], [], []

    async def upstream(reader, writer):
        data = await reader.read(99999)
        got.append(data)
        writer.write(b"answer")
        await writer.drain()
        got.append(await reader.read(99))
        writer.close()

    async def resolve(name):
        asked.append(name)
        return ["203.0.113.1"]

    up = await asyncio.start_server(upstream, "127.0.0.1", 0)

    async def connect(_ips):
        return await asyncio.open_connection(*up.sockets[0].getsockname())

    handle = ep.handler(["npmjs.org", "github.com"], resolve, connect, lambda m, **_: logs.append(m))
    srv = await asyncio.start_server(handle, "127.0.0.1", 0)

    async def send(data, chunk=None, more=b""):
        got.clear(), asked.clear(), logs.clear()
        r, w = await asyncio.open_connection(*srv.sockets[0].getsockname())
        for i in range(0, len(data), chunk or len(data)):
            w.write(data[i:i + (chunk or len(data))])
            await w.drain()
            if chunk:
                await asyncio.sleep(0)
        first = await asyncio.wait_for(r.read(99), 5)
        if more:
            w.write(more)
        if w.can_write_eof():
            try:
                w.write_eof()
            except OSError:
                pass
        await asyncio.sleep(0.05)
        w.close()
        return first

    ok = hello("registry.npmjs.org")
    check("an allowed name passes, the bytes unchanged, both ways", (b"answer", [ok, b"later"], ["registry.npmjs.org"]), (await send(ok, more=b"later"), list(got), list(asked)))
    check("a hello in many segments passes", b"answer", await send(ok, 7))
    check("a hello over many TLS records passes", b"answer", await send(records(ok, 50)))
    check("a name in capitals is the same name", b"answer", await send(hello("GitHub.com")))

    async def refused(name, data, why):
        check(name, (ep.UNRECOGNIZED_NAME, [], [], why), (await send(data), list(got), list(asked), logs[0] if logs else None))

    await refused("another name is refused, with no lookup", hello("evil.example"), "refused: evil.example")
    await refused("a name that only ends like an allowed one is refused", hello("evilnpmjs.org"), "refused: evilnpmjs.org")
    await refused("an allowed name as a prefix is refused", hello("npmjs.org.evil.example"), "refused: npmjs.org.evil.example")
    await refused("no server name is refused", hello(None), "refused: no server name")
    await refused("two server names are refused", with_ext(ok, sni("evil.example")), "refused: two server names")
    await refused("a name with a NUL is refused", with_ext(hello(None), sni("evil.example\0.npmjs.org")), "refused: bad server name")
    await refused("plain HTTP is refused", b"GET / HTTP/1.1\r\nHost: npmjs.org\r\n\r\n", "refused: not TLS")
    await refused("a broken length is refused", ok[:5] + ok[5:6] + (len(ok) - 10).to_bytes(3, "big") + ok[9:], "refused: data after the ClientHello")
    ep.HELLO_TIMEOUT = 0.2
    check("a client that never ends its hello is cut off", b"", await send(ok[:40]))

    for ip, want in (("127.0.0.1", "refused"), ("10.0.0.2", "refused"), ("169.254.169.254", "refused"), ("1.1.1.1", ["1.1.1.1"])):
        try:
            res = await ep.resolve(ip)
        except ep.Refused:
            res = "refused"
        check(f"a name that resolves to {ip}", want, res)


asyncio.run(main())
print("all checks pass" if not bad else f"{bad} failed")
sys.exit(bool(bad))
