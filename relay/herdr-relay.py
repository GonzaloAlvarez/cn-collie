#!/usr/bin/env python3
"""Loopback TCP to Herdr Unix-socket relay for cn-collie (the macOS side).

Docker Desktop cannot bind-mount a macOS Unix socket into a container, so this
process listens on 127.0.0.1:<port> and opens one connection to the Herdr socket
per accepted client, pumping bytes both ways and propagating EOF in each direction
(Herdr RPC is one-shot: the server answers once and closes; the events.subscribe
stream stays open). Inside the stack, the `herdr-relay` service (socat) turns the
TCP port back into /run/herdr/herdr.sock for Collie.

Standard library only, Python >= 3.9 (the Xcode CLT interpreter). collie.sh runs it
from a launchd agent; `--check` connects to the socket once and exits 0 or 1.
"""
import argparse
import asyncio
import logging
import os
import socket
import sys
import time

LOG = logging.getLogger("herdr-relay")
CHUNK = 64 * 1024
LOOPBACK = ("127.0.0.1", "::1", "localhost")


class Throttle:
    """Let a repeated warning through at most once per `every` seconds."""

    def __init__(self, every=30.0):
        self.every = every
        self.last = None  # not 0.0: macOS monotonic() starts near zero, which would mute the first warning
        self.suppressed = 0

    def ok(self):
        now = time.monotonic()
        if self.last is None or now - self.last >= self.every:
            n, self.suppressed, self.last = self.suppressed, 0, now
            return True, n
        self.suppressed += 1
        return False, 0


async def pump(reader, writer, label):
    """Copy reader -> writer until EOF, then half-close the writer."""
    try:
        while True:
            data = await reader.read(CHUNK)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except (ConnectionError, OSError) as exc:
        LOG.debug("%s: %s", label, exc)
    finally:
        try:
            if writer.can_write_eof():
                writer.write_eof()
        except (ConnectionError, OSError):
            pass


async def close(writer):
    try:
        writer.close()
        await writer.wait_closed()
    except (ConnectionError, OSError):
        pass


async def handle(client_r, client_w, socket_path, throttle):
    try:
        herdr_r, herdr_w = await asyncio.open_unix_connection(socket_path)
    except OSError as exc:
        say, n = throttle.ok()
        if say:
            LOG.warning("herdr socket %s unavailable: %s (%d similar suppressed)", socket_path, exc, n)
        await close(client_w)
        return
    try:
        await asyncio.gather(
            pump(client_r, herdr_w, "client->herdr"),
            pump(herdr_r, client_w, "herdr->client"),
        )
    finally:
        await close(herdr_w)
        await close(client_w)


async def serve(host, port, socket_path):
    throttle = Throttle()

    async def on_client(reader, writer):
        await handle(reader, writer, socket_path, throttle)

    server = await asyncio.start_server(on_client, host, port)
    LOG.info("listening on %s:%d -> %s", host, port, socket_path)
    async with server:
        await server.serve_forever()


def check(socket_path):
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(3)
            s.connect(socket_path)
    except OSError as exc:
        print("herdr socket %s: %s" % (socket_path, exc), file=sys.stderr)
        return 1
    print("herdr socket %s: reachable" % socket_path)
    return 0


def parse_listen(value):
    host, _, port = value.rpartition(":")
    if not port.isdigit():
        raise argparse.ArgumentTypeError("--listen wants host:port, got %r" % value)
    return host or "127.0.0.1", int(port)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--listen", default="127.0.0.1:48787", help="host:port to listen on (loopback only)")
    ap.add_argument(
        "--socket",
        default=os.path.expanduser("~/.config/herdr/herdr.sock"),
        help="Herdr Unix socket to forward to",
    )
    ap.add_argument("--check", action="store_true", help="connect to the socket once and exit 0/1")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args(argv)
    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s %(levelname)s %(message)s",
        stream=sys.stderr,
    )
    if args.check:
        return check(args.socket)
    host, port = parse_listen(args.listen)
    if host not in LOOPBACK:
        ap.error("refusing %s: the relay is remote shell access to Herdr, listen on loopback only" % host)
    try:
        asyncio.run(serve(host, port, args.socket))
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
