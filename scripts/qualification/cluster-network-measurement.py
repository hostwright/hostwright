#!/usr/bin/env python3
"""Measure direct and relayed TCP paths with bounded synthetic traffic."""

import argparse
from contextlib import ExitStack
import datetime as dt
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import select
import socket
import statistics
import struct
import sys
import tempfile
import time
import uuid


GREETING = b"HWM4"
PROBE_ID_BYTES = 16
NODE_ID_BYTES = 16
UNSCOPED_NODE = bytes(NODE_ID_BYTES)
BLOCK = bytes(range(256)) * 128
BLOCK_POSITION = struct.Struct("<I")
MAX_TRANSFER = 64 * 1024 * 1024
PROBE_PATH = "/opt/hostwright-proof/cluster-network-measurement.py"


def probe_manifest(args):
    if re.fullmatch(r"[a-z0-9][a-z0-9./:_-]*@sha256:[a-f0-9]{64}", args.image) is None:
        raise ValueError("use a digest-pinned ARM64 probe image")
    names = (args.project, args.control_name, args.worker_name)
    if any(re.fullmatch(r"[a-z0-9][a-z0-9-]{0,62}", name) is None for name in names) or args.control_name == args.worker_name:
        raise ValueError("use a manifest project name and distinct enrolled node names")
    def service(node):
        return {
            "image": args.image,
            "platform": {"os": "linux", "architecture": "arm64"},
            "networks": ["measurement"],
            "resources": {"requests": {"cpus": 1, "memory": "256MiB"}, "limits": {"cpus": 1, "memory": "256MiB"}},
            "scheduling": {"requiredAffinity": [{"key": "hostwright.io/node", "operator": "in", "values": [node]}]},
        }

    return {
        "version": 3,
        "project": args.project,
        "imagePolicy": "require-digest",
        "networks": {"measurement": {}},
        "services": {
            "control-anchor": {**service(args.control_name), "entrypoint": ["/bin/sleep"], "command": [str(args.duration)]},
            "probe": {
                **service(args.worker_name),
                "entrypoint": ["python3", "-B", PROBE_PATH],
                "command": ["serve", "--bind", f"0.0.0.0:{args.port}", "--node", str(args.worker_node),
                            "--duration", str(args.duration), "--connections", "512"],
                "ports": [{"target": args.port, "protocol": "tcp"}],
            },
        },
    }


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


def node_uuid(value):
    try:
        identifier = uuid.UUID(value)
        if identifier.int and str(identifier) == value:
            return identifier
    except ValueError:
        pass
    raise argparse.ArgumentTypeError("use a canonical nonzero node UUID")


def measurement_topology(args):
    workers = sorted(args.worker_node)
    if args.tier == "loopback":
        if args.control_node is not None or workers:
            raise ValueError("loopback measurements do not take cluster node UUIDs")
        return {}
    worker_limit = 1 if args.tier == "T2b" else 2
    if args.control_node is None or not 1 <= len(workers) <= worker_limit or len({args.control_node, *workers}) != len(workers) + 1:
        raise ValueError("specify the control node and the distinct enrolled workers for this tier")
    return {"controlNodeUUID": str(args.control_node), "workerNodeUUIDs": [str(worker) for worker in workers]}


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


def serve_connection(peer, deadline, probe_id, node_id=UNSCOPED_NODE):
    peer.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    send(peer, GREETING + probe_id + node_id, deadline)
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
    addresses = args.bind
    if len(addresses) > 1:
        hosts = [ipaddress.ip_address(host) for host, _ in addresses]
        ports = {port for _, port in addresses}
        if (len(hosts) != 2 or len(set(hosts)) != 2 or len(ports) != 1
                or not any(host.is_loopback for host in hosts)
                or not all(host.is_private and not host.is_unspecified and not host.is_multicast for host in hosts)):
            raise ValueError("dual binding requires loopback and a distinct private address on the same port")
    if args.exit_receipt is not None and (len(addresses) != 2 or args.node is None):
        raise ValueError("a T3 exit receipt requires dual binding and the enrolled worker UUID")
    probe_id = secrets.token_bytes(PROBE_ID_BYTES)
    node_id = args.node.bytes if args.node is not None else UNSCOPED_NODE
    accepted = completed = 0
    with ExitStack() as stack:
        listeners = []
        for host, port in addresses:
            family = socket.AF_INET6 if ":" in host else socket.AF_INET
            listener = stack.enter_context(socket.socket(family, socket.SOCK_STREAM))
            listener.bind((host, port))
            listeners.append(listener)
        for listener in listeners:
            listener.listen(8)
        started = time.time_ns() // 1_000_000
        deadline = time.monotonic() + args.duration
        for _ in range(args.connections):
            try:
                ready, _, _ = select.select(listeners, [], [], remaining(deadline))
                if not ready:
                    break
                peer, _ = ready[0].accept()
            except TimeoutError:
                break
            accepted += 1
            with peer:
                try:
                    serve_connection(peer, min(deadline, time.monotonic() + args.timeout), probe_id, node_id)
                except (OSError, ValueError):
                    continue
            completed += 1
    if args.exit_receipt is not None:
        write_report(args.exit_receipt, {
            "schemaVersion": 1, "kind": "hostwright-network-probe-exit", "probeNodeUUID": str(args.node),
            "probeInstanceSHA256": hashlib.sha256(probe_id).hexdigest(),
            "startedAtMilliseconds": started, "finishedAtMilliseconds": time.time_ns() // 1_000_000,
            "connectionLimit": args.connections, "acceptedConnections": accepted, "completedConnections": completed,
        })


def connect(address, deadline, expected_probe=None, workers=()):
    started = time.monotonic_ns()
    sock = socket.create_connection(address, timeout=remaining(deadline))
    try:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        greeting = receive(sock, len(GREETING) + PROBE_ID_BYTES + NODE_ID_BYTES, deadline)
        if not greeting.startswith(GREETING):
            raise ConnectionError("measurement peer returned the wrong greeting")
        probe = greeting[len(GREETING):]
        probe_node = uuid.UUID(bytes=probe[PROBE_ID_BYTES:])
        if workers and probe_node not in workers:
            raise ConnectionError("measurement probe is outside the declared worker roster")
        if expected_probe is not None and probe != expected_probe:
            raise ConnectionError("measurement paths must reach the same running probe")
        return sock, (time.monotonic_ns() - started) / 1_000_000, probe
    except BaseException:
        sock.close()
        raise


def summary(samples):
    ordered = sorted(samples)
    return {"samples": len(samples), "median": statistics.median(samples),
            "p95": ordered[(95 * len(samples) + 99) // 100 - 1], "maximum": ordered[-1]}


def measure(address, args, run_deadline, expected_probe=None):
    deadline = min(run_deadline, time.monotonic() + args.timeout)
    sock, _, probe = connect(address, deadline, expected_probe, args.worker_node)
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
        sock, _, _ = connect(address, deadline, probe)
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
        sock, elapsed, _ = connect(address, deadline, probe)
        with sock:
            send(sock, struct.pack("!cI", b"c", 0), deadline)
            if receive(sock, 1, deadline) != b"a":
                raise ConnectionError("measurement connection was not acknowledged")
        churn.append(elapsed)
    return ({"roundTripMilliseconds": summary(latencies), "connectToGreetingMilliseconds": summary(churn),
             "connectionsPerSecond": len(churn) / max(0.000001, time.monotonic() - started), **rates}, probe)


def run(args):
    if not re.fullmatch(r"[a-f0-9]{64}", args.artifact_sha256):
        raise ValueError("bind the report to one lowercase artifact SHA-256")
    if args.direct == args.relayed:
        raise ValueError("choose distinct direct and relayed addresses")
    manifest = args.proof_manifest_sha256
    if manifest is not None and not re.fullmatch(r"[a-f0-9]{64}", manifest):
        raise ValueError("bind the report to one lowercase proof manifest SHA-256")
    if args.tier == "T4" and manifest is None:
        raise ValueError("T4 measurement requires an approved proof manifest SHA-256")
    network_manifest = args.network_manifest_sha256
    if network_manifest is not None and (network_manifest == manifest or not re.fullmatch(r"[a-f0-9]{64}", network_manifest)):
        raise ValueError("bind the report to a distinct lowercase S14 probe manifest SHA-256")
    if args.tier == "T4" and network_manifest is None:
        raise ValueError("T4 measurement requires an approved S14 probe manifest SHA-256")
    topology = measurement_topology(args)
    deadline = time.monotonic() + args.duration
    started = time.time_ns() // 1_000_000
    direct, probe = measure(args.direct, args, deadline)
    relayed_started = time.time_ns() // 1_000_000
    relayed, _ = measure(args.relayed, args, deadline, probe)
    report = {"schemaVersion": 2, "kind": "hostwright-cluster-network-measurement", "tier": args.tier, **topology,
              "artifactSHA256": args.artifact_sha256, "recordedAt": dt.datetime.now(dt.timezone.utc).isoformat(),
              "startedAtMilliseconds": started, "relayedStartedAtMilliseconds": relayed_started,
              "finishedAtMilliseconds": time.time_ns() // 1_000_000,
              "probeInstanceSHA256": hashlib.sha256(probe[:PROBE_ID_BYTES]).hexdigest(),
              "transferBytes": args.bytes, "direct": direct, "relayed": relayed,
              "relayMedianLatencyDeltaMilliseconds": relayed["roundTripMilliseconds"]["median"]
              - direct["roundTripMilliseconds"]["median"]}
    if manifest is not None:
        report["proofManifestSHA256"] = manifest
    if network_manifest is not None:
        report["networkManifestSHA256"] = network_manifest
    if topology:
        report["probeNodeUUID"] = str(uuid.UUID(bytes=probe[PROBE_ID_BYTES:]))
    write_report(args.output, report)


def write_report(path, report):
    with tempfile.TemporaryDirectory(dir=path.parent, prefix=".hostwright-measurement-") as directory:
        recorded = Path(directory) / "report.json"
        with recorded.open("x", encoding="utf-8") as file:
            json.dump(report, file, sort_keys=True, indent=2, allow_nan=False)
            file.write("\n")
            file.flush()
            os.fsync(file.fileno())
        os.link(recorded, path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    server = commands.add_parser("serve")
    server.add_argument("--bind", type=endpoint, action="append", required=True,
                        help="repeat once for a T3 VM's loopback and private addresses")
    server.add_argument("--node", type=node_uuid, help="enrolled worker UUID for cluster measurements")
    server.add_argument("--exit-receipt", type=Path, help="write the T3 probe's receipt after closing both listeners")
    server.add_argument("--duration", type=bounded_integer(1, 3600), default=180)
    server.add_argument("--connections", type=bounded_integer(1, 512), default=128)
    client = commands.add_parser("measure")
    client.add_argument("--direct", type=dial_endpoint, required=True)
    client.add_argument("--relayed", type=dial_endpoint, required=True)
    client.add_argument("--tier", choices=("loopback", "T2", "T2b", "T3", "T4"), required=True)
    client.add_argument("--artifact-sha256", required=True)
    client.add_argument("--proof-manifest-sha256", help="digest of the approved proof manifest, required for T4")
    client.add_argument("--network-manifest-sha256", help="approved S14 probe manifest SHA-256")
    client.add_argument("--control-node", type=node_uuid)
    client.add_argument("--worker-node", type=node_uuid, action="append", default=[])
    client.add_argument("--output", type=Path, required=True)
    client.add_argument("--samples", type=bounded_integer(1, 256), default=32)
    client.add_argument("--bytes", type=bounded_integer(1, MAX_TRANSFER), default=8 * 1024 * 1024)
    client.add_argument("--connections", type=bounded_integer(1, 128), default=16)
    client.add_argument("--duration", type=bounded_integer(1, 3600), default=180, help="total time budget in seconds across both paths")
    for command in (server, client):
        command.add_argument("--timeout", type=bounded_integer(1, 120), default=15, help="time budget in seconds per connection, including greeting and traffic")
    manifest = commands.add_parser("manifest", help="render the dedicated control and worker probe deployment")
    manifest.add_argument("--image", required=True, help="digest-pinned ARM64 probe image from the Containerfile")
    manifest.add_argument("--project", default="hostwright-proof-s14")
    manifest.add_argument("--control-name", default="control")
    manifest.add_argument("--worker-name", required=True)
    manifest.add_argument("--worker-node", type=node_uuid, required=True)
    manifest.add_argument("--port", type=bounded_integer(1024, 65535), default=8094)
    manifest.add_argument("--duration", type=bounded_integer(1, 3600), default=1800)
    args = parser.parse_args()
    try:
        if args.command == "manifest":
            print(json.dumps(probe_manifest(args), sort_keys=True, indent=2))
        elif args.command == "serve":
            serve(args)
        else:
            run(args)
    except (OSError, ValueError) as error:
        print(f"cluster measurement: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
