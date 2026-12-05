#!/usr/bin/env python3
"""Exercise the qualification protocol with disposable loopback sockets."""

import argparse
from contextlib import contextmanager
import hashlib
import importlib.util
import json
from pathlib import Path
import select
import socket
import socketserver
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch


SPEC = importlib.util.spec_from_file_location("cluster_network_measurement", Path(__file__).with_name("cluster-network-measurement.py"))
MEASURE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MEASURE)


class Probe(socketserver.BaseRequestHandler):
    def handle(self):
        self.server.accepted += 1
        deadline = time.monotonic() + 3
        probe_id = self.server.probe_id
        if self.server.next_probe_id is not None and self.server.accepted > 1:
            probe_id = self.server.next_probe_id
        if self.server.drop_churn_ack and self.server.accepted == 4:
            MEASURE.send(self.request, MEASURE.GREETING + probe_id, deadline)
            MEASURE.receive(self.request, 5, deadline)
        else:
            try:
                MEASURE.serve_connection(self.request, deadline, probe_id)
            except (OSError, ValueError):
                pass


class Relay(socketserver.BaseRequestHandler):
    def handle(self):
        with socket.create_connection(self.server.target, timeout=3) as upstream:
            self.request.settimeout(3)
            peers = {self.request: upstream, upstream: self.request}
            while peers:
                available, _, _ = select.select(peers, [], [], 3)
                if not available:
                    return
                for source in available:
                    destination = peers[source]
                    data = source.recv(65_536)
                    if data:
                        destination.sendall(data)
                    else:
                        destination.shutdown(socket.SHUT_WR)
                        del peers[source]


@contextmanager
def listening(handler, **settings):
    with socketserver.TCPServer(("127.0.0.1", 0), handler) as server:
        for key, value in {"accepted": 0, "next_probe_id": None, "drop_churn_ack": False, **settings}.items():
            setattr(server, key, value)
        worker = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        worker.start()
        try:
            yield server.server_address
        finally:
            server.shutdown()
            worker.join(timeout=3)


def options(direct, relayed, output):
    return SimpleNamespace(direct=direct, relayed=relayed, tier="loopback", artifact_sha256="a" * 64,
                           output=output, samples=3, bytes=65_537, connections=2, timeout=3, duration=10)


class NetworkMeasurementTests(unittest.TestCase):
    def test_transfer_rejects_repeated_or_reordered_blocks(self):
        size = 2 * len(MEASURE.BLOCK) + 3
        chunks = []
        with patch.object(MEASURE, "send", side_effect=lambda _, data, __: chunks.append(bytes(data))):
            MEASURE.payload(None, size, 0, upload=True)
        self.assertEqual([len(chunk) for chunk in chunks], [len(MEASURE.BLOCK), len(MEASURE.BLOCK), 3])
        self.assertNotEqual(chunks[0], chunks[1])
        with patch.object(MEASURE, "receive", side_effect=chunks) as received:
            MEASURE.payload(None, size, 0, upload=False)
        self.assertEqual([call.args[1] for call in received.call_args_list], [len(chunk) for chunk in chunks])

        for bad_chunks in ([chunks[0], chunks[0], chunks[2]], [chunks[1], chunks[0], chunks[2]]):
            with self.subTest(), patch.object(MEASURE, "receive", side_effect=bad_chunks):
                with self.assertRaisesRegex(ConnectionError, "payload changed"):
                    MEASURE.payload(None, size, 0, upload=False)

    def test_both_paths_measure_one_probe_without_recording_addresses(self):
        with tempfile.TemporaryDirectory() as directory, listening(Probe, probe_id=b"p" * 16) as direct:
            with listening(Relay, target=direct) as relay:
                path = Path(directory) / "measurement.json"
                MEASURE.run(options(direct, relay, path))
                raw = path.read_text()
                report = json.loads(raw)
        self.assertEqual(report["tier"], "loopback")
        self.assertEqual(report["probeInstanceSHA256"], hashlib.sha256(b"p" * 16).hexdigest())
        self.assertEqual(report["transferBytes"], 65_537)
        self.assertNotIn("127.0.0.1", raw)
        for path in ("direct", "relayed"):
            measurements = report[path]
            self.assertEqual(measurements["roundTripMilliseconds"]["samples"], 3)
            self.assertEqual(measurements["connectToGreetingMilliseconds"]["samples"], 2)
            for rate in ("uploadBytesPerSecond", "downloadBytesPerSecond", "connectionsPerSecond"):
                self.assertGreater(measurements[rate], 0)
        self.assertEqual(report["relayMedianLatencyDeltaMilliseconds"],
                         report["relayed"]["roundTripMilliseconds"]["median"] - report["direct"]["roundTripMilliseconds"]["median"])

    def test_write_failure_does_not_publish_partial_report(self):
        def interrupt_write(_, file, **kwargs):
            file.write('{"schemaVersion":')
            raise OSError("simulated report write failure")

        with tempfile.TemporaryDirectory() as directory, listening(Probe, probe_id=b"p" * 16) as direct:
            with listening(Relay, target=direct) as relay:
                path = Path(directory) / "measurement.json"
                with patch.object(MEASURE.json, "dump", side_effect=interrupt_write):
                    with self.assertRaisesRegex(OSError, "report write failure"):
                        MEASURE.run(options(direct, relay, path))
                self.assertEqual(list(Path(directory).iterdir()), [])

    def test_completed_report_does_not_replace_existing_evidence(self):
        with tempfile.TemporaryDirectory() as directory, listening(Probe, probe_id=b"p" * 16) as direct:
            with listening(Relay, target=direct) as relay:
                path = Path(directory) / "measurement.json"
                path.write_text("existing evidence")
                with self.assertRaises(FileExistsError):
                    MEASURE.run(options(direct, relay, path))
                self.assertEqual(path.read_text(), "existing evidence")
                self.assertEqual(list(Path(directory).iterdir()), [path])

    def test_mismatched_probe_produces_no_report(self):
        with tempfile.TemporaryDirectory() as directory, listening(Probe, probe_id=b"a" * 16) as direct:
            with listening(Probe, probe_id=b"b" * 16) as other:
                path = Path(directory) / "measurement.json"
                with self.assertRaisesRegex(ConnectionError, "same running probe"):
                    MEASURE.run(options(direct, other, path))
                self.assertFalse(path.exists())

    def test_probe_identity_cannot_change_between_connections_on_one_path(self):
        with tempfile.TemporaryDirectory() as directory, listening(Probe, probe_id=b"a" * 16, next_probe_id=b"b" * 16) as direct:
            with listening(Relay, target=direct) as relay:
                path = Path(directory) / "measurement.json"
                with self.assertRaisesRegex(ConnectionError, "same running probe"):
                    MEASURE.run(options(direct, relay, path))
                self.assertFalse(path.exists())

    def test_churn_requires_an_ack_from_the_probe(self):
        with tempfile.TemporaryDirectory() as directory, listening(Probe, probe_id=b"p" * 16, drop_churn_ack=True) as direct:
            with listening(Relay, target=direct) as relay:
                path = Path(directory) / "measurement.json"
                with self.assertRaisesRegex(ConnectionError, "complete response"):
                    MEASURE.run(options(direct, relay, path))
                self.assertFalse(path.exists())

    def test_run_budget_is_shared_and_expired_budget_prevents_a_dial(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "measurement.json"
            args = options(("127.0.0.1", 1), ("127.0.0.1", 2), path)
            with patch.object(MEASURE.time, "monotonic", return_value=20), \
                 patch.object(MEASURE, "measure", side_effect=[({"roundTripMilliseconds": {"median": 0}}, b"p" * 16), TimeoutError()]) as measure:
                with self.assertRaises(TimeoutError):
                    MEASURE.run(args)
            self.assertEqual([call.args[2] for call in measure.call_args_list], [30, 30])
            self.assertFalse(path.exists())
        with patch.object(MEASURE.socket, "create_connection") as dial:
            with self.assertRaisesRegex(TimeoutError, "deadline"):
                MEASURE.connect(("127.0.0.1", 1), time.monotonic() - 1)
            dial.assert_not_called()

    def test_relay_address_must_be_distinct_and_integer_bounds_are_enforced(self):
        mapped = MEASURE.endpoint("[::ffff:127.0.0.1]:9123")
        direct = MEASURE.endpoint("127.0.0.1:9123")
        self.assertEqual(mapped, direct)
        with self.assertRaisesRegex(ValueError, "distinct"):
            MEASURE.run(options(direct, mapped, Path("unused.json")))
        for value in ("0", str(MEASURE.MAX_TRANSFER + 1)):
            with self.subTest(value=value), self.assertRaises(argparse.ArgumentTypeError):
                MEASURE.bounded_integer(1, MEASURE.MAX_TRANSFER)(value)


    def test_measure_rejects_wildcard_and_multicast_targets(self):
        for target in ("0.0.0.0:9123", "[::]:9123", "224.0.0.1:9123", "[ff02::1]:9123"):
            with self.subTest(target=target), self.assertRaisesRegex(argparse.ArgumentTypeError, "concrete unicast"):
                MEASURE.dial_endpoint(target)
        self.assertEqual(MEASURE.dial_endpoint("[::ffff:127.0.0.1]:9123"), ("127.0.0.1", 9123))
        self.assertEqual(MEASURE.endpoint("0.0.0.0:9123"), ("0.0.0.0", 9123))


if __name__ == "__main__":
    unittest.main()
