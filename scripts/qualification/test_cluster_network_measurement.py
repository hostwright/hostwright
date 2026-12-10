#!/usr/bin/env python3
"""Exercise the qualification protocol with disposable loopback sockets."""

import argparse
from contextlib import contextmanager
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import select
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
import uuid
from unittest.mock import patch


SPEC = importlib.util.spec_from_file_location("cluster_network_measurement", Path(__file__).with_name("cluster-network-measurement.py"))
MEASURE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MEASURE)
PROOF_SPEC = importlib.util.spec_from_file_location("cluster_proof_evidence", Path(__file__).with_name("cluster-proof-evidence.py"))
PROOF = importlib.util.module_from_spec(PROOF_SPEC)
PROOF_SPEC.loader.exec_module(PROOF)


class Probe(socketserver.BaseRequestHandler):
    def handle(self):
        self.server.accepted += 1
        deadline = time.monotonic() + 3
        probe_id = self.server.probe_id
        if self.server.next_probe_id is not None and self.server.accepted > 1:
            probe_id = self.server.next_probe_id
        if self.server.drop_churn_ack and self.server.accepted == 4:
            MEASURE.send(self.request, MEASURE.GREETING + probe_id + self.server.node_id, deadline)
            MEASURE.receive(self.request, 5, deadline)
        else:
            try:
                MEASURE.serve_connection(self.request, deadline, probe_id, self.server.node_id)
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
        for key, value in {"accepted": 0, "next_probe_id": None, "drop_churn_ack": False,
                           "node_id": MEASURE.UNSCOPED_NODE, **settings}.items():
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
                           output=output, samples=3, bytes=65_537, connections=2, timeout=3, duration=10,
                           control_node=None, worker_node=[], proof_manifest_sha256=None, network_manifest_sha256=None)


class NetworkMeasurementTests(unittest.TestCase):
    def test_two_addresses_reach_the_same_running_worker_probe(self):
        worker = uuid.uuid4()
        with socket.socket() as reservation:
            reservation.bind(("127.0.0.1", 0))
            port = reservation.getsockname()[1]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "measurement.json"
            exit_path = Path(directory) / "probe-exit.json"
            direct, upstream = ("127.0.0.1", port), ("::1", port)
            with listening(Relay, target=upstream) as relay, subprocess.Popen([
                sys.executable, SPEC.origin, "serve", "--bind", f"127.0.0.1:{port}",
                "--bind", f"[::1]:{port}", "--node", str(worker), "--connections", "10", "--duration", "10",
                "--exit-receipt", str(exit_path),
            ], stderr=subprocess.PIPE) as probe:
                try:
                    args = options(direct, relay, path)
                    args.tier = "T3"
                    args.control_node = uuid.uuid4()
                    args.worker_node = [worker]
                    deadline = time.monotonic() + 3
                    while True:
                        try:
                            MEASURE.run(args)
                            break
                        except ConnectionRefusedError:
                            time.sleep(min(0.02, MEASURE.remaining(deadline)))
                    _, errors = probe.communicate(timeout=3)
                    self.assertEqual(probe.returncode, 0, errors.decode())
                finally:
                    if probe.poll() is None:
                        probe.terminate()
            measurement = json.loads(path.read_text())
            self.assertEqual(measurement["probeNodeUUID"], str(worker))
            report = json.loads(exit_path.read_text())
            teardown = time.time_ns() // 1_000_000
            PROOF.validate_t3_probe_exit(report, measurement, teardown)
            for change in ({"probeInstanceSHA256": "f" * 64}, {"completedConnections": 9}):
                with self.subTest(change=change), self.assertRaisesRegex(PROOF.Rejected, "match the measured instance"):
                    PROOF.validate_t3_probe_exit({**report, **change}, measurement, teardown)
            with self.assertRaisesRegex(PROOF.Rejected, "precede teardown"):
                PROOF.validate_t3_probe_exit(report, measurement, report["finishedAtMilliseconds"] - 2_000)
            for address in (direct, upstream):
                with self.assertRaises(ConnectionRefusedError):
                    socket.create_connection(address, timeout=1)

    def test_dual_binding_refuses_wildcard_duplicate_or_unrelated_addresses(self):
        loopback = ("127.0.0.1", 8094)
        for other in [("0.0.0.0", 8094), loopback, ("8.8.8.8", 8094), ("::1", 8095)]:
            with self.subTest(other=other), self.assertRaisesRegex(ValueError, "distinct private address"):
                MEASURE.serve(SimpleNamespace(bind=[loopback, other]))

    def test_manifest_pins_both_nodes_and_publishes_only_the_worker_probe(self):
        worker = str(uuid.uuid4())
        image = "hostwright-proof-network-probe@sha256:" + "a" * 64
        command = [sys.executable, SPEC.origin, "manifest", "--image", image, "--worker-name", "proof-worker",
                   "--worker-node", worker]
        result = subprocess.run(command, capture_output=True, check=True, timeout=5)
        manifest = json.loads(result.stdout)
        anchor, probe = (manifest["services"][name] for name in ("control-anchor", "probe"))
        self.assertEqual(manifest["imagePolicy"], "require-digest")
        self.assertEqual({row["image"] for row in (anchor, probe)}, {image})
        self.assertEqual(anchor["scheduling"]["requiredAffinity"][0]["values"], ["control"])
        self.assertEqual(probe["scheduling"]["requiredAffinity"][0]["values"], ["proof-worker"])
        self.assertNotIn("ports", anchor)
        self.assertEqual(probe["entrypoint"], ["python3", "-B", MEASURE.PROBE_PATH])
        self.assertEqual(probe["command"], ["serve", "--bind", "0.0.0.0:8094", "--node", worker,
                                            "--duration", "1800", "--connections", "512"])
        self.assertEqual(probe["ports"], [{"target": 8094, "protocol": "tcp"}])

        for option, value in (("--image", "hostwright-proof-network-probe:latest"), ("--worker-name", "control")):
            changed = command.copy()
            changed[changed.index(option) + 1] = value
            with self.subTest(option=option, value=value):
                refused = subprocess.run(changed, capture_output=True, timeout=5)
                self.assertEqual(refused.returncode, 1)
                self.assertEqual(refused.stdout, b"")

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

    def test_cluster_measurement_verifies_for_the_exact_worker_roster(self):
        control = uuid.uuid4()
        worker = uuid.uuid4()
        unrelated = uuid.uuid4()
        with tempfile.TemporaryDirectory() as directory, listening(Probe, probe_id=b"p" * 16, node_id=worker.bytes) as direct:
            with listening(Relay, target=direct) as relay:
                path = Path(directory) / "measurement.json"
                args = options(direct, relay, path)
                args.tier = "T4"
                args.control_node = control
                args.worker_node = [unrelated]
                args.proof_manifest_sha256 = "b" * 64
                args.network_manifest_sha256 = "c" * 64
                with self.assertRaisesRegex(ConnectionError, "outside the declared worker roster"):
                    MEASURE.run(args)
                self.assertFalse(path.exists())
                subprocess.run([
                    sys.executable, SPEC.origin, "measure", "--tier", "T4",
                    "--direct", f"{direct[0]}:{direct[1]}", "--relayed", f"{relay[0]}:{relay[1]}",
                    "--artifact-sha256", args.artifact_sha256, "--proof-manifest-sha256", args.proof_manifest_sha256,
                    "--network-manifest-sha256", args.network_manifest_sha256, "--control-node", str(control),
                    "--worker-node", str(worker), "--samples", "3", "--bytes", "65537",
                    "--connections", "2", "--timeout", "3", "--duration", "10", "--output", str(path),
                ], check=True, timeout=15)
                report = json.loads(path.read_text())
        config = {"tier": "T4", "artifactSHA256": args.artifact_sha256, "proofManifestSHA256": args.proof_manifest_sha256,
                  "networkManifestSHA256": args.network_manifest_sha256,
                  "controlNodeUUID": str(control), "workerNodeUUIDs": [str(worker)]}
        self.assertEqual(report["probeNodeUUID"], str(worker))
        PROOF.validate_measurement(report, config)
        start, finish = report["startedAtMilliseconds"], report["finishedAtMilliseconds"]
        self.assertGreater(start, 0)
        self.assertGreaterEqual(finish, start)
        receipt = {
            "receiptBinding": {"scenarioID": "S14", **config},
            "outcome": "passed",
            "durationMilliseconds": finish - start,
            "checks": {"direct-and-relayed-measurements": PROOF.S14_MEASUREMENT},
            "nodeEvidence": {str(control): {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}},
        }
        files = {"scenario.json": PROOF.encoded(receipt), PROOF.S14_MEASUREMENT: PROOF.encoded(report),
                 "transcript.txt": b"measurement fixture", "screen.mov": b"screen fixture"}
        with self.assertRaisesRegex(PROOF.Rejected, "exact probe deployment and cleanup receipts"):
            PROOF.collect_scenario(
                config, "S14", set(files), lambda member: io.BytesIO(files[member.split("/", 1)[1]]), (),
            )
        with self.assertRaisesRegex(PROOF.Rejected, "measurement capture window is invalid"):
            PROOF.validate_measurement({**report, "finishedAtMilliseconds": start - 1}, config)
        self.assertEqual(report["proofManifestSHA256"], args.proof_manifest_sha256)
        with self.assertRaisesRegex(PROOF.Rejected, "measurement binding mismatch"):
            PROOF.validate_measurement(report, {**config, "proofManifestSHA256": "c" * 64})
        with self.assertRaisesRegex(PROOF.Rejected, "measurement binding mismatch"):
            PROOF.validate_measurement({key: value for key, value in report.items() if key != "proofManifestSHA256"}, config)
        invalid_delta = {**report, "relayed": report["direct"], "relayMedianLatencyDeltaMilliseconds": False}
        with self.assertRaisesRegex(PROOF.Rejected, "latency difference"):
            PROOF.validate_measurement(invalid_delta, config)
        with self.assertRaisesRegex(PROOF.Rejected, "measurement binding mismatch"):
            PROOF.validate_measurement(report, {**config, "workerNodeUUIDs": [str(unrelated)]})
        with self.assertRaisesRegex(PROOF.Rejected, "measurement binding mismatch"):
            PROOF.validate_measurement({**report, "probeNodeUUID": str(control)}, config)

    def test_physical_proof_measurement_requires_manifest_before_dialing(self):
        args = options(("127.0.0.1", 1), ("127.0.0.1", 2), Path("unused.json"))
        args.tier = "T4"
        args.control_node = uuid.uuid4()
        args.worker_node = [uuid.uuid4()]
        with patch.object(MEASURE, "measure") as measure:
            with self.assertRaisesRegex(ValueError, "requires an approved proof manifest"):
                MEASURE.run(args)
            args.proof_manifest_sha256 = "B" * 64
            with self.assertRaisesRegex(ValueError, "lowercase proof manifest"):
                MEASURE.run(args)
            args.proof_manifest_sha256 = "b" * 64
            with self.assertRaisesRegex(ValueError, "requires an approved S14 probe manifest"):
                MEASURE.run(args)
            args.network_manifest_sha256 = args.proof_manifest_sha256
            with self.assertRaisesRegex(ValueError, "distinct lowercase S14"):
                MEASURE.run(args)
            measure.assert_not_called()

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
