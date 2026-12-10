#!/usr/bin/env python3
"""Serve the nonsecret TCP, HTTP and WebSocket challenges used by cluster proof."""

import argparse
import base64
import binascii
import hashlib
import http.client
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
import re
import secrets
import socket
from socketserver import StreamRequestHandler, TCPServer
import time


CHALLENGE = re.compile(r"[a-f0-9]{64}")
NONCE = re.compile(r"nonce=([a-f0-9]{32}|[a-f0-9]{64})")
WEBSOCKET_GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
SERVER_FIRST_NONCE = re.compile(rb"[a-f0-9]{64}\n")


def challenge_bytes(challenge):
    if not isinstance(challenge, str) or not CHALLENGE.fullmatch(challenge):
        raise ValueError("use a nonsecret challenge of 64 lowercase hexadecimal digits")
    return challenge.encode("ascii")


def ingress_manifest(image, control, worker, hostname, listen_port, target_port, challenge):
    name = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
    if not image or not re.fullmatch(r"[a-z0-9][a-z0-9./:_-]*@sha256:[a-f0-9]{64}", image):
        raise ValueError("use a digest-pinned proof workload image")
    if not worker or not all(re.fullmatch(name, node) for node in (control, worker)) or control == worker:
        raise ValueError("use distinct enrolled control and worker names")
    if len(hostname) > 253 or not all(re.fullmatch(name, label) for label in hostname.split(".")):
        raise ValueError("use an exact lowercase ingress hostname")
    if not 1024 <= listen_port <= 65535 or not 1024 <= target_port <= 65535 or listen_port == target_port:
        raise ValueError("use separate unprivileged listener and target TCP ports")
    challenge_bytes(challenge)

    def service(node):
        return {
            "image": image, "platform": {"os": "linux", "architecture": "arm64"}, "networks": ["ingress"],
            "resources": {"requests": {"cpus": 1, "memory": "256MiB"}, "limits": {"cpus": 1, "memory": "256MiB"}},
            "scheduling": {"requiredAffinity": [{"key": "hostwright.io/node", "operator": "in", "values": [node]}]},
        }

    return {
        "version": 3, "project": "hostwright-proof-s4", "imagePolicy": "require-digest", "networks": {"ingress": {}},
        "ingress": {"proof": {"port": listen_port, "routes": [
            {"hostname": hostname, "pathPrefix": f"/proof-{path}", "methods": ["GET"], "protocol": protocol,
             "targetService": "web", "targetPort": target_port}
            for path, protocol in (("http", "http"), ("ws", "websocket"))
        ]}},
        "services": {
            "control-anchor": {**service(control), "entrypoint": ["/bin/sleep"], "command": ["1800"]},
            "web": {**service(worker), "entrypoint": ["python3", "-B", "/opt/hostwright-proof/cluster-proof-workload.py"],
                    "command": ["--bind", "0.0.0.0", "--port", str(target_port)],
                    "env": {"HOSTWRIGHT_PROOF_CHALLENGE": challenge}, "ports": [{"target": target_port, "protocol": "tcp"}]},
        },
    }


class ServerFirstProofServer(TCPServer):
    def __init__(self, address, challenge):
        self.challenge = challenge_bytes(challenge)
        super().__init__(address, ServerFirstProofHandler)


class ServerFirstProofHandler(StreamRequestHandler):
    timeout = 5

    def handle(self):
        try:
            self.wfile.write(self.server.challenge + b"\n")
            nonce = self.rfile.readline(66)
            if SERVER_FIRST_NONCE.fullmatch(nonce):
                self.wfile.write(nonce)
        except (TimeoutError, ConnectionError):
            return


def probe_server_first(host, port, challenge):
    greeting = challenge_bytes(challenge) + b"\n"
    nonce = secrets.token_hex(32).encode("ascii") + b"\n"
    started = time.time_ns() // 1_000_000
    with socket.create_connection((host, port), timeout=5) as connection, connection.makefile("rb") as stream:
        if stream.readline(66) != greeting:
            raise ValueError("unexpected initial TCP greeting")
        connection.sendall(nonce)
        if stream.read(len(nonce) + 1) != nonce:
            raise ValueError("unexpected TCP nonce response")
        return {"target": host, "port": port, "peerAddress": connection.getpeername()[0],
                "nonce": nonce.rstrip().decode("ascii"), "greetingBeforeWrite": True,
                "startedAtMilliseconds": started, "finishedAtMilliseconds": time.time_ns() // 1_000_000}


def probe_http(host, port, challenge):
    nonce = secrets.token_hex(32)
    expected = challenge_bytes(challenge) + b"\n" + nonce.encode("ascii")
    started = time.time_ns() // 1_000_000
    connection = http.client.HTTPConnection(host, port, timeout=5)
    try:
        connection.connect()
        peer = connection.sock.getpeername()[0]
        connection.request("GET", f"/proof-http?nonce={nonce}")
        with connection.getresponse() as response:
            if response.status != 200 or response.read(len(expected) + 1) != expected:
                raise ValueError("unexpected HTTP challenge or nonce response")
        return {"target": host, "port": port, "peerAddress": peer, "nonce": nonce, "status": 200,
                "startedAtMilliseconds": started, "finishedAtMilliseconds": time.time_ns() // 1_000_000}
    finally:
        connection.close()


class ProofServer(HTTPServer):
    def __init__(self, address, challenge):
        self.challenge = challenge_bytes(challenge)
        super().__init__(address, ProofHandler)

    def get_request(self):
        connection, address = super().get_request()
        connection.settimeout(5)
        return connection, address


class ProofHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        self.close_connection = True
        path, _, query = self.path.partition("?")
        if self.path == "/readyz":
            self.reply(200, b"ready\n")
            return
        if path not in ("/proof-http", "/proof-ws"):
            self.reply(404, b"unknown proof endpoint\n")
            return
        match = NONCE.fullmatch(query)
        if match is None or (path == "/proof-ws" and len(match[1]) != 32):
            self.reply(400, b"invalid proof nonce\n")
            return
        payload = self.server.challenge + b"\n" + match[1].encode("ascii")
        if path == "/proof-http":
            self.reply(200, payload)
        else:
            self.websocket(payload)

    def reply(self, status, payload):
        self.send_response(status)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.send_header("Content-Type", "text/plain; charset=ascii")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def websocket(self, payload):
        key = self.headers.get("Sec-WebSocket-Key", "")
        try:
            key_bytes = key.encode("ascii")
            key_length = len(base64.b64decode(key_bytes, validate=True))
        except (UnicodeEncodeError, binascii.Error):
            key_length = 0
        connection = {part.strip().lower() for part in self.headers.get("Connection", "").split(",")}
        if (key_length != 16 or "upgrade" not in connection
                or self.headers.get("Upgrade", "").lower() != "websocket"
                or self.headers.get("Sec-WebSocket-Version") != "13"):
            self.reply(400, b"invalid WebSocket upgrade\n")
            return
        accept = base64.b64encode(hashlib.sha1(key_bytes + WEBSOCKET_GUID).digest()).decode("ascii")
        self.send_response(101)
        self.send_header("Connection", "Upgrade")
        self.send_header("Upgrade", "websocket")
        self.send_header("Sec-WebSocket-Accept", accept)
        self.end_headers()
        self.wfile.write(bytes((0x81, len(payload))) + payload)

    def log_message(self, *_):
        pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8080)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--server-first", action="store_true", help="serve a TCP greeting before reading client data")
    mode.add_argument("--probe-server-first", metavar="HOST", help="verify a server-first greeting and a fresh nonce")
    mode.add_argument("--probe-http", metavar="HOST", help="verify the HTTP challenge and a fresh nonce")
    mode.add_argument("--render-ingress-manifest", action="store_true", help="print the dedicated S4 cluster manifest")
    parser.add_argument("--image", help="digest-pinned proof workload image for the S4 manifest")
    parser.add_argument("--control-name", help="enrolled control name for the S4 manifest")
    parser.add_argument("--worker-name", help="enrolled worker name for the S4 manifest")
    parser.add_argument("--ingress-host", help="exact hostname for the S4 routes")
    parser.add_argument("--ingress-port", type=int, help="control Mac ingress listen port for the S4 manifest")
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("--port must be between 1 and 65535")
    try:
        challenge = os.environ.get("HOSTWRIGHT_PROOF_CHALLENGE")
        if args.render_ingress_manifest:
            print(json.dumps(ingress_manifest(args.image, args.control_name or "control", args.worker_name,
                args.ingress_host or "proof.example", args.ingress_port if args.ingress_port is not None else 18080,
                args.port, challenge), sort_keys=True, indent=2))
            return
        if any(value is not None for value in (args.image, args.control_name, args.worker_name, args.ingress_host, args.ingress_port)):
            parser.error("provide S4 manifest options with --render-ingress-manifest")
        if args.probe_server_first:
            print(json.dumps(probe_server_first(args.probe_server_first, args.port, challenge), sort_keys=True))
            return
        if args.probe_http:
            print(json.dumps(probe_http(args.probe_http, args.port, challenge), sort_keys=True))
            return
        server_type = ServerFirstProofServer if args.server_first else ProofServer
        with server_type((args.bind, args.port), challenge) as server:
            server.serve_forever()
    except (OSError, ValueError, http.client.HTTPException) as error:
        parser.exit(1, f"cluster proof workload: {error}\n")


if __name__ == "__main__":
    main()
