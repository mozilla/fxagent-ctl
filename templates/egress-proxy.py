#!/usr/bin/env python3
"""egress-proxy.py <port> <host>...   The agent user's HTTPS on a runner goes out through this, by hostname.

iptables sends each TCP 443 connection of the agent user here. The proxy reads the server name from the TLS ClientHello,
compares it with the allowlist (a host and its subdomains, as the DNS filter does), looks the name up itself and connects
to that. The address the agent chose is never used, so a CDN address that an allowed host shares opens nothing else.
It does not decrypt: the bytes pass through unchanged.
"""
import asyncio
import ipaddress
import re
import socket
import sys

NAME = re.compile(r"[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+")
MAX_HELLO = 65536
HELLO_TIMEOUT = 10
UNRECOGNIZED_NAME = b"\x15\x03\x01\x00\x02\x02\x70"  # so a client says "unrecognized name" and not "connection reset"


class Refused(Exception):
    pass


def allowed(name, hosts):
    return any(name == h or name.endswith("." + h) for h in hosts)


def server_name(hello):
    """The one server name of a ClientHello body (after the 4-byte handshake header). Raises Refused."""
    try:
        i = 34  # version, random
        i += 1 + hello[i]  # session id
        i += 2 + int.from_bytes(hello[i:i + 2], "big")  # cipher suites
        i += 1 + hello[i]  # compression
        end = i + 2 + int.from_bytes(hello[i:i + 2], "big")
        i += 2
        if end != len(hello):
            raise Refused("bad extensions length")
        found = []
        while i < end:
            kind, size = int.from_bytes(hello[i:i + 2], "big"), int.from_bytes(hello[i + 2:i + 4], "big")
            body = hello[i + 4:i + 4 + size]
            if len(body) != size or i + 4 + size > end:
                raise Refused("bad extension")
            if kind == 0:
                # One list with one host_name entry, as every client sends. Anything else is refused, not guessed at.
                n = int.from_bytes(body[3:5], "big")
                if int.from_bytes(body[:2], "big") != size - 2 or body[2] != 0 or n != size - 5:
                    raise Refused("bad server name")
                found.append(body[5:])
            i += 4 + size
    except IndexError:
        raise Refused("short hello") from None
    if len(found) != 1:
        raise Refused("no server name" if not found else "two server names")
    name = found[0].decode("ascii", "replace").lower()
    if not NAME.fullmatch(name):
        raise Refused("bad server name")
    return name


async def read_hello(reader):
    """The raw bytes read, and the ClientHello body. It can span TLS records and TCP segments."""
    raw, shake = b"", b""
    while True:
        head = await reader.readexactly(5)
        size = int.from_bytes(head[3:5], "big")
        if head[0] != 22 or head[1] != 3 or not size:
            raise Refused("not TLS")
        body = await reader.readexactly(size)
        raw += head + body
        shake += body
        if shake[0] != 1:
            raise Refused("not a ClientHello")
        if len(shake) >= 4:
            want = 4 + int.from_bytes(shake[1:4], "big")
            if len(shake) == want:
                return raw, shake[4:]
            if len(shake) > want:
                raise Refused("data after the ClientHello")
        if len(raw) > MAX_HELLO:
            raise Refused("long hello")


async def resolve(name):
    info = await asyncio.get_running_loop().getaddrinfo(name, 443, family=socket.AF_INET, type=socket.SOCK_STREAM)
    ips = [a[4][0] for a in info]
    if not ips or not all(ipaddress.ip_address(ip).is_global for ip in ips):
        raise Refused("a private address for " + name)
    return ips


async def connect(ips):
    for ip in ips[:3]:
        try:
            return await asyncio.wait_for(asyncio.open_connection(ip, 443), 10)
        except (OSError, asyncio.TimeoutError):
            continue
    raise OSError("no address answered")


async def pump(reader, writer):
    while data := await reader.read(262144):
        writer.write(data)
        await writer.drain()
    if writer.can_write_eof():
        writer.write_eof()


def handler(hosts, resolve=resolve, connect=connect, log=print):
    async def handle(reader, writer):
        up = None
        try:
            raw, hello = await asyncio.wait_for(read_hello(reader), HELLO_TIMEOUT)
            name = server_name(hello)
            if not allowed(name, hosts):
                raise Refused(name)
            up_reader, up = await connect(await resolve(name))
            up.write(raw)
            await asyncio.gather(pump(reader, up), pump(up_reader, writer))
        except Refused as e:
            log(f"refused: {e}", flush=True)
            writer.write(UNRECOGNIZED_NAME)
        except (OSError, asyncio.IncompleteReadError, asyncio.TimeoutError):
            pass
        finally:
            for w in (writer, up):
                if w:
                    w.close()
    return handle


async def main(port, hosts):
    if not hosts or not all(NAME.fullmatch(h) for h in hosts):
        sys.exit("egress-proxy: a host is not a plain name")
    server = await asyncio.start_server(handler(hosts), "127.0.0.1", port, backlog=1024)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    asyncio.run(main(int(sys.argv[1]), sys.argv[2:]))
