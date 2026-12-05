#!/usr/bin/env python3
"""Measure direct and relayed TCP paths with bounded synthetic traffic."""

import argparse
import datetime as dt
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import socket
import statistics
import struct
import sys
import tempfile
import time


GREETING = b"HWM4"
PROBE_ID_BYTES = 16
BLOCK = bytes(range(256)) * 128
BLOCK_POSITION = struct.Struct("<I")
MAX_TRANSFER = 64 * 1024 * 1024


def endpoint(value):
    host, separator, port = value.rpartition(":")
    try:
        if not separator or not 1 <= int(port) <= 65535:
            raise ValueError
        host = host[1:-1] if host.startswith("[") and host.endswith("]") else host
        address = ipaddress.ip_address(host)
        if isinstance(address, ipaddress.IPv6Address) and address.ipv4_mapped is not None:
            address = address.ipv4_mapped
        return str(address), int(port)
    except ValueError as error:
        raise argparse.ArgumentTypeError("use an IP literal and TCP port") from error


def dial_endpoint(value):
    host, port = endpoint(value)
    address = ipaddress.ip_address(host)
    if address.is_unspecified or address.is_multicast:
        raise argparse.ArgumentTypeError("use a concrete unicast IP address for measurement")
    return host, port


def bounded_integer(minimum, maximum):
    def parse(value):
        try:
            number = int(value)
        except ValueError as error:
            raise argparse.ArgumentTypeError("expected an integer") from error
        if not minimum <= number <= maximum:
            raise argparse.ArgumentTypeError(f"expected {minimum} through {maximum}")
        return number

    return parse


def remaining(deadline):
    seconds = deadline - time.monotonic()
    if seconds <= 0:
        raise TimeoutError("measurement deadline elapsed")
    return seconds


def set_remaining(sock, deadline):
    sock.settimeout(remaining(deadline))


def receive(sock, size, deadline):
    result = bytearray()
    while len(result) < size:
        set_remaining(sock, deadline)
        chunk = sock.recv(size - len(result))
        if not chunk:
            raise ConnectionError("peer closed before the complete response")
        result.extend(chunk)
    return bytes(result)


def send(sock, data, deadline):
    set_remaining(sock, deadline)
    sock.sendall(data)


def payload(sock, size, deadline, *, upload):
    block = memoryview(bytearray(BLOCK))
    for position, offset in enumerate(range(0, size, len(block))):
        # A relay that repeats or reorders whole blocks must fail the byte check.
        BLOCK_POSITION.pack_into(block, 0, position)
        chunk = block[:min(len(block), size - offset)]
        if upload:
            send(sock, chunk, deadline)
        else:
            if receive(sock, len(chunk), deadline) != chunk:
                raise ConnectionError("measurement payload changed in transit")


def serve_connection(peer, deadline, probe_id):
    peer.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    send(peer, GREETING + probe_id, deadline)
    operation, count = struct.unpack("!cI", receive(peer, 5, deadline))
    if operation == b"p" and 1 <= count <= 256:
        for _ in range(count):
            if receive(peer, 1, deadline) != b"p":
                raise ValueError("invalid ping byte")
            send(peer, b"p", deadline)
    elif operation in (b"u", b"d") and 1 <= count <= MAX_TRANSFER:
        payload(peer, count, deadline, upload=operation == b"d")
        if operation == b"u":
            send(peer, b"a", deadline)
    elif operation == b"c" and count == 0:
        send(peer, b"a", deadline)
    else:
        raise ValueError("invalid measurement request")


def serve(args):
    host, port = args.bind
    family = socket.AF_INET6 if ":" in host else socket.AF_INET
    probe_id = secrets.token_bytes(PROBE_ID_BYTES)
    with socket.socket(family, socket.SOCK_STREAM) as listener:
        listener.bind((host, port))
        listener.listen(8)
        deadline = time.monotonic() + args.duration
        for _ in range(args.connections):
            try:
                set_remaining(listener, deadline)
                peer, _ = listener.accept()
            except TimeoutError:
                break
            with peer:
                try:
                    serve_connection(peer, min(deadline, time.monotonic() + args.timeout), probe_id)
                except (OSError, ValueError):
                    continue


def connect(address, deadline, expected_probe=None):
    started = time.monotonic_ns()
    sock = socket.create_connection(address, timeout=remaining(deadline))
    try:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        greeting = receive(sock, len(GREETING) + PROBE_ID_BYTES, deadline)
        if not greeting.startswith(GREETING):
            raise ConnectionError("measurement peer returned the wrong greeting")
        probe_id = greeting[len(GREETING):]
        if expected_probe is not None and probe_id != expected_probe:
            raise ConnectionError("measurement paths must reach the same running probe")
        return sock, (time.monotonic_ns() - started) / 1_000_000, probe_id
    except BaseException:
        sock.close()
        raise


def summary(samples):
    ordered = sorted(samples)
    return {"samples": len(samples), "median": statistics.median(samples),
            "p95": ordered[(95 * len(samples) + 99) // 100 - 1], "maximum": ordered[-1]}


def measure(address, args, run_deadline, expected_probe=None):
    deadline = min(run_deadline, time.monotonic() + args.timeout)
    sock, _, probe_id = connect(address, deadline, expected_probe)
    latencies = []
    with sock:
        send(sock, struct.pack("!cI", b"p", args.samples), deadline)
        for _ in range(args.samples):
            started = time.monotonic_ns()
            send(sock, b"p", deadline)
            if receive(sock, 1, deadline) != b"p":
                raise ConnectionError("invalid measurement ping response")
            latencies.append((time.monotonic_ns() - started) / 1_000_000)

    rates = {}
    for operation, label in ((b"u", "upload"), (b"d", "download")):
        deadline = min(run_deadline, time.monotonic() + args.timeout)
        sock, _, _ = connect(address, deadline, probe_id)
        with sock:
            started = time.monotonic_ns()
            send(sock, struct.pack("!cI", operation, args.bytes), deadline)
            payload(sock, args.bytes, deadline, upload=operation == b"u")
            if operation == b"u" and receive(sock, 1, deadline) != b"a":
                raise ConnectionError("measurement upload was incomplete")
            rates[label + "BytesPerSecond"] = args.bytes * 1_000_000_000 / max(1, time.monotonic_ns() - started)

    churn = []
    started = time.monotonic()
    for _ in range(args.connections):
        deadline = min(run_deadline, time.monotonic() + args.timeout)
        sock, elapsed, _ = connect(address, deadline, probe_id)
        with sock:
            send(sock, struct.pack("!cI", b"c", 0), deadline)
            if receive(sock, 1, deadline) != b"a":
                raise ConnectionError("measurement connection was not acknowledged")
        churn.append(elapsed)
    return ({"roundTripMilliseconds": summary(latencies), "connectToGreetingMilliseconds": summary(churn),
             "connectionsPerSecond": len(churn) / max(0.000001, time.monotonic() - started), **rates}, probe_id)


def run(args):
    if not re.fullmatch(r"[a-f0-9]{64}", args.artifact_sha256):
        raise ValueError("bind the report to one lowercase artifact SHA-256")
    if args.direct == args.relayed:
        raise ValueError("choose distinct direct and relayed addresses")
    deadline = time.monotonic() + args.duration
    direct, probe_id = measure(args.direct, args, deadline)
    relayed, _ = measure(args.relayed, args, deadline, probe_id)
    report = {"schemaVersion": 1, "kind": "hostwright-cluster-network-measurement", "tier": args.tier,
              "artifactSHA256": args.artifact_sha256, "recordedAt": dt.datetime.now(dt.timezone.utc).isoformat(),
              "probeInstanceSHA256": hashlib.sha256(probe_id).hexdigest(),
              "transferBytes": args.bytes, "direct": direct, "relayed": relayed,
              "relayMedianLatencyDeltaMilliseconds": relayed["roundTripMilliseconds"]["median"]
              - direct["roundTripMilliseconds"]["median"]}
    with tempfile.TemporaryDirectory(dir=args.output.parent, prefix=".hostwright-measurement-") as directory:
        recorded = Path(directory) / "report.json"
        with recorded.open("x", encoding="utf-8") as file:
            json.dump(report, file, sort_keys=True, indent=2, allow_nan=False)
            file.write("\n")
            file.flush()
            os.fsync(file.fileno())
        os.link(recorded, args.output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    server = commands.add_parser("serve")
    server.add_argument("--bind", type=endpoint, required=True)
    server.add_argument("--duration", type=bounded_integer(1, 3600), default=180)
    server.add_argument("--connections", type=bounded_integer(1, 512), default=128)
    client = commands.add_parser("measure")
    client.add_argument("--direct", type=dial_endpoint, required=True)
    client.add_argument("--relayed", type=dial_endpoint, required=True)
    client.add_argument("--tier", choices=("loopback", "T2", "T2b", "T3", "T4"), required=True)
    client.add_argument("--artifact-sha256", required=True)
    client.add_argument("--output", type=Path, required=True)
    client.add_argument("--samples", type=bounded_integer(1, 256), default=32)
    client.add_argument("--bytes", type=bounded_integer(1, MAX_TRANSFER), default=8 * 1024 * 1024)
    client.add_argument("--connections", type=bounded_integer(1, 128), default=16)
    client.add_argument("--duration", type=bounded_integer(1, 3600), default=180, help="total time budget in seconds across both paths")
    for command in (server, client):
        command.add_argument("--timeout", type=bounded_integer(1, 120), default=15, help="time budget in seconds per connection, including greeting and traffic")
    args = parser.parse_args()
    try:
        if args.command == "serve":
            serve(args)
        else:
            run(args)
    except (OSError, ValueError) as error:
        print(f"cluster measurement: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
