#!/usr/bin/env python3
"""Offline relay smoke test. No root, network access or VPN keys are needed."""
import errno
import secrets
import select
import socket
import struct
import subprocess
import sys
import time
from contextlib import ExitStack
from pathlib import Path

LOCAL = "127.0.0.1"


def check(ok, message):
    if not ok:
        raise RuntimeError(message)


def udp():
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind((LOCAL, 0))
    sock.settimeout(2)
    return sock


def wait_bound(process, address):
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        check(process.poll() is None, "relay exited at startup")
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            try:
                probe.bind(address)
            except OSError as exc:
                if exc.errno == errno.EADDRINUSE:
                    return
                raise
        time.sleep(0.02)
    raise RuntimeError("relay did not bind the test port")


def packet(client, seq, size, reply=False):
    # Synthetic message framing only. The body is opaque random data.
    sender, receiver = client + 100, client + 200
    if reply:
        sender, receiver = receiver, sender
    if seq == 0:
        if reply:
            return struct.pack("<III", 2, sender, receiver) + secrets.token_bytes(80)
        return struct.pack("<II", 1, sender) + secrets.token_bytes(140)
    return struct.pack("<IIQ", 4, receiver, seq - 1) + secrets.token_bytes(size - 16)


def exercise(backend, clients, address):
    for bad in (b"unrelated UDP", b"\x01"+bytes(146), b"\x04"+bytes(30), b"\x04\x01"+bytes(30)):
        clients[0].sendto(bad, address)
    check(not select.select([backend], [], [], 0.1)[0], "invalid request was forwarded")
    sizes = [148, 32, 1392, 1408, 8192] + [16 * (2 + secrets.randbelow(87)) for _ in range(8)]
    for seq, size in enumerate(sizes):
        pending = {}
        for index, client in enumerate(clients):
            payload = packet(index, seq, size)
            pending[payload] = index
            client.sendto(payload, address)
        routes = {}
        for _ in clients:
            payload, source = backend.recvfrom(65535)
            check(source[0] == LOCAL, "non-loopback upstream source")
            check(payload in pending, "corrupt, duplicate or unexpected request")
            routes[pending.pop(payload)] = source
        check(len(set(routes.values())) == len(clients), "clients shared an upstream socket")
        if seq == 0:
            backend.sendto(b"not WireGuard", routes[0])
            with udp() as other_source:
                other_source.sendto(packet(0, seq, size, reply=True), routes[0])
            check(not select.select(clients, [], [], 0.1)[0], "invalid or unrelated source reply was forwarded")
        # Return replies in reverse request order, with unrelated random payloads.
        for index in reversed(range(len(clients))):
            response = packet(index, seq, size, reply=True)
            backend.sendto(response, routes[index])
            readable, _, _ = select.select(clients, [], [], 2)
            check(readable == [clients[index]], "missing, duplicated or cross-delivered reply")
            data, source = clients[index].recvfrom(65535)
            check((data, source) == (response, address), "reply content or source changed")
    check(not select.select([backend, *clients], [], [], 0.1)[0], "unexpected trailing packet")
    print(f"PASS: {len(clients)} clients, {len(sizes)*len(clients)} loopback UDP round trips")


def main():
    binary = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(__file__).with_name("zen-relay").resolve()
    with ExitStack() as stack:
        backend = stack.enter_context(udp())
        clients = [stack.enter_context(udp()) for _ in range(6)]
        with udp() as reservation:
            address = reservation.getsockname()
        relay = subprocess.Popen([str(binary), LOCAL, str(address[1]), str(backend.getsockname()[1])])
        try:
            wait_bound(relay, address)
            exercise(backend, clients, address)
            check(relay.poll() is None, "relay exited during the test")
        finally:
            relay.terminate()
            try:
                relay.wait(timeout=2)
            except subprocess.TimeoutExpired:
                relay.kill()
                relay.wait()


if __name__ == "__main__":
    main()
