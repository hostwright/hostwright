#!/usr/bin/env python3
"""Exercise cluster proof validation without producing qualification evidence."""
import base64
import copy
import hashlib
import http.client
from http.server import BaseHTTPRequestHandler, HTTPServer
import importlib.util
import io
import json
import os
from pathlib import Path
import socket
import sqlite3
import stat
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from urllib.parse import parse_qs, urlsplit
import uuid
import zipfile
from unittest.mock import patch


SPEC = importlib.util.spec_from_file_location("cluster_proof_evidence", Path(__file__).with_name("cluster-proof-evidence.py"))
PROOF = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PROOF)
WORKLOAD_SPEC = importlib.util.spec_from_file_location("cluster_proof_workload", Path(__file__).with_name("cluster-proof-workload.py"))
WORKLOAD = importlib.util.module_from_spec(WORKLOAD_SPEC)
WORKLOAD_SPEC.loader.exec_module(WORKLOAD)

CONTROL = "01234567-abcd-1234-abcd-0123456789ab"
WORKER = "01234567-abcd-1234-abcd-0123456789cd"
VERSION = "0.0.3-dev.1"
CONFIG = {
    "mode": "rehearsal",
    "tier": "T3",
    "artifactSHA256": "a" * 64,
    "controlNodeUUID": CONTROL,
    "workerNodeUUIDs": [WORKER],
    "verifiedRelease": {
        "sourceCommit": "b" * 40, "packageVersion": VERSION, "releaseTag": f"v{VERSION}",
        "signerTeamIdentifier": "ABCDEFGHIJ", "artifactKind": "archive", "controlCLISHA256": "9" * 64, "daemonSHA256": "8" * 64,
        "networkHelperSHA256": "7" * 64,
    },
}


def fixture_receipt(scenario, outcome, checks, node_evidence, config=CONFIG):
    return {
        "receiptBinding": {"scenarioID": scenario, **config},
        "outcome": outcome, "durationMilliseconds": 1,
        "checks": checks, "nodeEvidence": node_evidence,
    }


def roster():
    return {"kind": "node.list", "nodes": [
        {
            "nodeUUID": node_id.upper(), "role": role, "condition": "Ready",
            "productVersion": VERSION, "requiresReauthorization": False, "capacityStatus": "current",
            "address": "example.invalid:1234",
        }
        for node_id, role in ((WORKER, "worker"), (CONTROL, "control"))
    ]}


def plain_up_preview():
    # Matches DaemonClusterPlainUp.PreviewOutput at 8b5f2014 and its nested Codable types.
    return {
        "operationUUID": "9162DE6B-63A2-12D8-A986-542DADB5DD57",
        "clusterPlanSHA256": "e" * 64,
        "placement": {
            "projectUUID": "89A1A67C-5DF0-48E1-A0D1-7C0C81055842",
            "replicas": [{"serviceName": "web", "replicaIndex": 0, "nodeUUID": WORKER.upper(), "epoch": 1}],
        },
        "nodePlans": [{"nodeUUID": WORKER.upper(), "assignmentGeneration": 1, "nodePlanSHA256": "c" * 64}],
    }


class ReadinessTests(unittest.TestCase):
    def test_status_projection_uses_exact_roster_and_omits_addresses(self):
        report = PROOF.readiness_report(roster(), VERSION, CONFIG)
        self.assertEqual(report["nodes"], [
            {"nodeUUID": node, "role": role, "condition": "Ready", "productVersion": VERSION}
            for node, role in ((CONTROL, "control"), (WORKER, "worker"))
        ])
        self.assertNotIn(b"example.invalid", PROOF.encoded(report))
        PROOF.validate_readiness(report, CONFIG)

    def test_refuses_unready_or_unauthorized_worker_and_release_mismatch(self):
        changes = [
            {"condition": "Unknown"},
            {"productVersion": "0.0.2"},
            {"capacityStatus": "stale"},
            {"requiresReauthorization": True},
            {"revokedAtMilliseconds": 100},
            {"role": "control"},
            {"nodeUUID": CONTROL},
        ]
        for change in changes:
            with self.subTest(change=change), self.assertRaises(PROOF.Rejected):
                status = roster()
                status["nodes"][0].update(change)
                PROOF.readiness_report(status, VERSION, CONFIG)
        with self.assertRaisesRegex(PROOF.Rejected, "complete cluster roster"):
            PROOF.readiness_report({**roster(), "nextName": "worker"}, VERSION, CONFIG)
        with self.assertRaisesRegex(PROOF.Rejected, "control CLI differs"):
            PROOF.readiness_report(roster(), "0.0.2", CONFIG)

    def test_observation_must_bind_to_the_same_artifact_and_tier(self):
        report = PROOF.readiness_report(roster(), VERSION, CONFIG)
        for field, different in (("tier", "T4"), ("sourceCommit", "c" * 40), ("artifactSHA256", "d" * 64)):
            with self.subTest(field=field), self.assertRaisesRegex(PROOF.Rejected, "not bound"):
                PROOF.validate_readiness({**report, field: different}, CONFIG)

    def test_passed_s1_requires_machine_observation_and_separate_install_evidence(self):
        checks = {"nodes-ready": PROOF.S1_READINESS, "same-release": PROOF.S1_READINESS, "clean-installs": PROOF.S1_INSTALLATIONS}
        node_evidence = {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}
        members = {}
        for scenario in PROOF.CHECKS.keys() - {"S15"}:
            members[f"{scenario}/transcript.txt"] = b"operator-controlled observation fixture"
            members[f"{scenario}/scenario.json"] = PROOF.encoded(fixture_receipt(
                scenario, "failed", dict.fromkeys(PROOF.CHECKS[scenario], "transcript.txt"), {CONTROL: node_evidence}
            ))
        receipt = fixture_receipt("S1", "passed", checks, {CONTROL: node_evidence, WORKER: node_evidence})
        members["S1/scenario.json"] = PROOF.encoded(receipt)
        members["S1/screen.mov"] = b"retained recording fixture"
        members[f"S1/{PROOF.S1_READINESS}"] = PROOF.encoded(PROOF.readiness_report(roster(), VERSION, CONFIG))
        installation = {**PROOF.installation_binding(CONFIG), "nodes": [
            {"nodeUUID": node, "installationIdentitySHA256": identity, "beforeSHA256": "5" * 64, "afterSHA256": "6" * 64,
             "installedAtMilliseconds": 1_801_000_000_000}
            for node, identity in ((CONTROL, "1" * 64), (WORKER, "2" * 64))
        ]}
        members[f"S1/{PROOF.S1_INSTALLATIONS}"] = PROOF.encoded(installation)

        def index():
            files = {}
            for member in members:
                scenario, name = member.split("/")
                files.setdefault(scenario, set()).add(name)
            return PROOF.collect(CONFIG, files, lambda member: io.BytesIO(members[member]), ())

        self.assertEqual(index()["scenarios"]["S1"], "passed")
        self.assertEqual(index()["members"][f"S1/{PROOF.S1_INSTALLATIONS}"]["installationIdentities"], ["1" * 64, "2" * 64])
        for check, attachment in (("nodes-ready", "transcript.txt"), ("clean-installs", PROOF.S1_READINESS)):
            changed = copy.deepcopy(receipt)
            changed["checks"][check] = attachment
            members["S1/scenario.json"] = PROOF.encoded(changed)
            with self.subTest(check=check), self.assertRaises(PROOF.Rejected):
                index()

    def test_clean_install_projection_requires_first_generation_and_omits_private_paths(self):
        binding = PROOF.installation_binding(CONFIG)
        before = {"schemaVersion": 1, "kind": "distributionLifecycleInspection", "readiness": "not-installed"}
        after = {**before, "readiness": "ready", "payloadVerified": True, "status": {
            "schemaVersion": 1, "kind": "distributionInstallationStatus", "generation": 1,
            "updatedAt": "2026-12-08T15:00:00Z", "prefix": "/private/local/prefix", "stateDatabasePath": "/private/local/state",
            "installedManifest": {"sourceCommit": binding["sourceCommit"], "packageVersion": VERSION,
                                  "artifactID": f"hostwright-{VERSION}-macos-arm64-{binding['sourceCommit'][:12]}",
                                  "files": [{"path": "bin/hostwright", "sha256": binding["controlCLISHA256"]},
                                            {"path": "bin/hostwrightd", "sha256": binding["daemonSHA256"]},
                                            {"path": "bin/hostwright-network-helper", "sha256": binding["networkHelperSHA256"]}]},
        }}
        with tempfile.TemporaryDirectory() as tmp:
            capture = Path(tmp)
            for index, node in enumerate((CONTROL, WORKER), 1):
                (capture / f"{node}.before.json").write_bytes(PROOF.encoded(before))
                status = {**after["status"], "installationID": str(uuid.UUID(int=index))}
                (capture / f"{node}.after.json").write_bytes(PROOF.encoded({**after, "status": status}))
            report = PROOF.observe_s1_installations(capture, CONFIG)
            self.assertEqual({row["nodeUUID"] for row in report["nodes"]}, {CONTROL, WORKER})
            self.assertNotIn(b"/private/", PROOF.encoded(report))
            self.assertNotIn(str(uuid.UUID(int=1)).encode(), PROOF.encoded(report))
            self.assertEqual(report["daemonSHA256"], binding["daemonSHA256"])
            self.assertEqual({row["installedAtMilliseconds"] for row in report["nodes"]}, {1_796_742_000_000})
            worker_status = capture / f"{WORKER}.after.json"
            verified = worker_status.read_bytes()
            self.assertEqual(report["networkHelperSHA256"], binding["networkHelperSHA256"])
            for executable in ("hostwrightd", "hostwright-network-helper"):
                different = PROOF.decode(verified)
                files = different["status"]["installedManifest"]["files"]
                next(file for file in files if file["path"] == f"bin/{executable}")["sha256"] = "a" * 64
                worker_status.write_bytes(PROOF.encoded(different))
                with self.subTest(executable=executable), self.assertRaisesRegex(PROOF.Rejected, f"installed bin/{executable} differs"):
                    PROOF.observe_s1_installations(capture, CONFIG)
            worker_status.write_bytes(PROOF.encoded({**PROOF.decode(verified), "payloadVerified": False}))
            with self.assertRaisesRegex(PROOF.Rejected, "verified payload bytes"):
                PROOF.observe_s1_installations(capture, CONFIG)
            worker_status.write_bytes(verified)
            invalid_date = PROOF.decode(verified)
            invalid_date["status"]["updatedAt"] = "2026-02-30T15:00:00Z"
            worker_status.write_bytes(PROOF.encoded(invalid_date))
            with self.assertRaisesRegex(PROOF.Rejected, "invalid UTC timestamp"):
                PROOF.observe_s1_installations(capture, CONFIG)
            worker_status.write_bytes(verified)
            package = {**CONFIG, "verifiedRelease": {
                **CONFIG["verifiedRelease"], "artifactKind": "package", "packageReceiptVersion": "0.0.3.1",
            }}
            for node in (CONTROL, WORKER):
                snapshot = capture / f"{node}.after.json"
                document = PROOF.decode(snapshot.read_bytes())
                document["status"].update(installationSource="package", packageIdentifier="dev.hostwright.cli",
                                          packageVersion="0.0.3.1", mostRecentPackageReceiptVersion="0.0.3.1")
                snapshot.write_bytes(PROOF.encoded(document))
            self.assertEqual(PROOF.observe_s1_installations(capture, package)["packageReceiptVersion"], "0.0.3.1")
            wrong_receipt = copy.deepcopy(document)
            wrong_receipt["status"]["packageVersion"] = VERSION
            snapshot.write_bytes(PROOF.encoded(wrong_receipt))
            with self.assertRaisesRegex(PROOF.Rejected, "package receipt differs"):
                PROOF.observe_s1_installations(capture, package)
            for index, node in enumerate((CONTROL, WORKER), 1):
                current = {**after["status"], "installationID": str(uuid.UUID(int=index))}
                (capture / f"{node}.after.json").write_bytes(PROOF.encoded({**after, "status": current}))
            for field, value, message in (("generation", 2, "first generation"),
                                          ("installationID", str(uuid.UUID(int=1)), "distinct installation identities")):
                changed = {**status, field: value}
                (capture / f"{WORKER}.after.json").write_bytes(PROOF.encoded({**after, "status": changed}))
                with self.subTest(field=field), self.assertRaisesRegex(PROOF.Rejected, message):
                    PROOF.observe_s1_installations(capture, CONFIG)
            (capture / f"{WORKER}.after.json").write_bytes(PROOF.encoded({**after, "status": status}))
            (capture / f"{WORKER}.before.json").write_bytes(PROOF.encoded(after))
            with self.assertRaisesRegex(PROOF.Rejected, "pre-install status"):
                PROOF.observe_s1_installations(capture, CONFIG)


class DeploymentEvidenceTests(unittest.TestCase):
    def test_placement_accepts_metadata_only_for_nodes_in_the_confirmed_plan(self):
        preview = plain_up_preview()
        metadata = {"nodeUUID": WORKER.upper(), "labels": {"hostwright.io/node": "worker"}, "taints": []}
        preview["placement"]["nodeMetadata"] = [metadata]
        report = PROOF.placement_dry_run(preview, CONFIG)
        self.assertEqual([node["nodeUUID"] for node in report["nodePlans"]], [WORKER])
        preview["placement"]["nodeMetadata"] = [{**metadata, "nodeUUID": CONTROL.upper()}]
        with self.assertRaisesRegex(PROOF.Rejected, "placement metadata names different nodes"):
            PROOF.placement_dry_run(preview, CONFIG)

    def test_s2_requires_the_exact_four_service_deployment_on_both_hosts(self):
        plan = plain_up_preview()
        plan["placement"]["replicas"] = [
            {"serviceName": service, "replicaIndex": index, "epoch": 1, "nodeUUID": node.upper()}
            for service, index, node in (("api", 0, CONTROL), ("db", 0, CONTROL), ("queue", 0, WORKER),
                                         ("web", 0, CONTROL), ("web", 1, WORKER))
        ]
        plan["nodePlans"].append({"nodeUUID": CONTROL.upper(), "assignmentGeneration": 1, "nodePlanSHA256": "d" * 64})
        projected = PROOF.placement_dry_run(plan, CONFIG)
        identity = {key: projected[key] for key in ("projectUUID", "operationUUID", "clusterPlanSHA256")}
        common = {"schemaVersion": 1, "kind": "hostwright-cluster-deployment", "receiptBinding": CONFIG, **identity}
        preview = {**common, "disposition": "preview", "nodePlans": projected["nodePlans"], "replicas": projected["replicas"]}
        completed = {**common, "disposition": "completed",
                     "nodes": [{"nodeUUID": node, "status": "executed"} for node in sorted((CONTROL, WORKER))]}
        status = []
        explanations = {}
        for replica in projected["replicas"]:
            service, index, node, epoch = (replica[key] for key in ("service", "replicaIndex", "nodeUUID", "epoch"))
            placement_id = PROOF.s2_placement_id(identity["projectUUID"], service, index, node, epoch)
            status.append({"service": service, "index": index, "nodeUUID": node.upper(), "placementID": placement_id.upper(),
                           "assignmentGeneration": 1, "assignmentOutcome": "executed", "observationStatus": "observed",
                           "observation": {"lifecycle": "running", "resourceUUID": placement_id.upper(), "observedAtMilliseconds": 10_200,
                                           "health": {"availability": "unsupported"},
                                           "readiness": "running-without-health-checks"}})
            page = explanations.setdefault(service, {"kind": "placement.explain", "service": service,
                                                     "decisionID": CONTROL.upper(), "inputDigest": "e" * 64, "replicas": []})
            page["replicas"].append({"index": index, "decision": {
                "outcome": "placed", "chosenNodeID": node.upper(), "scoreComponents": {"binPackBasisPoints": 1},
                "feasibleAlternatives": [], "filterFailures": [],
            }})
        status_header = {"kind": "status.cluster.project", "projectUUID": identity["projectUUID"].upper(),
                         "operationUUID": identity["operationUUID"].upper(), "operationKind": "up"}
        pages = [{**status_header, "replicas": status[:4], "nextReplicaOffset": 4},
                 {**status_header, "replicas": status[4:]}]
        preview["explanations"] = explanations
        observation = {**PROOF.s2_observation_binding(projected, CONFIG), "statusPages": pages,
                       "startedAtMilliseconds": 10_000, "finishedAtMilliseconds": 11_000}
        node_evidence = {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}
        checks = {"confirmed-plan": PROOF.S2_DEPLOYMENT, "all-replicas-ready": PROOF.S2_OBSERVATION,
                  "placement-explanations": PROOF.S2_DEPLOYMENT_PREVIEW}
        receipt = fixture_receipt("S2", "passed", checks, {CONTROL: node_evidence, WORKER: node_evidence})
        members = {"scenario.json": PROOF.encoded(receipt), "transcript.txt": b"fixture transcript",
                   "screen.mov": b"fixture recording", PROOF.S2_OBSERVATION: PROOF.encoded(observation),
                   PROOF.S2_DEPLOYMENT_PREVIEW: PROOF.encoded(preview), PROOF.S2_DEPLOYMENT: PROOF.encoded(completed)}

        def collect(files):
            return PROOF.collect_scenario(CONFIG, "S2", set(files), lambda member: io.BytesIO(files[member.split("/")[1]]), ())

        outcome, index = collect(members)
        self.assertEqual(outcome, "passed")
        self.assertEqual(index[f"S2/{PROOF.S2_OBSERVATION}"]["captureWindow"],
                         {"startedAtMilliseconds": 10_000, "finishedAtMilliseconds": 11_000})
        down = {**common, "kind": "hostwright-cluster-teardown", "operationUUID": str(uuid.UUID(int=501)),
                "clusterPlanSHA256": "e" * 64, "disposition": "completed", "nodes": completed["nodes"]}
        removal = {**common, "kind": "hostwright-cluster-removal", "operationUUID": str(uuid.UUID(int=502)),
                   "clusterPlanSHA256": "f" * 64, "downOperationUUID": down["operationUUID"],
                   "downPlanSHA256": down["clusterPlanSHA256"], "disposition": "completed",
                   "nodePlans": projected["nodePlans"], "completedNodes": sorted((CONTROL, WORKER))}
        finalization = {**members, PROOF.S2_TEARDOWN: PROOF.encoded(down), PROOF.S2_REMOVAL: PROOF.encoded(removal)}
        self.assertEqual(collect(finalization)[0], "passed")
        with self.assertRaisesRegex(PROOF.Rejected, "Down nodes differ from the original proof deployment"):
            collect({**finalization, PROOF.S2_TEARDOWN: PROOF.encoded({**down, "nodes": [completed["nodes"][0]]})})
        with self.assertRaisesRegex(PROOF.Rejected, "live S2 proof requires completed Down and removal receipts"):
            PROOF.validate_deployment(receipt, {}, {**CONFIG, "mode": "live", "tier": "T4"})
        with self.assertRaisesRegex(PROOF.Rejected, "missing nodes"):
            collect({**finalization, PROOF.S2_REMOVAL: PROOF.encoded({**removal, "completedNodes": [WORKER]})})
        with self.assertRaisesRegex(PROOF.Rejected, "verified Down receipt"):
            collect({key: value for key, value in finalization.items() if key != PROOF.S2_TEARDOWN})

        s3_checks = dict.fromkeys(PROOF.CHECKS["S3"], "transcript.txt")
        s3_receipt = fixture_receipt("S3", "passed", s3_checks, {CONTROL: node_evidence, WORKER: node_evidence})

        def collect_s3(evidence):
            return PROOF.collect_scenario(CONFIG, "S3", set(evidence),
                                          lambda member: io.BytesIO(evidence[member.split("/")[1]]), ())[0]

        with self.assertRaisesRegex(PROOF.Rejected, "S3 requires the server-first probe"):
            collect_s3({**members, "scenario.json": PROOF.encoded(s3_receipt)})

        s3_checks["server-first"] = "server-first.json"
        s3_checks["port-conflict-refused"] = "port-conflict.json"
        probe = {"target": "db", "port": 8080, "peerAddress": "192.168.64.1", "nonce": "1" * 64,
                 "greetingBeforeWrite": True, "startedAtMilliseconds": 12_000, "finishedAtMilliseconds": 12_005}
        s3_members = {**members, "scenario.json": PROOF.encoded(s3_receipt), "server-first.json": PROOF.encoded(probe)}
        conflict = {"schemaVersion": 1, "kind": "hostwright-cluster-gateway-port-refusal", "receiptBinding": CONFIG,
                    **identity, "manifestSHA256": "3" * 64, "diagnostic": {
                        "kind": "error", "code": "HW-DAEMON-103", "exitCode": 72,
                        "message": f"Gateway TCP port 8080 on node {WORKER} is shared by 'api' and 'db'."}}
        with self.assertRaisesRegex(PROOF.Rejected, "S3 requires the gateway port refusal"):
            no_refusal = {**s3_receipt, "checks": {**s3_checks, "port-conflict-refused": "transcript.txt"}}
            collect_s3({**s3_members, "scenario.json": PROOF.encoded(no_refusal)})
        s3_members["port-conflict.json"] = PROOF.encoded(conflict)
        with self.assertRaisesRegex(PROOF.Rejected, "by-name HTTP probes in both directions"):
            collect_s3(s3_members)
        s3_checks["service-dns"] = PROOF.S3_WORKER_TO_API
        s3_members["scenario.json"] = PROOF.encoded(s3_receipt)
        http_probe = {key: value for key, value in probe.items() if key != "greetingBeforeWrite"}
        worker_to_api = {**http_probe, "target": "api", "port": 8081, "nonce": "2" * 64, "status": 200}
        control_to_queue = {**http_probe, "target": "queue", "port": 8083, "nonce": "3" * 64, "status": 200}
        s3_members[PROOF.S3_WORKER_TO_API] = PROOF.encoded(worker_to_api)
        with self.assertRaisesRegex(PROOF.Rejected, "by-name HTTP probes in both directions"):
            collect_s3(s3_members)
        s3_members[PROOF.S3_CONTROL_TO_QUEUE] = PROOF.encoded(control_to_queue)
        with self.assertRaisesRegex(PROOF.Rejected, "separate NAT evidence"):
            collect_s3(s3_members)
        s3_checks["worker-service-through-nat"] = PROOF.S3_NAT_RECEIPTS["after-probes"]
        s3_members["scenario.json"] = PROOF.encoded(s3_receipt)
        nat = {stage: {**PROOF.s3_nat_binding(projected, CONFIG), "stage": stage, "sourceWorkerUUID": WORKER,
                       "controlAddress": "10.2.0.5", "port": 9000, "outcome": outcome,
                       "startedAtMilliseconds": start, "finishedAtMilliseconds": start + 5}
               for stage, outcome, start in (("baseline", "connected", 11_010), ("before-probes", "blocked", 11_020),
                                             ("after-probes", "blocked", 12_010))}
        for stage, report in nat.items():
            s3_members[PROOF.S3_NAT_RECEIPTS[stage]] = PROOF.encoded(report)
        _, reviewed_s3 = PROOF.collect_scenario(CONFIG, "S3", set(s3_members),
                                               lambda member: io.BytesIO(s3_members[member.split("/")[1]]), ())
        self.assertEqual(reviewed_s3[f"S3/{PROOF.S3_SERVER_FIRST}"]["captureWindow"],
                         {"startedAtMilliseconds": 11_010, "finishedAtMilliseconds": 12_015})

        heads = {CONTROL: "b" * 64, WORKER: "c" * 64}
        audited_receipt = {**s3_receipt, "nodeEvidence": {
            node: {**node_evidence, "auditHeadSHA256": head} for node, head in heads.items()
        }}
        queue_plan = next(row["nodePlanSHA256"] for row in projected["nodePlans"] if row["nodeUUID"] == WORKER)

        def opens(scope, sender, receiver, index, beginning, plan=None):
            return [{"record": {
                "action": "operation", "subjectID": sender, "target": f"cluster.node.{receiver}",
                "reasonCode": f"cluster.{scope}.service-open.{phase}", "outcome": phase,
                "requestID": str(uuid.UUID(int=300 + index)), "operationRef": projected["operationUUID"],
                "planRef": f"sha256:{plan}" if plan else None, "payloadDigest": f"sha256:{index:064x}",
                "timestamp": (12_001 + step) / 1_000 - 978_307_200,
            }} for step, phase in enumerate((beginning, "opened"))]

        def audit(node, records):
            head = {"segmentDigest": f"sha256:{heads[node]}"}
            return PROOF.encoded({"schemaVersion": 1, "verification": {
                "health": "healthy", "databaseHead": head, "externalHead": head, "recordCount": len(records),
            }, "records": records})

        def audited_s3(relay_indices=(1, 2), plan=queue_plan):
            accepted = [record for index in relay_indices for record in opens("relay", WORKER, CONTROL, index, "accepted")]
            issued = [record for index in relay_indices for record in opens("relay", WORKER, CONTROL, index, "issued")]
            return {**s3_members, "scenario.json": PROOF.encoded(audited_receipt),
                    PROOF.S3_CONTROL_AUDIT: audit(CONTROL, accepted + opens("link", CONTROL, WORKER, 3, "issued", plan)),
                    PROOF.S3_WEB_AUDIT: audit(WORKER, issued + opens("link", CONTROL, WORKER, 3, "accepted", plan))}

        with patch.object(PROOF, "verify_signed_audit") as verify_audit:
            self.assertEqual(collect_s3(audited_s3()), "passed")
            self.assertEqual(verify_audit.call_count, 2)
            with self.assertRaisesRegex(PROOF.Rejected, "requires signed control and worker audit exports"):
                incomplete = audited_s3()
                del incomplete[PROOF.S3_WEB_AUDIT]
                collect_s3(incomplete)
            for evidence in (audited_s3(relay_indices=(1,)), audited_s3(plan="e" * 64)):
                with self.assertRaisesRegex(PROOF.Rejected, "distinct matching signed service opens"):
                    collect_s3(evidence)

        for change, reason in (({"startedAtMilliseconds": 12_004}, "bracket"),
                               ({"controlAddress": "192.168.64.2"}, "same direct control endpoint"),
                               ({"sourceWorkerUUID": CONTROL}, "deployed web worker"),
                               ({"outcome": "connected"}, "direct outcome")):
            with self.subTest(nat=change), self.assertRaisesRegex(PROOF.Rejected, reason):
                collect_s3({**s3_members, PROOF.S3_NAT_RECEIPTS["after-probes"]: PROOF.encoded({**nat["after-probes"], **change})})
        for change, reason in (({"target": "api"}, "verify the queue service by name"),
                               ({"status": 201}, "verify the queue service by name"),
                               ({"nonce": worker_to_api["nonce"]}, "fresh nonce")):
            with self.subTest(change=change), self.assertRaisesRegex(PROOF.Rejected, reason):
                collect_s3({**s3_members, PROOF.S3_CONTROL_TO_QUEUE: PROOF.encoded({**control_to_queue, **change})})
        for address in ("10.2.0.5", "::ffff:10.2.0.5", "::ffff:10.2.0.5%en0"):
            with self.subTest(direct=address), self.assertRaisesRegex(PROOF.Rejected, "must use the project gateway"):
                collect_s3({**s3_members, PROOF.S3_WORKER_TO_API: PROOF.encoded({**worker_to_api, "peerAddress": address})})
        for change in ({"peerAddress": "192.168.64.2"}, {"peerAddress": "fd00::1"}, {"port": probe["port"]}):
            with self.subTest(route=change), self.assertRaisesRegex(PROOF.Rejected, "same IPv4 project gateway on distinct ports"):
                collect_s3({**s3_members, PROOF.S3_WORKER_TO_API: PROOF.encoded({**worker_to_api, **change})})
        # The control node has its own gateway. Only the two worker probes share a listener address.
        collect_s3({**s3_members,
                    PROOF.S3_WORKER_TO_API: PROOF.encoded({**worker_to_api, "peerAddress": "::ffff:192.168.64.1"}),
                    PROOF.S3_CONTROL_TO_QUEUE: PROOF.encoded({**control_to_queue, "peerAddress": "192.168.68.1"})})
        with tempfile.TemporaryDirectory() as directory:
            capture = Path(directory)
            (capture / "S2").mkdir()
            for name in (PROOF.S2_DEPLOYMENT, PROOF.S2_DEPLOYMENT_PREVIEW):
                (capture / "S2" / name).write_bytes(members[name])
            with socket.socket() as local:
                local.bind(("127.0.0.1", 0))
                endpoint = local.getsockname()
                with patch.object(PROOF, "s3_nat_endpoint", return_value=endpoint):
                    blocked = PROOF.observe_s3_nat(capture, CONFIG, WORKER, "192.168.64.1", 9000, "before-probes")
                    self.assertEqual(blocked["outcome"], "blocked")
                    local.listen()
                    direct = PROOF.observe_s3_nat(capture, CONFIG, WORKER, "192.168.64.1", 9000, "baseline")
                    self.assertEqual(direct["outcome"], "connected")
                    with self.assertRaisesRegex(PROOF.Rejected, "expected outcome"):
                        PROOF.observe_s3_nat(capture, CONFIG, WORKER, "192.168.64.1", 9000, "after-probes")
            with self.assertRaisesRegex(PROOF.Rejected, "private IPv4 address"):
                PROOF.observe_s3_nat(capture, CONFIG, WORKER, "127.0.0.1", 9000, "baseline")
            manifest = capture / "conflict.yaml"
            manifest.write_bytes(b"project: s3-fixture\n")
            manifest_digest = hashlib.sha256(manifest.read_bytes()).hexdigest()
            cli = capture / "fixture-cli"
            cli.write_text(
                "#!/usr/bin/env python3\nimport sys\n"
                f"if sys.argv[1:] == ['--version']:\n    print({VERSION!r})\n    sys.exit(0)\n"
                f"assert sys.argv[1:] == {['up', str(manifest.resolve()), '--cluster', '--dry-run', '--json', '--manifest-sha256', manifest_digest]!r}\n"
                "print('not diagnostic output')\n"
                f"sys.stderr.buffer.write({PROOF.encoded(conflict['diagnostic'])!r})\nsys.exit(72)\n"
            )
            cli.chmod(0o700)
            self.assertEqual(PROOF.observe_s3_conflict(str(cli), manifest, manifest_digest, capture, CONFIG),
                             {**conflict, "manifestSHA256": manifest_digest})
            with self.assertRaisesRegex(PROOF.Rejected, "does not match the expected digest"):
                PROOF.observe_s3_conflict(str(capture / "must-not-run"), manifest, "f" * 64, capture, CONFIG)
        for changed_message in (
            conflict["diagnostic"]["message"].replace(WORKER, CONTROL),
            conflict["diagnostic"]["message"].replace("8080", "8081"),
            conflict["diagnostic"]["message"].replace("'db'", "'queue'"),
        ):
            wrong = {**conflict, "diagnostic": {**conflict["diagnostic"], "message": changed_message}}
            with self.subTest(refusal=changed_message), self.assertRaisesRegex(PROOF.Rejected, "S3 gateway port refusal"):
                collect_s3({**s3_members, "port-conflict.json": PROOF.encoded(wrong)})
        wrong_exit = {**conflict, "diagnostic": {**conflict["diagnostic"], "exitCode": 0}}
        with self.assertRaisesRegex(PROOF.Rejected, "partial-failure daemon diagnostic"):
            collect_s3({**s3_members, "port-conflict.json": PROOF.encoded(wrong_exit)})
        self.assertEqual(collect_s3(s3_members), "passed")
        for key, replacement in (("target", "127.0.0.1"), ("greetingBeforeWrite", False),
                                 ("nonce", "1"), ("peerAddress", "::ffff:127.0.0.1"),
                                 ("finishedAtMilliseconds", 140_000)):
            with self.subTest(probe=key), self.assertRaisesRegex(PROOF.Rejected, "S3"):
                collect_s3({**s3_members, "server-first.json": PROOF.encoded({**probe, key: replacement})})
        stale_deployment = {**completed, "operationUUID": WORKER}
        with self.assertRaisesRegex(PROOF.Rejected, "completion must match"):
            collect_s3({**s3_members, PROOF.S2_DEPLOYMENT: PROOF.encoded(stale_deployment)})
        without_worker = {**s3_receipt, "nodeEvidence": {CONTROL: node_evidence}}
        with self.assertRaisesRegex(PROOF.Rejected, "workers running web and queue"):
            collect_s3({**s3_members, "scenario.json": PROOF.encoded(without_worker)})
        same_attachment = {**s3_receipt, "checks": {**s3_checks, "worker-service-through-nat": PROOF.S3_WORKER_TO_API}}
        with self.assertRaisesRegex(PROOF.Rejected, "separate NAT evidence"):
            collect_s3({**s3_members, "scenario.json": PROOF.encoded(same_attachment)})

        without_preview = {key: value for key, value in members.items() if key != PROOF.S2_DEPLOYMENT_PREVIEW}
        with self.assertRaisesRegex(PROOF.Rejected, "evidence attachment"):
            collect(without_preview)
        for key, value in (("assignmentGeneration", 2), ("placementID", WORKER),
                           ("observation", None), ("nodeUUID", WORKER)):
            changed = copy.deepcopy(observation)
            changed["statusPages"][0]["replicas"][0][key] = value
            reason = "running observation with readiness evidence" if key == "observation" else "exact assignment"
            with self.subTest(key=key), self.assertRaisesRegex(PROOF.Rejected, reason):
                collect({**members, PROOF.S2_OBSERVATION: PROOF.encoded(changed)})
        for readiness, health in ((None, {"availability": "unsupported"}),
                                  ("native-health", {"availability": "unsupported"}),
                                  ("running-without-health-checks", {"availability": "available", "state": "unhealthy"})):
            changed = copy.deepcopy(observation)
            sample = changed["statusPages"][0]["replicas"][0]["observation"]
            sample.update(readiness=readiness, health=health)
            with self.subTest(readiness=readiness, health=health), self.assertRaisesRegex(PROOF.Rejected, "readiness evidence"):
                collect({**members, PROOF.S2_OBSERVATION: PROOF.encoded(changed)})
        for timestamp in (8_999, 12_001):
            changed = copy.deepcopy(observation)
            changed["statusPages"][0]["replicas"][0]["observation"]["observedAtMilliseconds"] = timestamp
            with self.subTest(timestamp=timestamp), self.assertRaisesRegex(PROOF.Rejected, "outside the status capture window"):
                collect({**members, PROOF.S2_OBSERVATION: PROOF.encoded(changed)})
        for key, value in (("operationUUID", WORKER), ("operationKind", "down")):
            changed = copy.deepcopy(observation)
            changed["statusPages"][1][key] = value
            with self.subTest(key=key), self.assertRaisesRegex(PROOF.Rejected, "status page does not identify"):
                collect({**members, PROOF.S2_OBSERVATION: PROOF.encoded(changed)})
        changed = copy.deepcopy(observation)
        changed["statusPages"] = [{**status_header, "replicas": status[:4]}]
        with self.assertRaisesRegex(PROOF.Rejected, "readiness is incomplete"):
            collect({**members, PROOF.S2_OBSERVATION: PROOF.encoded(changed)})
        changed = copy.deepcopy(preview)
        changed["explanations"]["web"]["replicas"][1]["decision"]["chosenNodeID"] = CONTROL.upper()
        with self.assertRaisesRegex(PROOF.Rejected, "explanation disagrees"):
            collect({**members, PROOF.S2_DEPLOYMENT_PREVIEW: PROOF.encoded(changed)})

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            scenario = root / "S2"
            scenario.mkdir()
            for filename in (PROOF.S2_DEPLOYMENT_PREVIEW, PROOF.S2_DEPLOYMENT):
                (scenario / filename).write_bytes(members[filename])
            manifest = root / "hostwright.yaml"
            manifest.write_text("version: 3\nproject: proof-fixture\n")
            with (patch.object(PROOF, "command_output", side_effect=[
                    VERSION.encode(), *(PROOF.encoded(explanations[service]) for service in sorted(explanations))
                  ]) as advisory, patch.object(PROOF, "command_result", return_value=(0, PROOF.encoded(plan))) as dry_run,
                  patch.object(PROOF, "verified_control_cli")):
                captured = PROOF.workload_operation("hostwright", manifest, CONFIG, identity["projectUUID"],
                                                   None, None, "deploy")
                self.assertEqual(captured, preview)
                self.assertEqual(dry_run.call_args.args[0][-1], "--dry-run")
                self.assertEqual(advisory.call_args_list[1].args[0][1:4], ["explain", "placement", "api"])
            replies = [VERSION.encode(), *(PROOF.encoded(page) for page in pages), PROOF.encoded(pages[0])]
            with patch.object(PROOF, "command_output", side_effect=replies) as command, \
                 patch.object(PROOF.time, "time_ns", side_effect=[10_000_000_000, 11_000_000_000]):
                self.assertEqual(PROOF.observe_s2("hostwright", manifest, root, CONFIG), observation)
                self.assertEqual(command.call_count, 4)
                self.assertEqual(command.call_args_list[2].args[0][-3:], ["--from-replica", "4", "--json"])
            for key, value in (("operationUUID", WORKER), ("projectUUID", CONTROL), ("operationKind", "down")):
                replies[-1] = PROOF.encoded({**pages[0], key: value})
                with self.subTest(after_status=key), patch.object(PROOF, "command_output", side_effect=replies), \
                     patch.object(PROOF.time, "time_ns", side_effect=[10_000_000_000, 11_000_000_000]), \
                     self.assertRaisesRegex(PROOF.Rejected, "operation changed"):
                    PROOF.observe_s2("hostwright", manifest, root, CONFIG)
        for changed, reason in (
            (dict(completed, operationUUID=WORKER), "exact preview"),
            (dict(completed, clusterPlanSHA256="f" * 64), "exact preview"),
            (dict(completed, nodes=completed["nodes"][:1]), "outcomes are missing"),
            (dict(completed, disposition="incomplete"), "disposition disagrees with node outcomes"),
        ):
            with self.subTest(changed=changed), self.assertRaisesRegex(PROOF.Rejected, reason):
                collect({**members, PROOF.S2_DEPLOYMENT: PROOF.encoded(changed)})
        for service, index, wrong_node in (("db", 0, WORKER), ("queue", 0, CONTROL), ("web", 1, CONTROL)):
            changed = copy.deepcopy(preview)
            replica = next(item for item in changed["replicas"] if (item["service"], item["replicaIndex"]) == (service, index))
            replica["nodeUUID"] = wrong_node
            with self.subTest(service=service), self.assertRaisesRegex(PROOF.Rejected, "requires web replicas"):
                collect({**members, PROOF.S2_DEPLOYMENT_PREVIEW: PROOF.encoded(changed)})


class RestartEvidenceTests(unittest.TestCase):
    config = {**CONFIG, "proofManifestSHA256": "9" * 64, "restartManifestSHA256": "8" * 64}

    def restart_fixture(self):
        preview = plain_up_preview()
        preview["placement"]["replicas"].append({
            "serviceName": "db", "replicaIndex": 0, "nodeUUID": CONTROL, "epoch": 3,
        })
        preview["nodePlans"].append({
            "nodeUUID": CONTROL, "assignmentGeneration": 4, "nodePlanSHA256": "d" * 64,
        })
        plan = PROOF.placement_dry_run(preview, self.config)
        common = {"schemaVersion": 1, "kind": "hostwright-cluster-deployment", "receiptBinding": self.config,
                  "manifestSHA256": self.config["restartManifestSHA256"],
                  **{key: plan[key] for key in ("projectUUID", "operationUUID", "clusterPlanSHA256")}}

        def observation(stage, worker_status, stamp):
            outcomes = {CONTROL: "executed", WORKER: worker_status}
            status = []
            generations = {node["nodeUUID"]: node["assignmentGeneration"] for node in plan["nodePlans"]}
            for sequence, replica in enumerate(plan["replicas"], start=1):
                service, index, node, epoch = (replica[field] for field in ("service", "replicaIndex", "nodeUUID", "epoch"))
                identity = PROOF.s2_placement_id(plan["projectUUID"], service, index, node, epoch)
                row = {"service": service, "index": index, "nodeUUID": node, "placementID": identity,
                       "assignmentGeneration": generations[node], "assignmentOutcome": outcomes[node],
                       "observationStatus": "unavailable"}
                if outcomes[node] == "executed":
                    row.update(observationStatus="observed", observation={
                        "lifecycle": "running", "resourceUUID": identity, "observedAtMilliseconds": stamp,
                        "runtimeInstanceUUID": str(uuid.UUID(int=sequence)),
                    })
                status.append(row)
            return {**PROOF.restart_observation_binding(plan, self.config, stage), "statusPages": [{
                "kind": "status.cluster.project", "projectUUID": plan["projectUUID"], "operationUUID": plan["operationUUID"],
                "operationKind": "up", "replicas": status,
            }]}

        docs = {
            PROOF.S11_PREVIEW: {**common, "disposition": "preview", "nodePlans": plan["nodePlans"], "replicas": plan["replicas"]},
            PROOF.S11_INTERRUPTED: {**common, "disposition": "incomplete",
                                    "nodes": [{"nodeUUID": CONTROL, "status": "executed"}, {"nodeUUID": WORKER, "status": "held"}]},
            PROOF.S11_RECOVERED: {**common, "disposition": "completed",
                                  "nodes": [{"nodeUUID": CONTROL, "status": "executed"}, {"nodeUUID": WORKER, "status": "executed"}]},
            PROOF.S11_BEFORE: observation("before", "held", 100),
            PROOF.S11_AFTER: observation("after", "executed", 200),
        }
        evidence = {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}
        checks = {"control-restarted": "control-restart.txt", "worker-restarted": "worker-restart.txt",
                  "exact-operation-resumed": PROOF.S11_RECOVERED, "no-duplicates": PROOF.S11_AFTER}
        return fixture_receipt("S11", "passed", checks, {CONTROL: evidence, WORKER: evidence}, self.config), docs

    def test_restart_capture_verifies_exact_stage_operation_and_running_replicas(self):
        receipt, docs = self.restart_fixture()
        members = {name: PROOF.encoded(value) for name, value in docs.items()}
        members["scenario.json"] = PROOF.encoded(receipt)
        for name in ("transcript.txt", "control-restart.txt", "worker-restart.txt", "screen.mov"):
            members[name] = b"operator evidence fixture"
        outcome, _ = PROOF.collect_scenario(self.config, "S11", set(members),
                                           lambda name: io.BytesIO(members[name.split("/")[1]]), ())
        self.assertEqual(outcome, "passed")

        edits = [
            (PROOF.S11_PREVIEW, lambda doc: doc.update(manifestSHA256="7" * 64), "release binding"),
            (PROOF.S11_RECOVERED, lambda doc: doc.update(manifestSHA256="7" * 64), "exact preview"),
            (PROOF.S11_RECOVERED, lambda doc: doc.update(clusterPlanSHA256="f" * 64), "exact preview"),
            (PROOF.S11_AFTER, lambda doc: doc.update(stage="before"), "restart stage"),
            (PROOF.S11_AFTER, lambda doc: doc["statusPages"][0].update(operationKind="down"), "status page does not identify"),
            (PROOF.S11_AFTER, lambda doc: doc["statusPages"][0]["replicas"].append(doc["statusPages"][0]["replicas"][0]), "duplicate"),
            (PROOF.S11_AFTER, lambda doc: doc["statusPages"][0]["replicas"][1].update(assignmentGeneration=2), "exact assignment"),
            (PROOF.S11_AFTER, lambda doc: doc["statusPages"][0]["replicas"][0]["observation"].update(observedAtMilliseconds=100), "fresh observations"),
        ]
        for name, edit, failure in edits:
            with self.subTest(failure=failure):
                changed = copy.deepcopy(docs)
                edit(changed[name])
                with self.assertRaisesRegex(PROOF.Rejected, failure):
                    PROOF.validate_restart(receipt, changed, self.config)
        with self.assertRaisesRegex(PROOF.Rejected, "requires the preview"):
            PROOF.validate_restart(receipt, {key: value for key, value in docs.items() if key != PROOF.S11_BEFORE}, self.config)

    def test_restart_capture_requires_the_same_control_lifetime_on_t3(self):
        receipt, docs = self.restart_fixture()
        for key in (PROOF.S11_BEFORE, PROOF.S11_AFTER):
            row = next(r for r in docs[key]["statusPages"][0]["replicas"] if r["nodeUUID"] == CONTROL)
            sample = row["observation"]
            del sample["runtimeInstanceUUID"]
            sample["appleInstance"] = {
                "identifier": "hostwright-v2-proof-db-" + "a" * 32,
                "timestamps": {"createdAt": "1970-01-01T00:00:00.010Z", "startedAt": "1970-01-01T00:00:00.020Z"},
            }
        PROOF.validate_restart(receipt, docs, self.config)
        sample["appleInstance"]["timestamps"]["startedAt"] = "1970-01-01T00:00:00.120Z"
        with self.assertRaisesRegex(PROOF.Rejected, "replaced a replica"):
            PROOF.validate_restart(receipt, docs, self.config)
        with self.assertRaisesRegex(PROOF.Rejected, "only on the T3 control"):
            PROOF.replica_instance(sample, "S11", node=WORKER, recording_control=CONTROL)

    def test_restart_capture_requires_the_same_native_instance_for_an_already_running_replica(self):
        receipt, docs = self.restart_fixture()
        prior = docs[PROOF.S11_BEFORE]["statusPages"][0]["replicas"][0]["observation"]
        for instance, message in [
            (None, "verified native instance"),
            (prior["resourceUUID"], "verified native instance"),
            (str(uuid.UUID(int=999)), "replaced a replica"),
        ]:
            with self.subTest(instance=instance):
                changed = copy.deepcopy(docs)
                changed[PROOF.S11_AFTER]["statusPages"][0]["replicas"][0]["observation"]["runtimeInstanceUUID"] = instance
                with self.assertRaisesRegex(PROOF.Rejected, message):
                    PROOF.validate_restart(receipt, changed, self.config)
        duplicate = copy.deepcopy(docs)
        rows = duplicate[PROOF.S11_AFTER]["statusPages"][0]["replicas"]
        rows[1]["observation"]["runtimeInstanceUUID"] = rows[0]["observation"]["runtimeInstanceUUID"]
        with self.assertRaisesRegex(PROOF.Rejected, "duplicate native instance"):
            PROOF.validate_restart(receipt, duplicate, self.config)

    def test_live_s11_sealing_requires_completed_cleanup_on_the_recovered_nodes(self):
        with patch.object(self, "config", {**self.config, "tier": "T4", "mode": "live"}):
            receipt, docs = self.restart_fixture()
            preview = docs[PROOF.S11_PREVIEW]
            nodes = [row["nodeUUID"] for row in preview["nodePlans"]]
            down_id, remove_id = (str(uuid.UUID(int=number)) for number in (801, 802))
            common = {"schemaVersion": 1, "receiptBinding": self.config, "projectUUID": preview["projectUUID"],
                      "manifestSHA256": self.config["restartManifestSHA256"], "disposition": "completed"}
            down = {**common, "kind": "hostwright-cluster-teardown", "operationUUID": down_id, "clusterPlanSHA256": "a" * 64,
                    "nodes": [{"nodeUUID": node, "status": "executed"} for node in nodes]}
            removal = {**common, "kind": "hostwright-cluster-removal", "operationUUID": remove_id,
                       "clusterPlanSHA256": "b" * 64, "downOperationUUID": down_id, "downPlanSHA256": down["clusterPlanSHA256"],
                       "nodePlans": preview["nodePlans"], "completedNodes": nodes}

            def collect(documents):
                members = {name: PROOF.encoded(value) for name, value in documents.items()}
                members["scenario.json"] = PROOF.encoded(receipt)
                for name in ("transcript.txt", "control-restart.txt", "worker-restart.txt", "screen.mov"):
                    members[name] = b"operator evidence fixture"
                return PROOF.collect_scenario(self.config, "S11", set(members),
                                              lambda name: io.BytesIO(members[name.split("/")[1]]), ())

            with self.assertRaisesRegex(PROOF.Rejected, "completed Down and removal receipts"):
                collect(docs)
            complete = {**docs, PROOF.S2_TEARDOWN: down, PROOF.S2_REMOVAL: removal}
            self.assertEqual(collect(complete)[0], "passed")
            with self.assertRaisesRegex(PROOF.Rejected, "missing nodes"):
                collect({**complete, PROOF.S2_REMOVAL: {**removal, "completedNodes": nodes[:1]}})

    def test_observe_s11_reads_only_authenticated_project_status_for_each_stage(self):
        _, docs = self.restart_fixture()
        with tempfile.TemporaryDirectory() as temporary:
            capture = Path(temporary)
            (capture / "S11").mkdir()
            for name in (PROOF.S11_PREVIEW, PROOF.S11_INTERRUPTED, PROOF.S11_RECOVERED):
                (capture / "S11" / name).write_bytes(PROOF.encoded(docs[name]))
            for stage, name in (("before", PROOF.S11_BEFORE), ("after", PROOF.S11_AFTER)):
                row = docs[name]
                with self.subTest(stage=stage), patch.object(PROOF, "command_output", side_effect=[
                    VERSION.encode(), PROOF.encoded(row["statusPages"][0]), PROOF.encoded(row["statusPages"][0]),
                ]) as commands:
                    self.assertEqual(PROOF.observe_s11("hostwright", capture, self.config, stage), row)
                    self.assertEqual([call.args[0] for call in commands.call_args_list], [
                        ["hostwright", "--version"],
                        ["hostwright", "status", "--cluster", "--project", row["projectUUID"], "--from-replica", "0", "--json"],
                        ["hostwright", "status", "--cluster", "--project", row["projectUUID"], "--from-replica", "0", "--json"],
                    ])

    def test_observe_s11_rejects_an_operation_superseded_during_the_capture(self):
        _, docs = self.restart_fixture()
        with tempfile.TemporaryDirectory() as temporary:
            capture = Path(temporary)
            (capture / "S11").mkdir()
            for name in (PROOF.S11_PREVIEW, PROOF.S11_RECOVERED):
                (capture / "S11" / name).write_bytes(PROOF.encoded(docs[name]))
            current = docs[PROOF.S11_AFTER]["statusPages"][0]
            superseded = {**current, "operationKind": "down"}
            with patch.object(PROOF, "command_output", side_effect=[
                VERSION.encode(), PROOF.encoded(current), PROOF.encoded(superseded),
            ]):
                with self.assertRaisesRegex(PROOF.Rejected, "operation changed"):
                    PROOF.observe_s11("hostwright", capture, self.config, "after")

    def test_passing_s11_binds_control_and_restarted_worker(self):
        scenario = "S11"
        node_evidence = {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}
        checks = dict.fromkeys(PROOF.CHECKS[scenario], "transcript.txt")
        names = {"scenario.json", "transcript.txt", "screen.mov"}
        for node in (CONTROL, WORKER):
            with self.subTest(node=node):
                single_node = fixture_receipt(scenario, "passed", checks, {node: node_evidence}, self.config)
                with self.assertRaisesRegex(PROOF.Rejected, "control node and at least one enrolled worker"):
                    PROOF.validate_scenario(scenario, single_node, names, self.config)
                self.assertEqual(
                    PROOF.validate_scenario(scenario, {**single_node, "outcome": "failed"}, names, self.config),
                    "failed",
                )

        second_worker = "01234567-abcd-1234-abcd-0123456789ef"
        config = {**self.config, "workerNodeUUIDs": [WORKER, second_worker]}
        both_nodes = fixture_receipt(scenario, "passed", checks, {CONTROL: node_evidence, WORKER: node_evidence})
        both_nodes["receiptBinding"] = {"scenarioID": scenario, **config}
        self.assertEqual(PROOF.validate_scenario(scenario, both_nodes, names, config), "passed")


class RollingUpdateEvidenceTests(unittest.TestCase):
    second_worker = "01234567-abcd-1234-abcd-0123456789ef"
    config = {**CONFIG, "workerNodeUUIDs": [WORKER, second_worker]}

    def fixture(self):
        raw = plain_up_preview()
        raw["placement"]["replicas"].append({"serviceName": "web", "replicaIndex": 1, "nodeUUID": self.second_worker.upper(), "epoch": 1})
        raw["nodePlans"].append({"nodeUUID": self.second_worker.upper(), "assignmentGeneration": 2, "nodePlanSHA256": "d" * 64})
        plan = PROOF.placement_dry_run(raw, self.config)
        ids = {key: plan[key] for key in ("projectUUID", "operationUUID", "clusterPlanSHA256")}
        binding = {"schemaVersion": 1, "kind": "hostwright-cluster-deployment", "receiptBinding": self.config, **ids}
        preview = {**binding, "disposition": "preview", "nodePlans": plan["nodePlans"],
                   "replicas": plan["replicas"]}
        completion = {**binding, "disposition": "completed",
                      "nodes": [{"nodeUUID": node, "status": "executed"} for node in sorted((self.second_worker, WORKER))]}
        generations = {self.second_worker: 2, WORKER: 1}
        originals = [PROOF.s2_placement_id(ids["projectUUID"], "web", index, node, 1)
                     for index, node in enumerate((WORKER, self.second_worker))]
        replacements = ["1255fd52-d06b-4cf5-9687-dbc23d45f8fd", "d754c203-646b-4abc-8471-229e63fd8fe3"]
        instances = {resource: str(uuid.uuid5(uuid.NAMESPACE_OID, resource)) for resource in originals + replacements}
        desired = "a" * 64

        def status(resources, time, *, stopped=None):
            rows = []
            for index, node in enumerate((WORKER, self.second_worker)):
                health = {"availability": "unsupported"}
                rows.append({"service": "web", "index": index, "nodeUUID": node.upper(), "placementID": originals[index].upper(),
                             "assignmentGeneration": generations[node], "assignmentOutcome": "executed",
                             "observationStatus": "observed",
                             "observation": {"resourceUUID": resources[index].upper(), "observedAtMilliseconds": time,
                                             "runtimeInstanceUUID": instances[resources[index]],
                                             "lifecycle": "stopped" if index == stopped else "running", "health": health}})
                if index != stopped:
                    rows[-1]["observation"]["readiness"] = "configured-probe"
            return {"kind": "status.cluster.project", "projectUUID": ids["projectUUID"].upper(),
                    "operationUUID": ids["operationUUID"].upper(), "operationKind": "up", "replicas": rows}

        rollout = {"kind": "cluster.update.wave-preview", "projectUUID": ids["projectUUID"].upper(),
                   "baseOperationUUID": ids["operationUUID"].upper(), "baseClusterPlanSHA256": ids["clusterPlanSHA256"],
                   "desiredManifestSHA256": desired}

        waves = []
        resources = originals[:]
        for index, node in enumerate((WORKER, self.second_worker)):
            approve = ("f" if index == 0 else "b") * 64
            placement = {"serviceName": "web", "replicaIndex": index, "nodeUUID": node.upper(), "epoch": 1}
            time = 11 + 2 * index
            during = status(resources, time, stopped=index)
            wave_preview = {**rollout, "confirmationPlanSHA256": approve, "wave": {"status": "planned", "workers": [
                                {"nodeUUID": node.upper(), "replicas": [{"placement": placement, "workerPlanSHA256": "c" * 64, "minimumAvailable": 1,
                                                                         "observedResourceUUID": originals[index].upper(),
                                                                         "replacementResourceUUID": replacements[index].upper()}]},
                            ], "held": []}}
            confirmed = {"kind": "cluster.update.wave-result", "projectUUID": ids["projectUUID"].upper(),
                         "baseOperationUUID": ids["operationUUID"].upper(), "confirmationPlanSHA256": approve,
                         "status": "completed", "completedPlacementIDs": [originals[index].upper()], "pendingPlacementIDs": []}
            resources[index] = replacements[index]
            waves.append({"preview": wave_preview, "confirmation": confirmed, "during": [during],
                          "after": status(resources, time + 1)})
        evidence = {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}
        receipt = fixture_receipt("S8", "passed", dict.fromkeys(PROOF.CHECKS["S8"], PROOF.S8_ROLLOUT),
                                  {node: evidence for node in (self.second_worker, WORKER)})
        receipt["receiptBinding"] = {"scenarioID": "S8", **self.config}
        report = {"schemaVersion": 1, "receiptBinding": self.config, "deploymentPreview": preview,
                  "deployment": completion, "before": status(originals, 10), "waves": waves,
                  "finalPreview": {**rollout, "wave": {"status": "unchanged", "workers": [], "held": []}}}
        return receipt, report

    def test_pinned_s8_waves_require_matching_raw_rollout_manifest_digests(self):
        receipt, report = self.fixture()
        baseline = "b" * 64
        rollout = "c" * 64
        config = {**self.config, "rolloutBaseManifestSHA256": baseline}
        report["receiptBinding"] = config
        for field in ("deploymentPreview", "deployment"):
            report[field].update(receiptBinding=config, manifestSHA256=baseline)
        for wave in report["waves"]:
            wave["manifestSHA256"] = rollout
        PROOF.validate_rolling_update(receipt, report, config)
        report["waves"][1]["manifestSHA256"] = "d" * 64
        with self.assertRaisesRegex(PROOF.Rejected, "same approved rollout manifest"):
            PROOF.validate_rolling_update(receipt, report, config)
        del report["waves"][1]["manifestSHA256"]
        with self.assertRaisesRegex(PROOF.Rejected, "needs the approved rollout manifest"):
            PROOF.validate_rolling_update(receipt, report, config)

    def test_rollout_verifies_the_availability_floor_in_the_wave_preview(self):
        receipt, report = self.fixture()

        def target(report, index):
            return report["waves"][index]["preview"]["wave"]["workers"][0]["replicas"][0]

        for invalid in (None, False, 0, 3):
            changed = copy.deepcopy(report)
            target(changed, 0)["minimumAvailable"] = invalid
            with self.subTest(floor=invalid), self.assertRaisesRegex(PROOF.Rejected, "same positive availability floor"):
                PROOF.validate_rolling_update(receipt, changed, self.config)

        changed = copy.deepcopy(report)
        target(changed, 1)["minimumAvailable"] = 2
        with self.assertRaisesRegex(PROOF.Rejected, "same positive availability floor"):
            PROOF.validate_rolling_update(receipt, changed, self.config)

        changed = copy.deepcopy(report)
        for index in range(2):
            target(changed, index)["minimumAvailable"] = 2
        with self.assertRaisesRegex(PROOF.Rejected, "observations cross"):
            PROOF.validate_rolling_update(receipt, changed, self.config)

    def test_passing_rollout_requires_typed_attachment_and_two_exact_completed_waves(self):
        receipt, report = self.fixture()
        members = {"scenario.json": PROOF.encoded(receipt), PROOF.S8_ROLLOUT: PROOF.encoded(report),
                   "screen.mov": b"recording fixture", "transcript.txt": b"transcript fixture"}

        def outcome():
            return PROOF.collect_scenario(self.config, "S8", set(members),
                                          lambda member: io.BytesIO(members[member.split("/")[1]]), ())[0]

        self.assertEqual(outcome(), "passed")
        receipt["checks"]["disruption-budget-observed"] = "transcript.txt"
        members["scenario.json"] = PROOF.encoded(receipt)
        with self.assertRaisesRegex(PROOF.Rejected, "rollout observation"):
            outcome()
        receipt["outcome"] = "failed"
        del members[PROOF.S8_ROLLOUT]
        receipt["checks"]["updated-across-nodes"] = "transcript.txt"
        members["scenario.json"] = PROOF.encoded(receipt)
        self.assertEqual(outcome(), "failed")

    def test_rollout_removal_uses_deployed_baseline_and_verified_down_on_both_nodes(self):
        with tempfile.TemporaryDirectory() as temporary:
            capture = Path(temporary)
            manifest = capture / "s8-baseline.yaml"
            manifest.write_text("version: 3\nproject: rollout-fixture\n")
            pin = hashlib.sha256(manifest.read_bytes()).hexdigest()
            config = {**self.config, "tier": "T4", "mode": "live", "proofManifestSHA256": "9" * 64,
                      "rolloutBaseManifestSHA256": pin}
            with patch.object(self, "config", config):
                receipt, rollout = self.fixture()
            preview, completed = rollout["deploymentPreview"], rollout["deployment"]
            for document in (preview, completed):
                document["manifestSHA256"] = pin
            for wave in rollout["waves"]:
                wave["manifestSHA256"] = "8" * 64
            nodes = [row["nodeUUID"] for row in preview["nodePlans"]]
            project = preview["projectUUID"]
            down_id, remove_id = (str(uuid.UUID(int=number)) for number in (901, 902))
            down = {"schemaVersion": 1, "kind": "hostwright-cluster-teardown", "receiptBinding": config,
                    "projectUUID": project, "operationUUID": down_id, "clusterPlanSHA256": "4" * 64,
                    "manifestSHA256": pin, "disposition": "completed",
                    "nodes": [{"nodeUUID": node, "status": "executed"} for node in nodes]}
            for name, document in (("deployment-preview.json", preview), ("deployment-completed.json", completed),
                                   (PROOF.S2_TEARDOWN, down)):
                (capture / name).write_bytes(PROOF.encoded(document))
            planned = {"projectUUID": project, "operationUUID": remove_id, "clusterPlanSHA256": "5" * 64,
                       "downOperationUUID": down_id, "downPlanSHA256": down["clusterPlanSHA256"],
                       "nodePlans": preview["nodePlans"], "completedNodes": []}

            def remove():
                return PROOF.remove_proof_workload("hostwright", manifest, capture, config, project,
                                                  planned["clusterPlanSHA256"], remove_id, rollout=True)

            arguments = [PROOF.__file__, "remove", "--rollout-workload", "--tier", "T4", "--capture", str(capture),
                         "--manifest", str(manifest), "--project", project, "--operation", remove_id,
                         "--confirm-plan", planned["clusterPlanSHA256"], "--proof-manifest-sha256", config["proofManifestSHA256"],
                         "--rollout-base-manifest-sha256", pin, "--artifact", str(capture / "release.pkg"),
                         "--artifact-sha256", config["artifactSHA256"], "--release-dir", str(capture),
                         "--team-id", config["verifiedRelease"]["signerTeamIdentifier"],
                         "--source-commit", config["verifiedRelease"]["sourceCommit"], "--control-node", CONTROL]
            for node in nodes:
                arguments.extend(("--worker-node", node))
            with (io.TextIOWrapper(io.BytesIO()) as stdout,
                  patch.object(sys, "argv", arguments),
                  patch.object(sys, "stdout", stdout),
                  patch.object(PROOF, "configuration", return_value=config),
                  patch.object(PROOF, "verified_control_cli", return_value="hostwright"),
                  patch.object(PROOF, "command_output", side_effect=[VERSION.encode(), PROOF.encoded(planned)]),
                  patch.object(PROOF, "command_result", return_value=(0, PROOF.encoded({**planned, "completedNodes": nodes}))) as execute):
                self.assertEqual(PROOF.main(), 0)
                removed = PROOF.decode(stdout.buffer.getvalue())
            self.assertEqual(execute.call_args.args[0][-2:], ["--confirm-plan", planned["clusterPlanSHA256"]])
            self.assertEqual(removed["manifestSHA256"], pin)
            self.assertEqual(removed["completedNodes"], nodes)

            members = {"scenario.json": PROOF.encoded(receipt), PROOF.S8_ROLLOUT: PROOF.encoded(rollout),
                       "screen.mov": b"recording fixture", "transcript.txt": b"transcript fixture"}

            def seal_scenario():
                return PROOF.collect_scenario(config, "S8", set(members),
                                              lambda name: io.BytesIO(members[name.split("/")[1]]), ())

            with self.assertRaisesRegex(PROOF.Rejected, "completed Down and removal receipts"):
                seal_scenario()
            members.update({PROOF.S2_TEARDOWN: PROOF.encoded(down), PROOF.S2_REMOVAL: PROOF.encoded(removed)})
            outcome, indexed = seal_scenario()
            self.assertEqual(outcome, "passed")
            self.assertEqual(indexed[f"S8/{PROOF.S2_REMOVAL}"]["workloadCleanup"], {
                "projectUUID": preview["projectUUID"], "deploymentOperationUUID": preview["operationUUID"],
                "downOperationUUID": down_id, "removalOperationUUID": remove_id,
            })
            members[PROOF.S2_REMOVAL] = PROOF.encoded({**removed, "downOperationUUID": preview["operationUUID"]})
            with self.assertRaisesRegex(PROOF.Rejected, "verified Down operation and plan"):
                seal_scenario()

            (capture / PROOF.S2_TEARDOWN).write_bytes(PROOF.encoded({**down, "nodes": down["nodes"][:1]}))
            with (patch.object(PROOF, "command_output") as command,
                  self.assertRaisesRegex(PROOF.Rejected, "Down nodes differ")):
                remove()
            command.assert_not_called()

    def test_assemble_s8_cli_validates_captured_receipts_before_emitting_attachment(self):
        receipt, expected = self.fixture()
        with tempfile.TemporaryDirectory() as tmp:
            capture = Path(tmp)
            for name, document in {
                "scenario.json": receipt, "deployment-preview.json": expected["deploymentPreview"],
                "deployment-completed.json": expected["deployment"], "before.json": expected["before"],
                "final-preview.json": expected["finalPreview"],
            }.items():
                (capture / name).write_bytes(PROOF.encoded(document))
            for number, wave in enumerate(expected["waves"], start=1):
                if number == 2:
                    (capture / "wave-2.json").write_bytes(PROOF.encoded(wave))
                    continue
                for stage in ("preview", "confirmation", "after"):
                    (capture / f"wave-{number}-{stage}.json").write_bytes(PROOF.encoded(wave[stage]))
                samples = b"".join(b" ".join(PROOF.encoded(page).splitlines()) + b"\n" for page in wave["during"])
                (capture / f"wave-{number}-during.jsonl").write_bytes(samples)
            command = [sys.executable, PROOF.__file__, "assemble-s8", "--tier", "T3", "--capture", tmp]
            result = subprocess.run(command, capture_output=True, check=True)
            self.assertEqual(PROOF.decode(result.stdout), expected)

            sample = copy.deepcopy(expected["waves"][0]["during"][0])
            sample["replicas"][1]["observation"]["observedAtMilliseconds"] = 10
            (capture / "wave-1-during.jsonl").write_bytes(b" ".join(PROOF.encoded(sample).splitlines()) + b"\n")
            refused = subprocess.run(command, capture_output=True)
            self.assertEqual(refused.returncode, 2)
            self.assertEqual(refused.stdout, b"")
            self.assertIn(b"fresh healthy observation", refused.stderr)

    def test_capture_s8_wave_samples_while_the_exact_confirmation_is_running(self):
        from threading import Event

        _, report = self.fixture()
        wave = report["waves"][0]
        approval = wave["preview"]["confirmationPlanSHA256"]
        with tempfile.TemporaryDirectory() as tmp:
            capture = Path(tmp)
            (capture / "deployment-preview.json").write_bytes(PROOF.encoded(report["deploymentPreview"]))
            (capture / "deployment-completed.json").write_bytes(PROOF.encoded(report["deployment"]))
            manifest = capture / "rollout.yaml"
            manifest.write_bytes(b"version: 3\nproject: rollout-fixture\n")
            manifest_pin = hashlib.sha256(manifest.read_bytes()).hexdigest()
            executable = capture / "hostwright"
            binary = b"approved control CLI fixture"
            executable.write_bytes(binary)
            executable.chmod(0o700)
            binding = report["deploymentPreview"]["receiptBinding"]
            signed = {**binding["verifiedRelease"], "controlCLISHA256": hashlib.sha256(binary).hexdigest()}
            config = {**binding, "verifiedRelease": signed}
            for filename, document in (("deployment-preview.json", report["deploymentPreview"]),
                                       ("deployment-completed.json", report["deployment"])):
                (capture / filename).write_bytes(PROOF.encoded({**document, "receiptBinding": config}))
            update = [str(executable.resolve()), "update", str(manifest), "--cluster", "--parallelism", "1", "--json",
                      "--manifest-sha256", manifest_pin]
            with patch.object(PROOF, "command_output", return_value=PROOF.encoded(wave["preview"])) as command:
                with self.assertRaisesRegex(PROOF.Rejected, "differs from the approved wave"):
                    PROOF.capture_s8_wave(str(executable), manifest, capture, config, "8" * 64, manifest_pin)
                command.assert_called_once_with([*update, "--dry-run"], timeout=45, label="S8 wave preview")

            with patch.object(PROOF, "command_output") as command:
                with self.assertRaisesRegex(PROOF.Rejected, "release binding"):
                    PROOF.capture_s8_wave(str(executable), manifest, capture, binding, approval, manifest_pin)
                with self.assertRaisesRegex(PROOF.Rejected, "manifest does not match"):
                    PROOF.capture_s8_wave(str(executable), manifest, capture, config, approval, "0" * 64)
                command.assert_not_called()

            def replace_binary(arguments, **_):
                self.assertEqual(arguments, [*update, "--dry-run"])
                executable.write_bytes(b"different executable")
                return PROOF.encoded(wave["preview"])

            with patch.object(PROOF, "command_output", side_effect=replace_binary) as command, \
                 patch.object(PROOF, "read_project_status", return_value=wave["during"][0]):
                with self.assertRaisesRegex(PROOF.Rejected, "control CLI bytes differ"):
                    PROOF.capture_s8_wave(str(executable), manifest, capture, config, approval, manifest_pin)
                command.assert_called_once()
            executable.write_bytes(binary)

            started, sampled, recorded, finished = Event(), Event(), Event(), Event()
            project = report["deploymentPreview"]["projectUUID"]
            status = [str(executable.resolve()), "status", "--cluster", "--project", project, "--from-replica", "0", "--json"]

            def reply(arguments, **_):
                if arguments == [*update, "--dry-run"]:
                    return PROOF.encoded(wave["preview"])
                if arguments == [*update, "--confirm-plan", approval]:
                    started.set()
                    self.assertTrue(recorded.wait(5))
                    finished.set()
                    return PROOF.encoded(wave["confirmation"])
                self.assertEqual(arguments, status)
                self.assertTrue(started.wait(5))
                if not sampled.is_set():
                    sampled.set()
                    return PROOF.encoded(wave["during"][0])
                self.assertTrue(finished.wait(5))
                return PROOF.encoded(wave["after"])

            def sample_interval(_):
                recorded.set()
                self.assertTrue(finished.wait(5))

            with patch.object(PROOF, "command_output", side_effect=reply), patch.object(PROOF.time, "sleep", sample_interval), \
                 patch.object(PROOF, "command_result", side_effect=lambda args, **kw: (0, reply(args, **kw))) as confirm:
                output = PROOF.capture_s8_wave(str(executable), manifest, capture, config, approval, manifest_pin)
                confirm.assert_called_once_with([*update, "--confirm-plan", approval], timeout=315,
                                                label="S8 wave confirmation", exit_codes=(0, 72))
            wrong = copy.deepcopy(wave["preview"])
            wrong["wave"]["workers"][0]["replicas"][0]["observedResourceUUID"] = CONTROL
            with patch.object(PROOF, "command_output", return_value=PROOF.encoded(wrong)), \
                 patch.object(PROOF, "command_result") as confirm:
                with self.assertRaisesRegex(PROOF.Rejected, "deployed predecessor"):
                    PROOF.capture_s8_wave(str(executable), manifest, capture, config, approval, manifest_pin)
                confirm.assert_not_called()
            captured = PROOF.decode(output)
            self.assertEqual(captured["manifestSHA256"], manifest_pin)
            self.assertEqual(captured["during"][0], wave["during"][0])
            self.assertEqual({key: captured[key] for key in ("preview", "confirmation", "after")},
                             {key: wave[key] for key in ("preview", "confirmation", "after")})

    def test_partial_wave_reports_only_bound_recovery_states(self):
        _, report = self.fixture()
        wave = report["waves"][0]
        preview, completed = wave["preview"], wave["confirmation"]
        plan = report["deploymentPreview"]
        target = completed["completedPlacementIDs"][0].lower()
        held = dict(completed, status="held", pendingPlacementIDs=[target.upper()], completedPlacementIDs=[])
        expired = dict(held, status="expiredUnopened", pendingPlacementIDs=[])
        for status, data, message in [
            (72, held, "wave held"), (72, expired, "expired before execution"),
            (0, held, "did not match"), (72, completed, "did not match"),
            (72, dict(held, pendingPlacementIDs=[CONTROL]), "did not match"),
            (72, dict(held, confirmationPlanSHA256="0" * 64), "did not match"),
            (72, dict(held, projectUUID=CONTROL), "did not match"),
            (72, dict(held, baseOperationUUID=CONTROL), "did not match"),
            (72, dict(held, status="private-value"), "did not match"),
            (72, dict(expired, pendingPlacementIDs=[target]), "did not match"),
            (0, dict(completed, completedPlacementIDs=[CONTROL]), "did not match"),
        ]:
            with self.subTest(status=status, message=message), patch.object(
                PROOF, "command_result", return_value=(status, PROOF.encoded(dict(data, diagnostic="private-value")))
            ) as command:
                with self.assertRaisesRegex(PROOF.Rejected, message) as failure:
                    PROOF.confirm_s8_wave(["hostwright"], preview, plan, target)
                self.assertNotIn("private-value", str(failure.exception))
                command.assert_called_once()

    def test_rejects_reused_approval_stale_peer_wrong_assignment_and_incomplete_revision(self):
        receipt, report = self.fixture()
        changes = [
            ("unique approval", ("waves", 1, "preview", "confirmationPlanSHA256"),
             report["waves"][0]["preview"]["confirmationPlanSHA256"]),
            ("healthy observation", ("waves", 0, "during", 0, "replicas", 1, "observation", "observedAtMilliseconds"), 10),
            ("healthy observation", ("waves", 0, "during", 0, "replicas", 1, "observation", "health"), {"availability": "unavailable"}),
            ("healthy observation", ("waves", 0, "during", 0, "replicas", 1, "observation", "readiness"), "running-without-health-checks"),
            ("healthy observation", ("waves", 0, "during", 0, "replicas", 1, "observation", "runtimeInstanceUUID"), CONTROL),
            ("approved target replaced", ("waves", 0, "after", "replicas", 0, "observation", "runtimeInstanceUUID"),
             report["before"]["replicas"][0]["observation"]["runtimeInstanceUUID"]),
            ("assignment generation", ("waves", 0, "during", 0, "replicas", 1, "assignmentGeneration"), 1),
            ("predecessor stopped", ("waves", 0, "during", 0, "replicas", 0, "observation", "lifecycle"), "running"),
            ("exact preview", ("waves", 0, "confirmation", "status"), "held"),
            ("exact preview", ("waves", 1, "confirmation", "completedPlacementIDs"), []),
            ("exact preview", ("waves", 1, "confirmation", "confirmationPlanSHA256"), "c" * 64),
            ("approved target replaced", ("waves", 1, "after", "replicas", 1, "observation", "resourceUUID"), CONTROL),
            ("no remaining wave", ("finalPreview", "desiredManifestSHA256"), "b" * 64),
            ("no remaining wave", ("finalPreview", "wave", "status"), "blocked"),
        ]
        for error, path, value in changes:
            with self.subTest(path=path), self.assertRaisesRegex(PROOF.Rejected, error):
                changed = copy.deepcopy(report)
                parent = changed
                for key in path[:-1]:
                    parent = parent[key]
                parent[path[-1]] = value
                PROOF.validate_rolling_update(receipt, changed, self.config)


class EnrollmentRefusalEvidenceTests(unittest.TestCase):
    def captures(self):
        evidence = {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}
        receipt = fixture_receipt("S13", "passed", PROOF.S13_REFUSALS, {CONTROL: evidence, WORKER: evidence})
        before = roster()
        before["nodes"][0].update(condition="Revoked", revokedAtMilliseconds=1234)
        after = copy.deepcopy(before)
        after["nodes"][1]["lastHeartbeatAtMilliseconds"] = 2000
        return {
            "scenario.json": PROOF.encoded(receipt), "roster-before.json": PROOF.encoded(before),
            "roster-after.json": PROOF.encoded(after), "transcript.txt": b"operator sequence",
            "screen.mov": b"screen fixture",
            **{name: f"reviewed evidence for {check}".encode() for check, name in PROOF.S13_REFUSALS.items()},
        }

    def collect(self, files):
        return PROOF.collect_scenario(CONFIG, "S13", files.keys(), lambda member: io.BytesIO(files[member.split("/")[1]]), ())

    def test_s13_refuses_a_shared_transcript_with_no_roster_evidence(self):
        receipt = fixture_receipt("S13", "passed", dict.fromkeys(PROOF.CHECKS["S13"], "transcript.txt"),
                                  {CONTROL: {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}})
        files = {"scenario.json": PROOF.encoded(receipt), "transcript.txt": b"one reviewed output", "screen.mov": b"screen fixture"}
        with self.assertRaisesRegex(PROOF.Rejected, "separate refusal captures"):
            self.collect(files)

    def test_s13_requires_distinct_refusals_and_unchanged_authenticated_rosters(self):
        files = self.captures()
        outcome, members = self.collect(files)
        self.assertEqual(outcome, "passed")
        self.assertEqual(members["S13/roster-before.json"]["revocation"], {"nodeUUID": WORKER, "revokedAtMilliseconds": 1234})
        names = list(PROOF.S13_REFUSALS.values())
        with self.assertRaisesRegex(PROOF.Rejected, "distinct contents"):
            self.collect({**files, names[1]: files[names[0]]})
        after = PROOF.decode(files["roster-after.json"])
        after["nodes"][0]["revokedAtMilliseconds"] += 1
        with self.assertRaisesRegex(PROOF.Rejected, "changed the roster authorization state"):
            self.collect({**files, "roster-after.json": PROOF.encoded(after)})
        after["nodes"].append({**after["nodes"][1], "nodeUUID": str(uuid.UUID(int=301))})
        with self.assertRaisesRegex(PROOF.Rejected, "complete enrolled roster"):
            self.collect({**files, "roster-after.json": PROOF.encoded(after)})

    def test_full_bundle_ties_s13_to_the_exact_s12_revocation(self):
        refusal_files = self.captures()
        receipt = {"nodeUUID": WORKER, "revokedAtMilliseconds": 1234}
        original = PROOF.collect_scenario

        def collect_scenario(config, scenario, names, open_member, canaries, output, *, audit_tool):
            if scenario == "S12":
                return "passed", {f"S12/{PROOF.S12_REMOVAL}": {"revocation": receipt}}
            if scenario == "S13":
                return original(config, scenario, names, open_member, canaries, output, audit_tool=audit_tool)
            return "failed", {}

        names = {scenario: set() for scenario in PROOF.CHECKS if scenario != "S15"}
        names["S13"] = refusal_files.keys()
        with patch.object(PROOF, "collect_scenario", side_effect=collect_scenario):
            open_member = lambda member: io.BytesIO(refusal_files[member.split("/")[1]])
            self.assertEqual(PROOF.collect(CONFIG, names, open_member, ())["scenarios"]["S13"], "passed")
            receipt["revokedAtMilliseconds"] += 1
            with self.assertRaisesRegex(PROOF.Rejected, "revocation recorded by S12"):
                PROOF.collect(CONFIG, names, open_member, ())


class LocalRehearsalTests(unittest.TestCase):
    def args(self, **overrides):
        return SimpleNamespace(**{
            "action": "rehearse", "tier": "T3", "control_node": None, "worker_node": None,
            "artifact": None, "artifact_sha256": None, "release_dir": None, "team_id": None, "source_commit": None,
            "proof_manifest_sha256": None, "restart_manifest_sha256": None, "rollout_base_manifest_sha256": None,
            "capture": None, "probe": False, "manifest": None, "hostwright": "hostwright", "dist_tool": "hostwright-dist",
            **overrides,
        })

    def test_preflight_without_release_inputs_runs_no_cluster_commands(self):
        args = self.args(action="preflight", control_node=CONTROL, worker_node=[WORKER], probe=True)
        with patch.object(PROOF, "command_output", side_effect=AssertionError("unexpected command")):
            report = PROOF.rehearsal(args)
        self.assertEqual(report["qualificationStatus"], "unsealed")
        self.assertEqual(report["prerequisites"]["release"]["state"], "blocked")
        self.assertIn("--artifact", report["prerequisites"]["release"]["missingArguments"])
        self.assertIn("--source-commit", report["prerequisites"]["release"]["missingArguments"])
        self.assertEqual(report["prerequisites"]["readiness"]["reason"], "verified-release-required")
        self.assertEqual(tuple(report["scenarios"]), tuple(PROOF.CHECKS))
        self.assertEqual(report["scenarios"]["S2"]["state"], "blocked")
        self.assertEqual(report["scenarios"]["S10"]["state"], "blocked")
        self.assertEqual(report["scenarios"]["S10"]["reason"], "verified-release-required")
        self.assertEqual(report["scenarios"]["S15"]["reason"], "two-node-topology")

    def test_preflight_lists_missing_manifest_pins_before_a_full_proof_run(self):
        for tier in ("T2b", "T3", "T4"):
            with self.subTest(tier=tier):
                args = self.args(action="preflight", tier=tier, proof_manifest_sha256="a" * 64)
                report = PROOF.rehearsal(args)
                self.assertEqual(report["prerequisites"]["manifestPins"], {
                    "state": "blocked", "reason": "approved-manifest-pins-required",
                    "missingArguments": ["--ingress-manifest-sha256", "--secret-manifest-sha256",
                                         "--secret-scale-down-manifest-sha256", "--rollout-base-manifest-sha256",
                                         "--restart-manifest-sha256", "--network-manifest-sha256"],
                })
                self.assertEqual(report["prerequisites"]["proofManifest"]["reason"], "proof-manifest-required")

    def test_preflight_accepts_distinct_manifest_pins_and_checks_the_main_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            manifest = Path(directory) / "proof.yaml"
            manifest.write_text("project: proof-preflight\n")
            pin = hashlib.sha256(manifest.read_bytes()).hexdigest()
            args = self.args(action="preflight", manifest=manifest, proof_manifest_sha256=pin,
                             ingress_manifest_sha256="b" * 64, secret_manifest_sha256="c" * 64,
                             secret_scale_down_manifest_sha256="d" * 64, rollout_base_manifest_sha256="e" * 64,
                             restart_manifest_sha256="f" * 64, network_manifest_sha256="0" * 64)
            report = PROOF.rehearsal(args)["prerequisites"]
            self.assertEqual(report["manifestPins"], {"state": "checked", "reason": "distinct-manifest-pins-declared"})
            self.assertEqual(report["proofManifest"]["reason"], "manifest-digest-verified")

            args.network_manifest_sha256 = args.ingress_manifest_sha256
            report = PROOF.rehearsal(args)["prerequisites"]
            self.assertEqual(report["manifestPins"], {"state": "blocked", "reason": "manifest-pins-must-be-distinct"})

    def test_t3_release_binding_keeps_the_recording_build_separate_from_production(self):
        with tempfile.TemporaryDirectory() as directory:
            artifact = Path(directory) / "release.zip"
            artifact.write_bytes(b"fixture release")
            args = self.args(artifact=artifact, artifact_sha256=hashlib.sha256(artifact.read_bytes()).hexdigest(),
                             control_node=CONTROL, worker_node=[WORKER], recording_worker_sha256="1a" * 32)
            release = CONFIG["verifiedRelease"]
            with patch.object(PROOF, "verified_release", return_value=release):
                config = PROOF.configuration(args)
                self.assertEqual(config["recordingWorkerDaemonSHA256"], args.recording_worker_sha256)
                self.assertEqual(config["verifiedRelease"]["daemonSHA256"], release["daemonSHA256"])

                args.recording_worker_sha256 = release["daemonSHA256"]
                with self.assertRaisesRegex(PROOF.Rejected, "differ from the signed production daemon"):
                    PROOF.configuration(args)

    def test_t3_preflight_requires_a_pinned_recording_worker(self):
        report = PROOF.rehearsal(self.args(action="preflight"))
        self.assertEqual(report["prerequisites"]["recordingWorkerDaemon"], {
            "state": "blocked", "reason": "recording-daemon-and-digest-required",
        })
        report = PROOF.rehearsal(self.args(action="preflight", tier="T2b"))
        self.assertNotIn("recordingWorkerDaemon", report["prerequisites"])

    def test_t3_preflight_checks_the_pinned_recording_daemon_without_running_it(self):
        with tempfile.TemporaryDirectory() as directory:
            daemon = Path(directory) / "hostwrightd"
            header = bytes.fromhex("cffaedfe0c0000010000000002000000")
            padded = header.ljust(PROOF.CHUNK - 4, b"\0")
            old_worker = padded + b"hostwright-test-recording-v1\0test-recording-runtime-ledger\0"
            relay_only = old_worker + b"stand-in-services.json\0"
            inbound = relay_only + b"recording-inbound-network-v1\0"
            readiness = inbound + b"recording-readiness-v1\0"
            gateway = readiness + b"recording-outbound-v1\0stand-in-gateway.json\0"
            payload = gateway + b"recording-rollout-v1\0recording-rollout-images.json\0"
            daemon.write_bytes(payload)
            pin = hashlib.sha256(payload).hexdigest()
            args = self.args(action="preflight", tier="T3", recording_worker_daemon=daemon, recording_worker_sha256=pin)
            with patch.object(PROOF, "command_output", side_effect=AssertionError("unexpected command")):
                report = PROOF.rehearsal(args)
                self.assertEqual(report["prerequisites"]["recordingWorkerDaemon"],
                                 {"state": "checked", "reason": "recording-daemon-verified", "sha256": pin})
                args.recording_worker_sha256 = "a" * 64
                report = PROOF.rehearsal(args)
                self.assertEqual(report["prerequisites"]["recordingWorkerDaemon"]["state"], "blocked")
            with self.assertRaisesRegex(PROOF.Rejected, "must differ from the signed production daemon"):
                PROOF.recording_worker_daemon(daemon, pin, pin)
            for invalid, error in ((header, "missing the recording runtime"), (old_worker, "missing the recording runtime"),
                                   (relay_only, "missing the recording runtime"),
                                   (inbound, "missing the recording runtime"),
                                   (readiness, "missing the recording runtime"),
                                   (gateway, "missing the recording runtime"),
                                   (b"plain script", "Mach-O executable")):
                daemon.write_bytes(invalid)
                with self.assertRaisesRegex(PROOF.Rejected, error):
                    PROOF.recording_worker_daemon(daemon, hashlib.sha256(invalid).hexdigest())

    def test_live_preflight_requires_the_approved_manifest_bytes_without_probing(self):
        with tempfile.TemporaryDirectory() as directory:
            manifest = Path(directory) / "proof.yaml"
            manifest.write_bytes(b"version: 3\nproject: proof-fixture\n")
            pin = hashlib.sha256(manifest.read_bytes()).hexdigest()
            args = self.args(
                action="preflight", tier="T4", control_node=CONTROL, worker_node=[WORKER],
                artifact=Path(directory) / "release.pkg", artifact_sha256=CONFIG["artifactSHA256"],
                release_dir=Path(directory), team_id=CONFIG["verifiedRelease"]["signerTeamIdentifier"],
                source_commit=CONFIG["verifiedRelease"]["sourceCommit"], proof_manifest_sha256=pin,
            )
            live = {**CONFIG, "mode": "live", "tier": "T4", "proofManifestSHA256": pin}
            with (
                patch.object(PROOF, "configuration", return_value=live),
                patch.object(PROOF, "command_output", side_effect=AssertionError("unexpected cluster command")),
            ):
                prerequisites = PROOF.rehearsal(args)["prerequisites"]
                self.assertEqual(prerequisites["release"]["state"], "checked")
                self.assertEqual(prerequisites.get("proofManifest"),
                                 {"state": "blocked", "reason": "proof-manifest-required"})
                args.manifest = manifest
                self.assertEqual(PROOF.rehearsal(args)["prerequisites"]["proofManifest"],
                                 {"state": "checked", "reason": "manifest-digest-verified", "sha256": pin})
                manifest.write_bytes(b"version: 3\nproject: changed\n")
                self.assertEqual(PROOF.rehearsal(args)["prerequisites"]["proofManifest"]["state"], "blocked")

    def test_preflight_verifies_manifest_offline_and_reports_missing_live_pin(self):
        with tempfile.TemporaryDirectory() as root:
            manifest = Path(root) / "hostwright.yaml"
            manifest.write_bytes(b"version: 3\nproject: proof-fixture\n")
            pin = hashlib.sha256(manifest.read_bytes()).hexdigest()
            args = self.args(action="preflight", tier="T4", manifest=manifest, control_node=CONTROL, worker_node=[WORKER])
            with patch.object(PROOF, "command_output", side_effect=AssertionError("unexpected command")):
                no_pin = PROOF.rehearsal(args)
                self.assertIn("--proof-manifest-sha256", no_pin["prerequisites"]["release"]["missingArguments"])
                self.assertEqual(no_pin["prerequisites"]["proofManifest"]["reason"], "manifest-digest-measured")
                args.proof_manifest_sha256 = pin
                self.assertEqual(PROOF.rehearsal(args)["prerequisites"]["proofManifest"],
                                 {"state": "checked", "reason": "manifest-digest-verified", "sha256": pin})
                manifest.write_bytes(b"version: 3\nproject: changed\n")
                self.assertEqual(PROOF.rehearsal(args)["prerequisites"]["proofManifest"]["state"], "blocked")

    def test_live_configuration_binds_approved_manifest_before_release_verification(self):
        with tempfile.TemporaryDirectory() as root:
            artifact = Path(root) / "release.zip"
            artifact.write_bytes(b"test release")
            args = self.args(tier="T4", artifact=artifact, artifact_sha256=hashlib.sha256(artifact.read_bytes()).hexdigest(),
                             control_node=CONTROL, worker_node=[WORKER])
            with patch.object(PROOF, "verified_release", return_value=CONFIG["verifiedRelease"]) as release:
                with self.assertRaisesRegex(PROOF.Rejected, "approved proof manifest"):
                    PROOF.configuration(args)
                release.assert_not_called()
                args.proof_manifest_sha256 = "9" * 64
                config = PROOF.configuration(args)
                self.assertEqual(config["proofManifestSHA256"], args.proof_manifest_sha256)
                args.rollout_base_manifest_sha256 = args.proof_manifest_sha256
                with self.assertRaisesRegex(PROOF.Rejected, "distinct approved S8 deployment manifest"):
                    PROOF.configuration(args)
                args.rollout_base_manifest_sha256 = "7" * 64
                config = PROOF.configuration(args)
                self.assertEqual(config["rolloutBaseManifestSHA256"], args.rollout_base_manifest_sha256)

    def test_partial_run_validates_each_capture_and_detects_credentials_without_exposing_them(self):
        with tempfile.TemporaryDirectory() as capture:
            capture = Path(capture)
            secret = b"hwjoin1.not-a-real-secret-just-a-test"
            for scenario in ("S13", "S4", "S5"):
                directory = capture / scenario
                directory.mkdir()
                (directory / "scenario.json").write_bytes(PROOF.encoded(fixture_receipt(
                    scenario, "passed", dict.fromkeys(PROOF.CHECKS[scenario], "transcript.txt"),
                    {CONTROL: {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}},
                )))
                (directory / "transcript.txt").write_bytes(secret if scenario == "S4" else b"operator capture fixture")
                (directory / "screen.mp4").write_bytes(b"recording fixture")
            args = self.args(capture=capture, control_node=CONTROL, worker_node=[WORKER], artifact=Path("artifact"),
                             artifact_sha256="a" * 64, release_dir=Path("release"), team_id="ABCDEFGHIJ",
                             source_commit=CONFIG["verifiedRelease"]["sourceCommit"])
            with patch.object(PROOF, "configuration", return_value=CONFIG):
                report = PROOF.rehearsal(args)
                self.assertEqual(PROOF.rehearsal(args, (b"disposable-test-canary",))["scenarios"]["S5"]["state"], "blocked")
            self.assertEqual(report["receiptBinding"], CONFIG)
            self.assertEqual(report["scenarios"]["S13"]["state"], "blocked")
            self.assertIn("separate refusal captures", report["scenarios"]["S13"]["message"])
            self.assertEqual(report["scenarios"]["S4"]["reason"], "capture-invalid")
            self.assertEqual(report["scenarios"]["S5"]["reason"], "capture-invalid")
            self.assertEqual(report["scenarios"]["S6"]["state"], "unproved")
            self.assertNotIn(secret, PROOF.encoded(report))

    def test_dry_run_report_binds_exact_topology_and_does_not_pass_the_scenario(self):
        preview = plain_up_preview()
        observation = PROOF.placement_dry_run(preview, CONFIG)
        self.assertEqual(observation["replicas"][0]["nodeUUID"], WORKER)
        self.assertEqual(observation["artifactSHA256"], CONFIG["artifactSHA256"])
        self.assertEqual(observation["clusterPlanSHA256"], preview["clusterPlanSHA256"])
        self.assertEqual(observation["nodePlans"], [
            {"nodeUUID": WORKER, "assignmentGeneration": 1, "nodePlanSHA256": "c" * 64}
        ])
        args = self.args(probe=True, manifest=Path("hostwright.yaml"), control_node=CONTROL, worker_node=[WORKER],
                         artifact=Path("artifact"), artifact_sha256="a" * 64, release_dir=Path("release"), team_id="ABCDEFGHIJ",
                         source_commit=CONFIG["verifiedRelease"]["sourceCommit"])
        with patch.object(PROOF, "configuration", return_value=CONFIG), \
             patch.object(PROOF, "verified_control_cli", return_value="/verified/hostwright"), \
             patch.object(PROOF, "observe_s1", return_value=PROOF.readiness_report(roster(), VERSION, CONFIG)), \
             patch.object(PROOF, "observe_placement", return_value=observation):
            report = PROOF.rehearsal(args)
        self.assertEqual(report["prerequisites"]["placementDryRun"]["observation"], observation)
        self.assertEqual(report["scenarios"]["S1"]["reason"], "clean-install-and-operator-evidence-required")
        self.assertEqual(report["scenarios"]["S2"]["reason"], "confirmed-deployment-evidence-required")
        preview["placement"]["replicas"][0]["nodeUUID"] = "aaaabbbb-cccc-dddd-eeee-ffff00001111"
        with self.assertRaisesRegex(PROOF.Rejected, "invalid replica placement"):
            PROOF.placement_dry_run(preview, CONFIG)

    def test_dry_run_requires_exact_worker_plans_and_copies_the_daemon_digest(self):
        second_worker = "680454fe-37c5-40b4-89d3-3e61d816943c"
        topology = dict(CONFIG, workerNodeUUIDs=[WORKER, second_worker])
        valid = plain_up_preview()
        self.assertEqual(PROOF.placement_dry_run(valid, topology)["clusterPlanSHA256"], valid["clusterPlanSHA256"])
        cases = [
            ("shape", dict(valid, kind="cluster.lifecycle.preview")),
            ("execution outcome", {
                "operationUUID": valid["operationUUID"], "clusterPlanSHA256": valid["clusterPlanSHA256"], "nodes": [],
            }),
            ("digest", dict(valid, clusterPlanSHA256="invented")),
            ("missing plan", dict(valid, nodePlans=[])),
            ("foreign plan", dict(valid, nodePlans=[dict(valid["nodePlans"][0], nodeUUID=CONTROL)])),
            ("different worker", dict(valid, nodePlans=[dict(valid["nodePlans"][0], nodeUUID=second_worker)])),
            ("duplicate worker", dict(valid, nodePlans=valid["nodePlans"] * 2)),
            ("bad generation", dict(valid, nodePlans=[dict(valid["nodePlans"][0], assignmentGeneration=True)])),
            ("bad node digest", dict(valid, nodePlans=[dict(valid["nodePlans"][0], nodePlanSHA256="incorrect")])),
        ]
        for name, preview in cases:
            with self.subTest(name=name), self.assertRaises(PROOF.Rejected):
                PROOF.placement_dry_run(preview, topology)

    def test_s2_probe_passes_the_manifest_pin_to_the_authenticated_preview(self):
        with tempfile.TemporaryDirectory() as temporary:
            manifest = Path(temporary) / "hostwright.yaml"
            manifest.write_text("version: 3\nproject: proof-fixture\n")
            preview = plain_up_preview()
            with patch.object(PROOF, "command_output", return_value=PROOF.encoded(preview)) as output:
                observed = PROOF.observe_placement("hostwright", manifest, CONFIG)
            output.assert_called_once_with(
                ["hostwright", "up", str(manifest.resolve()), "--cluster", "--dry-run", "--json",
                 "--manifest-sha256", hashlib.sha256(manifest.read_bytes()).hexdigest()],
                timeout=90, label="hostwright up --dry-run",
            )
            self.assertEqual(observed["clusterPlanSHA256"], preview["clusterPlanSHA256"])


class CommandCaptureTests(unittest.TestCase):
    def test_missing_receipt_reports_only_recognized_error_identity(self):
        error = {"kind": "error", "exitCode": 72, "code": "HW-STORAGE-003", "message": "private volume"}
        for allowed in ((0,), (0, 72)):
            with self.assertRaises(PROOF.Rejected) as failure:
                PROOF.command_result(
                    [sys.executable, "-c", "import sys; print(sys.argv[1], file=sys.stderr); sys.exit(72)",
                     json.dumps(error)], timeout=5, label="up", exit_codes=allowed)
            self.assertEqual(str(failure.exception), "up did not pass (exit 72): HW-STORAGE-003 (storage conflict)")

    def test_untrusted_error_text_never_reaches_the_recording(self):
        error = {"kind": "error", "exitCode": 72, "code": "HW-STORAGE-003"}
        for data in (b"private", b"\xff", b"[" * 4000, PROOF.encoded(dict(error, exitCode=1)),
                     PROOF.encoded(dict(error, code=["private"])), PROOF.encoded(dict(error, code="HW-PRIVATE-999")),
                     PROOF.encoded(error) + b" " * PROOF.DIAGNOSTIC_LIMIT,
                     b'{"kind":"error","exitCode":72,"code":"private","code":"HW-STORAGE-003"}'):
            self.assertEqual(PROOF.command_failure("up", 72, data), "up did not pass (exit 72)")

    def test_noisy_stderr_does_not_block_or_replace_a_receipt(self):
        script = "import sys; sys.stderr.write('x' * 1000000); print('receipt'); sys.exit(72)"
        result = PROOF.command_result([sys.executable, "-c", script], timeout=5, label="up",
                                      exit_codes=(0, 72), output_limit=8)
        self.assertEqual(result, (72, b"receipt\n"))

    def test_expected_stderr_is_still_the_only_selected_stream(self):
        script = "import sys; print('ignore'); print('refused', file=sys.stderr); sys.exit(71)"
        result = PROOF.command_result([sys.executable, "-c", script], timeout=5, label="preview",
                                      exit_codes=(71,), standard_error=True)
        self.assertEqual(result, (71, b"refused\n"))

    def test_command_output_is_bounded_while_the_child_runs(self):
        with patch.object(PROOF, "TEXT_LIMIT", 16):
            status, data = PROOF.command_result(
                [sys.executable, "-c", "print('a' * 15)"], timeout=5, label="test command", exit_codes=(0,),
            )
            self.assertEqual((status, data), (0, b"a" * 15 + b"\n"))
            with self.assertRaisesRegex(PROOF.Rejected, "output has an invalid size"):
                PROOF.command_result(
                    [sys.executable, "-c", "import sys, time; sys.stdout.write('b' * 17); sys.stdout.flush(); time.sleep(30)"],
                    timeout=5, label="test command", exit_codes=(0,),
                )

    def test_command_times_out_without_echoing_output_or_arguments(self):
        with self.assertRaisesRegex(PROOF.Rejected, "^could not run test command$"):
            PROOF.command_result(
                [sys.executable, "-c", "import time; print('private probe line', flush=True); time.sleep(30)"],
                timeout=0.5, label="test command", exit_codes=(0,),
            )

    def test_timeout_terminates_a_child_that_retained_command_output(self):
        with tempfile.TemporaryDirectory() as directory:
            started = Path(directory) / "started"
            survived = Path(directory) / "survived"
            descendant = (
                "import sys, time; from pathlib import Path; "
                "Path(sys.argv[1]).touch(); time.sleep(1.5); Path(sys.argv[2]).touch()"
            )
            launcher = (
                "import subprocess, sys; "
                "subprocess.Popen([sys.executable, '-c', *sys.argv[1:]])"
            )
            with self.assertRaisesRegex(PROOF.Rejected, "^could not run test command$"):
                PROOF.command_result(
                    [sys.executable, "-c", launcher, descendant, str(started), str(survived)],
                    timeout=1, label="test command", exit_codes=(0,),
                )
            self.assertTrue(started.is_file())
            time.sleep(1.5)
            self.assertFalse(survived.exists())


class CleanupInventoryTests(unittest.TestCase):
    workloads = {"S2": {"projectUUID": CONTROL}, "S14": {"projectUUID": WORKER}}

    def test_residual_stopped_workload_dns_or_network_fails_without_exposing_configuration(self):
        for kind in ("container", "project-dns", "network"):
            with self.subTest(kind=kind):
                network = kind == "network"
                labels = {"dev.hostwright.project-uuid": WORKER.upper(), "dev.hostwright.resource-kind": kind}
                row = {"id": "private-name", "status": {"state": "stopped"},
                       "configuration": {"name" if network else "id": "private-name", "labels": labels,
                                         "environment": ["PRIVATE=never-print"]}}
                outputs = [b"[]", PROOF.encoded([row])] if network else [PROOF.encoded([row])]
                with patch.object(PROOF, "command_output", side_effect=outputs):
                    with self.assertRaisesRegex(PROOF.Rejected, "S14 still owns") as error:
                        PROOF.check_local_cleanup_inventory(self.workloads)
                self.assertNotIn("private-name", str(error.exception))
                self.assertNotIn("never-print", str(error.exception))

    def test_generated_identifiers_without_ownership_cannot_pass_cleanup(self):
        for network, name in ((False, "hostwright-v2-project-web-" + "a" * 32),
                              (False, "hostwright-v2-a-b-" + "0" * 32),
                              (True, "hw-" + "b" * 32)):
            row = {"id": name, "configuration": {"name" if network else "id": name,
                                                 "labels": {"example.org/tag": "unrelated"}}}
            outputs = [b"[]", PROOF.encoded([row])] if network else [PROOF.encoded([row]), b"[]"]
            with self.subTest(name=name), patch.object(PROOF, "command_output", side_effect=outputs):
                with self.assertRaisesRegex(PROOF.Rejected, "unattributed") as failure:
                    PROOF.check_local_cleanup_inventory(self.workloads)
                self.assertNotIn(name, str(failure.exception))

    def test_ordinary_unmanaged_resources_with_similar_prefixes_remain_out_of_scope(self):
        containers = [{"id": name, "configuration": {"id": name, "labels": {}}}
                      for name in ("hostwright-v2-demo", "hostwright-v2-a-b-" + "a" * 31)]
        networks = [{"id": name, "configuration": {"name": name, "labels": {}}}
                    for name in ("default", "hw-staging", "hw-" + "a" * 33)]
        with patch.object(PROOF, "command_output", side_effect=[PROOF.encoded(containers), PROOF.encoded(networks)]):
            result = PROOF.check_local_cleanup_inventory(self.workloads)
        self.assertEqual(result["matchingContainers"], 0)
        self.assertEqual(result["matchingNetworks"], 0)

    def test_ambiguous_unattributed_or_unavailable_inventory_cannot_pass(self):
        item = {"id": "id", "configuration": {"id": "id", "labels": {}}}
        for data in (b"not-json", b"{}", b'[{"id":"a","id":"b"}]', PROOF.encoded([item, item]),
                     PROOF.encoded([{"id": "other", "configuration": item["configuration"]}]),
                     PROOF.encoded([{"id": "id", "configuration": {"id": "id"}}]),
                     PROOF.encoded([{"id": "id", "configuration": {"id": "id", "labels": {
                         "dev.hostwright.managed": "true"}}}])):
            with self.subTest(data=data), patch.object(PROOF, "command_output", return_value=data):
                with self.assertRaises(PROOF.Rejected):
                    PROOF.check_local_cleanup_inventory(self.workloads)
        with patch.object(PROOF, "command_output", side_effect=[b"[]", PROOF.Rejected("unavailable")]):
            with self.assertRaisesRegex(PROOF.Rejected, "unavailable"):
                PROOF.check_local_cleanup_inventory(self.workloads)


class WorkloadOperationTests(unittest.TestCase):
    def setUp(self):
        self.preview = plain_up_preview()
        self.project = self.preview["placement"]["projectUUID"].lower()
        self.operation = self.preview["operationUUID"].lower()
        self.plan = self.preview["clusterPlanSHA256"]
        self.result = {
            "operationUUID": self.preview["operationUUID"], "projectUUID": self.project, "clusterPlanSHA256": self.plan,
            "nodes": [{"nodeUUID": WORKER.upper(), "outcome": {"status": "executed"}}],
        }
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.manifest = Path(directory.name) / "hostwright.yaml"
        self.manifest.write_text("version: 3\nproject: proof-fixture\n")
        self.command = ["hostwright", "down", str(self.manifest.resolve()), "--timeout", "30", "--parallelism", "1", "--json", "--cluster",
                        "--manifest-sha256", hashlib.sha256(self.manifest.read_bytes()).hexdigest()]
        self.verify_cli_on_disk = PROOF.verified_control_cli
        prechecked_cli = patch.object(PROOF, "verified_control_cli")
        prechecked_cli.start()
        self.addCleanup(prechecked_cli.stop)

    def run_operation(self, replies, *, confirmation=None, operation=None, exit_codes=None, action="teardown"):
        if exit_codes is None:
            exit_codes = [0] * len(replies)
        command_replies = [(code, PROOF.encoded(reply)) for code, reply in zip(exit_codes, replies, strict=True)]
        with (patch.object(PROOF, "command_output", return_value=VERSION.encode()),
              patch.object(PROOF, "command_result", side_effect=command_replies) as output):
            self.output = output
            return PROOF.workload_operation("hostwright", self.manifest, CONFIG, self.project, confirmation, operation, action)

    def test_replaced_cli_cannot_confirm_a_preview(self):
        executable = self.manifest.parent / "hostwright"
        verified = f"#!/bin/sh\nprintf '%s\\n' '{VERSION}'\n".encode()
        executable.write_bytes(verified)
        executable.chmod(0o700)
        release = {**CONFIG["verifiedRelease"], "controlCLISHA256": hashlib.sha256(verified).hexdigest()}
        config = {**CONFIG, "verifiedRelease": release}
        for action in ("deploy", "teardown"):
            executable.write_bytes(verified)
            cli = self.verify_cli_on_disk(str(executable), config)

            def preview_then_replace(arguments, **_):
                self.assertEqual(arguments[-1], "--dry-run")
                executable.write_bytes(verified + b"# another build of the same version\n")
                return 0, PROOF.encoded(self.preview)

            with (self.subTest(action=action),
                  patch.object(PROOF, "verified_control_cli", self.verify_cli_on_disk),
                  patch.object(PROOF, "command_output", return_value=VERSION.encode()),
                  patch.object(PROOF, "command_result", side_effect=preview_then_replace) as execute,
                  self.assertRaisesRegex(PROOF.Rejected, "control CLI bytes differ from the verified release")):
                PROOF.workload_operation(cli, self.manifest, config, self.project, self.plan, self.operation, action)
            self.assertEqual(execute.call_count, 1)

        executable.write_bytes(verified)

        def confirm_then_replace(arguments, **_):
            if arguments[-1] == "--dry-run":
                return 0, PROOF.encoded(self.preview)
            self.assertEqual(arguments[-2:], ["--confirm-plan", self.plan])
            executable.write_bytes(verified + b"# replaced during confirmation\n")
            return 0, PROOF.encoded(self.result)

        with (patch.object(PROOF, "verified_control_cli", self.verify_cli_on_disk),
              patch.object(PROOF, "command_output", return_value=VERSION.encode()),
              patch.object(PROOF, "command_result", side_effect=confirm_then_replace) as execute,
              self.assertRaisesRegex(PROOF.Rejected, "control CLI bytes differ from the verified release")):
            PROOF.workload_operation(cli, self.manifest, config, self.project, self.plan, self.operation, "teardown")
        self.assertEqual(execute.call_count, 2)

    def test_control_observation_refuses_an_executable_that_changes_during_capture(self):
        executable = self.manifest.parent / "hostwright"
        original = f"#!/bin/sh\nprintf '%s\\n' '{VERSION}'\n".encode()
        executable.write_bytes(original)
        executable.chmod(0o700)
        config = {**CONFIG, "verifiedRelease": {
            **CONFIG["verifiedRelease"], "controlCLISHA256": hashlib.sha256(original).hexdigest(),
        }}
        report = {"kind": "observed"}

        def read(cli):
            self.assertEqual(Path(cli), executable.resolve())
            result = subprocess.run([cli, "--version"], capture_output=True, check=True, timeout=5)
            self.assertEqual(result.stdout.decode().strip(), VERSION)
            return report

        def read_then_change(cli):
            observed = read(cli)
            executable.write_bytes(original + b"# different binary with the same version output\n")
            return observed

        with patch.object(PROOF, "verified_control_cli", self.verify_cli_on_disk):
            self.assertEqual(PROOF.capture_control_observation(str(executable), config, read), report)
            with self.assertRaisesRegex(PROOF.Rejected, "control CLI bytes differ from the verified release"):
                PROOF.capture_control_observation(str(executable), config, read_then_change)

    def test_teardown_previews_and_confirms_only_the_exact_operation(self):
        preview = self.run_operation([self.preview])
        self.assertEqual(preview["disposition"], "preview")
        self.assertEqual(preview["receiptBinding"], CONFIG)
        self.assertEqual(self.output.call_count, 1)
        self.assertEqual(self.output.call_args.args[0], self.command + ["--dry-run"])

        completed = self.run_operation([self.preview, self.result], confirmation=self.plan, operation=self.operation)
        self.assertEqual(completed["disposition"], "completed")
        self.assertEqual(completed["nodes"], [{"nodeUUID": WORKER, "status": "executed"}])
        self.assertEqual(self.output.call_args.args[0], self.command + ["--confirm-plan", self.plan])
        self.assertEqual([call.kwargs["timeout"] for call in self.output.call_args_list], [120, 315])

        for confirmation, operation in (("f" * 64, self.operation), (self.plan, WORKER)):
            with self.subTest(confirmation=confirmation, operation=operation), self.assertRaisesRegex(PROOF.Rejected, "preview changed"):
                self.run_operation([self.preview], confirmation=confirmation, operation=operation)
            self.assertEqual(self.output.call_count, 1)

    def test_restart_deploy_uses_its_own_pin_and_keeps_the_common_release_binding(self):
        restart_pin = hashlib.sha256(self.manifest.read_bytes()).hexdigest()
        config = {**CONFIG, "proofManifestSHA256": "9" * 64, "restartManifestSHA256": restart_pin}
        with (patch.object(PROOF, "command_output", return_value=VERSION.encode()) as version,
              patch.object(PROOF, "command_result", return_value=(0, PROOF.encoded(self.preview))) as command):
            with self.assertRaisesRegex(PROOF.Rejected, "does not match the expected digest"):
                PROOF.workload_operation("hostwright", self.manifest, config, self.project, None, None, "deploy")
            version.assert_not_called()
            command.assert_not_called()
            report = PROOF.workload_operation("hostwright", self.manifest, config, self.project, None, None, "deploy", restart=True)
            self.assertEqual(report["receiptBinding"], config)
            self.assertEqual(report["manifestSHA256"], restart_pin)
            self.assertEqual(PROOF.parse_deployment_preview(report, config, "S11")["projectUUID"], self.project)
            self.assertEqual(command.call_count, 1)
            self.assertNotIn("--runtime-provider", command.call_args.args[0])
            command.side_effect = [(0, PROOF.encoded(self.preview)), (0, PROOF.encoded(self.result))]
            completed = PROOF.workload_operation("hostwright", self.manifest, config, self.project, self.plan, self.operation,
                                                "deploy", restart=True)
            self.assertEqual(completed["manifestSHA256"], restart_pin)
            self.assertEqual(completed["disposition"], "completed")
            self.assertEqual(command.call_args.args[0][-2:], ["--confirm-plan", self.plan])
            self.assertEqual(command.call_args.kwargs["timeout"], 315)
            self.manifest.write_text("version: 3\nproject: changed\n")
            with self.assertRaisesRegex(PROOF.Rejected, "does not match the expected digest"):
                PROOF.workload_operation("hostwright", self.manifest, config, self.project, self.plan, self.operation,
                                        "deploy", restart=True)
            self.assertEqual(command.call_count, 3)

    def test_live_rollout_deploy_binds_its_own_manifest_and_uses_the_native_provider(self):
        self.check_rollout_provider("T4", "live")

    def test_recording_rollout_uses_the_same_provider_for_preview_and_confirmation(self):
        self.check_rollout_provider("T3", "rehearsal")

    def check_rollout_provider(self, tier, mode):
        rollout_pin = hashlib.sha256(self.manifest.read_bytes()).hexdigest()
        config = {**CONFIG, "tier": tier, "mode": mode, "proofManifestSHA256": "9" * 64,
                  "restartManifestSHA256": "8" * 64, "rolloutBaseManifestSHA256": rollout_pin}
        rollout_preview = copy.deepcopy(self.preview)
        rollout_preview["placement"]["replicas"].append({
            "serviceName": "web", "replicaIndex": 1, "nodeUUID": CONTROL.upper(), "epoch": 1,
        })
        rollout_preview["nodePlans"].append({
            "nodeUUID": CONTROL.upper(), "assignmentGeneration": 1, "nodePlanSHA256": "d" * 64,
        })
        rollout_result = {**self.result, "nodes": [*self.result["nodes"],
            {"nodeUUID": CONTROL.upper(), "outcome": {"status": "executed"}}]}
        replies = [(0, PROOF.encoded(value)) for value in (self.preview, rollout_preview, rollout_preview, rollout_result)]
        with (patch.object(PROOF, "command_output", return_value=VERSION.encode()) as version,
              patch.object(PROOF, "command_result", side_effect=replies) as command):
            with self.assertRaisesRegex(PROOF.Rejected, "does not match the expected digest"):
                PROOF.workload_operation("hostwright", self.manifest, config, self.project, None, None, "deploy")
            version.assert_not_called()
            command.assert_not_called()
            with self.assertRaisesRegex(PROOF.Rejected, "two web replicas on distinct"):
                PROOF.workload_operation("hostwright", self.manifest, config, self.project, self.plan, self.operation,
                                         "deploy", rollout=True)
            command.assert_called_once()
            self.assertEqual(command.call_args.args[0][-1], "--dry-run")
            preview = PROOF.workload_operation("hostwright", self.manifest, config, self.project, None, None, "deploy", rollout=True)
            completed = PROOF.workload_operation("hostwright", self.manifest, config, self.project, self.plan, self.operation,
                                                 "deploy", rollout=True)
            self.manifest.write_text("version: 3\nproject: changed\n")
            with self.assertRaisesRegex(PROOF.Rejected, "does not match the expected digest"):
                PROOF.workload_operation("hostwright", self.manifest, config, self.project, None, None, "deploy", rollout=True)
        self.assertEqual(command.call_count, 4)
        self.assertTrue(all("--runtime-provider" in call.args[0] and "containerization" in call.args[0]
                            for call in command.call_args_list))
        self.assertEqual(preview["manifestSHA256"], rollout_pin)
        self.assertEqual(completed["manifestSHA256"], rollout_pin)
        plan = PROOF.parse_deployment_preview(preview, config, "S8")
        self.assertEqual(PROOF.require_deployment_outcomes(completed, plan, config, "S8"),
                         {CONTROL: "executed", WORKER: "executed"})
        with self.assertRaisesRegex(PROOF.Rejected, "preview differs"):
            PROOF.parse_deployment_preview({**preview, "manifestSHA256": "9" * 64}, config, "S8")
        with self.assertRaisesRegex(PROOF.Rejected, "completion must match"):
            PROOF.require_deployment_outcomes({**completed, "manifestSHA256": "8" * 64}, plan, config, "S8")

    def test_live_restart_deploy_explicitly_selects_the_native_provider(self):
        restart_pin = hashlib.sha256(self.manifest.read_bytes()).hexdigest()
        config = {**CONFIG, "tier": "T4", "mode": "live", "proofManifestSHA256": "9" * 64,
                  "restartManifestSHA256": restart_pin}
        replies = [(0, PROOF.encoded(self.preview)), (0, PROOF.encoded(self.result))]
        with (patch.object(PROOF, "command_output", return_value=VERSION.encode()),
              patch.object(PROOF, "command_result", side_effect=replies) as command):
            result = PROOF.workload_operation("hostwright", self.manifest, config, self.project, self.plan, self.operation,
                                             "deploy", restart=True)
        self.assertEqual(result["disposition"], "completed")
        preview, confirm = [call.args[0] for call in command.call_args_list]
        self.assertEqual(preview[-3:], ["--runtime-provider", "containerization", "--dry-run"])
        self.assertEqual(confirm[-4:], ["--runtime-provider", "containerization", "--confirm-plan", self.plan])

    def test_remove_requires_exact_down_and_preserves_verified_nodes_across_retry(self):
        capture = self.manifest.parent / "capture"
        (capture / "S2").mkdir(parents=True)
        deployment = {"projectUUID": self.project, "operationUUID": str(uuid.UUID(int=601)),
                      "nodePlans": [{"nodeUUID": node} for node in (CONTROL, WORKER)]}
        down = {"schemaVersion": 1, "kind": "hostwright-cluster-teardown", "receiptBinding": CONFIG,
                "projectUUID": self.project, "operationUUID": self.operation, "clusterPlanSHA256": self.plan,
                "disposition": "completed", "nodes": [{"nodeUUID": node, "status": "executed"} for node in (CONTROL, WORKER)]}
        path = capture / "S2" / PROOF.S2_TEARDOWN
        rm = {"projectUUID": self.project.upper(), "operationUUID": str(uuid.UUID(int=602)), "clusterPlanSHA256": "f" * 64,
              "downOperationUUID": self.operation.upper(), "downPlanSHA256": self.plan, "completedNodes": [],
              "nodePlans": [{"nodeUUID": node.upper(), "assignmentGeneration": 3, "nodePlanSHA256": "c" * 64}
                            for node in (WORKER, CONTROL)]}
        planned_operation, planned_digest = rm["operationUUID"], rm["clusterPlanSHA256"]
        command = ["hostwright", "rm", *self.command[2:]]

        def remove(confirmation=None, operation=None):
            return PROOF.remove_proof_workload("hostwright", self.manifest, capture, CONFIG, self.project, confirmation, operation)

        with patch.object(PROOF, "captured_s2_plan", return_value=deployment):
            path.write_bytes(PROOF.encoded(down))
            with patch.object(PROOF, "command_output", side_effect=[VERSION.encode(), PROOF.encoded(rm)]) as output:
                self.assertEqual(remove()["disposition"], "preview")
                self.assertEqual(output.call_args.args[0], command + ["--dry-run"])
            partial = {**rm, "completedNodes": [CONTROL.upper()]}
            final = {**rm, "completedNodes": [CONTROL.upper(), WORKER.upper()]}
            original = self.manifest.read_bytes()
            verifications = 0

            def verify_cli(executable, _):
                nonlocal verifications
                verifications += 1
                if verifications == 2:
                    self.manifest.write_bytes(original + b"# changed after preview\n")
                return executable

            try:
                with (patch.object(PROOF, "verified_control_cli", side_effect=verify_cli),
                      patch.object(PROOF, "command_output", side_effect=[VERSION.encode(), PROOF.encoded(rm)]),
                      patch.object(PROOF, "command_result", return_value=(0, PROOF.encoded(final))) as confirm,
                      self.assertRaisesRegex(PROOF.Rejected, "manifest does not match the expected digest")):
                    remove(planned_digest, planned_operation)
                confirm.assert_not_called()
            finally:
                self.manifest.write_bytes(original)
            for preview, status, result, expected in ((rm, 72, partial, "incomplete"), (partial, 0, final, "completed")):
                with (patch.object(PROOF, "command_output", side_effect=[VERSION.encode(), PROOF.encoded(preview)]),
                      patch.object(PROOF, "command_result", return_value=(status, PROOF.encoded(result))) as confirm):
                    report = remove(planned_digest, planned_operation)
                    self.assertEqual(report["disposition"], expected)
                    self.assertEqual(confirm.call_args.args[0], command + ["--confirm-plan", planned_digest])
                    self.assertEqual(confirm.call_args.kwargs["timeout"], 315)
            PROOF.validate_proof_removal(report, down, deployment, CONFIG)
            with (patch.object(PROOF, "command_output", side_effect=[VERSION.encode(), PROOF.encoded(partial)]),
                  patch.object(PROOF, "command_result", return_value=(72, PROOF.encoded({**rm, "completedNodes": [WORKER]})))):
                with self.assertRaisesRegex(PROOF.Rejected, "lost a verified node"):
                    remove(planned_digest, planned_operation)
            with (patch.object(PROOF, "command_output", side_effect=[VERSION.encode(), PROOF.encoded({**rm, "downPlanSHA256": "a" * 64})]),
                  patch.object(PROOF, "command_result", side_effect=AssertionError("unexpected confirmation"))):
                with self.assertRaisesRegex(PROOF.Rejected, "verified Down operation and plan"):
                    remove(planned_digest, planned_operation)
            executable = self.manifest.parent / "hostwright"
            verified = f"#!/bin/sh\nprintf '%s\\n' '{VERSION}'\n".encode()
            executable.write_bytes(verified)
            executable.chmod(0o700)
            release = {**CONFIG["verifiedRelease"], "controlCLISHA256": hashlib.sha256(verified).hexdigest()}
            config = {**CONFIG, "verifiedRelease": release}
            path.write_bytes(PROOF.encoded({**down, "receiptBinding": config}))

            def removal_preview_then_replace(arguments, **_):
                if arguments[-1] == "--version":
                    return VERSION.encode()
                self.assertEqual(arguments[-1], "--dry-run")
                executable.write_bytes(verified + b"# another build of the same version\n")
                return PROOF.encoded(partial)

            with (patch.object(PROOF, "verified_control_cli", self.verify_cli_on_disk),
                  patch.object(PROOF, "command_output", side_effect=removal_preview_then_replace),
                  patch.object(PROOF, "command_result") as confirm,
                  self.assertRaisesRegex(PROOF.Rejected, "control CLI bytes differ from the verified release")):
                PROOF.remove_proof_workload(str(executable), self.manifest, capture, config,
                                           self.project, planned_digest, planned_operation)
            confirm.assert_not_called()
            path.write_bytes(PROOF.encoded({**down, "disposition": "incomplete"}))
            with patch.object(PROOF, "command_output", side_effect=AssertionError("unexpected command")):
                with self.assertRaisesRegex(PROOF.Rejected, "verified Down receipt"):
                    remove(planned_digest, planned_operation)

    def test_remove_restart_uses_exact_recovered_deployment_and_its_pinned_down(self):
        pin = hashlib.sha256(self.manifest.read_bytes()).hexdigest()
        config = {**CONFIG, "proofManifestSHA256": "8" * 64, "restartManifestSHA256": pin}
        capture = self.manifest.parent / "capture"
        restart = capture / "S11"
        restart.mkdir(parents=True)
        with (patch.object(PROOF, "command_output", return_value=VERSION.encode()),
              patch.object(PROOF, "command_result", side_effect=[(0, PROOF.encoded(self.preview))] * 2
                           + [(0, PROOF.encoded(self.result))])):
            preview = PROOF.workload_operation("hostwright", self.manifest, config, self.project, None, None, "deploy", restart=True)
            recovered = PROOF.workload_operation("hostwright", self.manifest, config, self.project, self.plan,
                                                 self.operation, "deploy", restart=True)
        (restart / PROOF.S11_PREVIEW).write_bytes(PROOF.encoded(preview))
        recovered_path = restart / PROOF.S11_RECOVERED
        recovered_path.write_bytes(PROOF.encoded(recovered))
        down_id, remove_id = (str(uuid.UUID(int=number)) for number in (701, 702))
        down = {"schemaVersion": 1, "kind": "hostwright-cluster-teardown", "receiptBinding": config,
                "projectUUID": self.project, "operationUUID": down_id, "clusterPlanSHA256": "a" * 64,
                "manifestSHA256": pin, "disposition": "completed", "nodes": [{"nodeUUID": WORKER, "status": "executed"}]}
        down_path = restart / PROOF.S2_TEARDOWN
        down_path.write_bytes(PROOF.encoded(down))
        rm = {"projectUUID": self.project, "operationUUID": remove_id, "clusterPlanSHA256": "b" * 64,
              "downOperationUUID": down_id, "downPlanSHA256": down["clusterPlanSHA256"], "completedNodes": [],
              "nodePlans": [{"nodeUUID": WORKER, "assignmentGeneration": 3, "nodePlanSHA256": "c" * 64}]}

        def remove():
            return PROOF.remove_proof_workload("hostwright", self.manifest, capture, config, self.project,
                                              rm["clusterPlanSHA256"], remove_id, restart=True)

        with (patch.object(PROOF, "command_output", side_effect=[VERSION.encode(), PROOF.encoded(rm)]),
              patch.object(PROOF, "command_result", return_value=(0, PROOF.encoded({**rm, "completedNodes": [WORKER]}))) as confirm):
            report = remove()
        self.assertEqual(confirm.call_args.args[0], ["hostwright", "rm", *self.command[2:], "--confirm-plan", rm["clusterPlanSHA256"]])
        plan = PROOF.parse_deployment_preview(preview, config, "S11")
        PROOF.validate_proof_removal(report, down, plan, config, pin)
        with self.assertRaisesRegex(PROOF.Rejected, "completion on the declared release"):
            PROOF.validate_proof_removal({**report, "manifestSHA256": "8" * 64}, down, plan, config, pin)

        with patch.object(PROOF, "command_output") as output:
            down_path.write_bytes(PROOF.encoded({**down, "manifestSHA256": "8" * 64}))
            with self.assertRaisesRegex(PROOF.Rejected, "verified Down receipt"):
                remove()
            down_path.write_bytes(PROOF.encoded(down))
            recovered_path.write_bytes(PROOF.encoded({**recovered, "operationUUID": str(uuid.UUID(int=703))}))
            with self.assertRaisesRegex(PROOF.Rejected, "completion must match the exact preview"):
                remove()
            output.assert_not_called()

    def test_s4_preview_and_cleanup_select_the_pinned_ingress_project(self):
        pin = hashlib.sha256(self.manifest.read_bytes()).hexdigest()
        config = {**CONFIG, "proofManifestSHA256": "8" * 64, "ingressManifestSHA256": pin}
        preview = copy.deepcopy(self.preview)
        preview["placement"]["replicas"][0]["serviceName"] = "web"
        preview["placement"]["replicas"].append({"serviceName": "control-anchor", "replicaIndex": 0, "nodeUUID": CONTROL, "epoch": 1})
        preview["nodePlans"].append({"nodeUUID": CONTROL, "assignmentGeneration": 1, "nodePlanSHA256": "b" * 64})
        result = {**self.result, "nodes": [*self.result["nodes"], {"nodeUUID": CONTROL, "outcome": {"status": "executed"}}]}
        incomplete = copy.deepcopy(result)
        incomplete["nodes"][0]["outcome"]["status"] = "unreachable"
        replies = [(0, PROOF.encoded(preview)), (0, PROOF.encoded(preview)), (72, PROOF.encoded(incomplete))]
        with (patch.object(PROOF, "command_output", return_value=VERSION.encode()),
              patch.object(PROOF, "command_result", side_effect=replies),
              patch.object(PROOF.time, "time_ns", side_effect=[1_000_000, 2_000_000])):
            reviewed = PROOF.workload_operation("hostwright", self.manifest, config, None, None, None, "deploy", ingress=True)
            deployed = PROOF.workload_operation("hostwright", self.manifest, config, self.project, self.plan,
                                                self.operation, "deploy", ingress=True)
        self.assertEqual(deployed["disposition"], "incomplete")
        with self.assertRaisesRegex(PROOF.Rejected, "requires a completed ingress deployment"):
            PROOF.s4_deployment(reviewed, deployed, config)
        capture = self.manifest.parent / "capture"
        ingress = capture / "S4"
        ingress.mkdir(parents=True)
        (ingress / PROOF.S4_PREVIEW).write_bytes(PROOF.encoded(reviewed))
        (ingress / PROOF.S4_DEPLOYMENT).write_bytes(PROOF.encoded(deployed))
        down_id = str(uuid.UUID(int=401))
        down = {**result, "operationUUID": down_id, "clusterPlanSHA256": "c" * 64}
        with (patch.object(PROOF, "command_result") as dispatch,
              self.assertRaisesRegex(PROOF.Rejected, "requires the saved ingress deployment receipts")):
            PROOF.workload_operation("hostwright", self.manifest, config, self.project, None, None, "teardown", ingress=True)
        dispatch.assert_not_called()
        with (patch.object(PROOF, "command_output", return_value=VERSION.encode()),
              patch.object(PROOF, "command_result", return_value=(0, PROOF.encoded(down))),
              patch.object(PROOF.time, "time_ns", side_effect=[3_000_000, 4_000_000])):
            stopped = PROOF.workload_operation("hostwright", self.manifest, config, self.project, "c" * 64, down_id,
                                               "teardown", ingress=True, capture=capture)
        (ingress / PROOF.S2_TEARDOWN).write_bytes(PROOF.encoded(stopped))
        removal = {"projectUUID": self.project, "operationUUID": str(uuid.UUID(int=402)), "clusterPlanSHA256": "d" * 64,
                   "downOperationUUID": down_id, "downPlanSHA256": "c" * 64,
                   "nodePlans": reviewed["nodePlans"], "completedNodes": []}
        with (patch.object(PROOF, "command_output", side_effect=[VERSION.encode(), PROOF.encoded(removal)]),
              patch.object(PROOF, "command_result", return_value=(0, PROOF.encoded({**removal, "completedNodes": [CONTROL, WORKER]})))):
            removed = PROOF.remove_proof_workload("hostwright", self.manifest, capture, config, self.project,
                                                 "d" * 64, removal["operationUUID"], ingress=True)
        self.assertEqual(removed["manifestSHA256"], pin)
        PROOF.validate_proof_removal(
            removed, stopped, PROOF.s4_deployment(reviewed, deployed, config, for_cleanup=True), config, pin
        )

    def test_s14_probe_is_pinned_through_deployment_measurement_and_removal(self):
        pin = hashlib.sha256(self.manifest.read_bytes()).hexdigest()
        config = {**CONFIG, "tier": "T4", "mode": "live",
                  "proofManifestSHA256": "8" * 64, "networkManifestSHA256": pin}
        preview = copy.deepcopy(self.preview)
        preview["placement"]["replicas"][0]["serviceName"] = "probe"
        preview["placement"]["replicas"].append({"serviceName": "control-anchor", "replicaIndex": 0, "nodeUUID": CONTROL, "epoch": 1})
        preview["nodePlans"].append({"nodeUUID": CONTROL, "assignmentGeneration": 1, "nodePlanSHA256": "b" * 64})
        result = {**self.result, "nodes": [*self.result["nodes"], {"nodeUUID": CONTROL, "outcome": {"status": "executed"}}]}
        replies = [(0, PROOF.encoded(value)) for value in (self.preview, preview, preview, result)]
        with (patch.object(PROOF, "command_output", return_value=VERSION.encode()),
              patch.object(PROOF, "command_result", side_effect=replies) as dispatch,
              patch.object(PROOF.time, "time_ns", side_effect=[9_000_000, 10_000_000])):
            with self.assertRaisesRegex(PROOF.Rejected, "one probe on an enrolled worker"):
                PROOF.workload_operation("hostwright", self.manifest, config, self.project, self.plan,
                                         self.operation, "deploy", network=True)
            dispatch.assert_called_once()
            reviewed = PROOF.workload_operation("hostwright", self.manifest, config, None, None, None, "deploy", network=True)
            self.assertEqual(reviewed["projectUUID"], self.project)
            self.assertEqual(dispatch.call_args.args[0][-1], "--dry-run")
            deployed = PROOF.workload_operation("hostwright", self.manifest, config, self.project, self.plan,
                                                self.operation, "deploy", network=True)
        with (patch.object(PROOF, "command_output") as executable,
              self.assertRaisesRegex(PROOF.Rejected, "requires a deployment preview and an approved manifest digest")):
            PROOF.workload_operation("hostwright", self.manifest, config, None, self.plan, self.operation, "deploy", network=True)
        executable.assert_not_called()
        with (patch.object(PROOF, "command_output") as executable,
              self.assertRaisesRegex(PROOF.Rejected, "requires a deployment preview and an approved manifest digest")):
            PROOF.workload_operation("hostwright", self.manifest, CONFIG, None, None, None, "deploy")
        executable.assert_not_called()
        self.assertEqual(deployed["manifestSHA256"], pin)
        plan = PROOF.s14_deployment(reviewed, deployed, config)
        nodes = [row["nodeUUID"] for row in plan["nodePlans"]]
        capture = self.manifest.parent / "capture"
        probe = capture / "S14"
        probe.mkdir(parents=True)
        for name, document in ((PROOF.S14_PREVIEW, reviewed), (PROOF.S14_DEPLOYMENT, deployed)):
            (probe / name).write_bytes(PROOF.encoded(document))
        down_id, removal_id = (str(uuid.UUID(int=1400 + index)) for index in (1, 2))
        down_response = {**result, "operationUUID": down_id, "clusterPlanSHA256": "c" * 64}
        for changed in ({**down_response, "nodes": [down_response["nodes"][0]]},
                        {**down_response, "operationUUID": self.operation}):
            with (patch.object(PROOF, "command_output", return_value=VERSION.encode()),
                  patch.object(PROOF, "command_result", return_value=(0, PROOF.encoded(changed))) as dispatch,
                  self.assertRaisesRegex(PROOF.Rejected, "Down preview differs from the original proof deployment")):
                PROOF.workload_operation("hostwright", self.manifest, config, self.project,
                                         down_response["clusterPlanSHA256"], down_id, "teardown", network=True, capture=capture)
            dispatch.assert_called_once()
            self.assertEqual(dispatch.call_args.args[0][-1], "--dry-run")
        with (patch.object(PROOF, "command_output") as executable,
              self.assertRaisesRegex(PROOF.Rejected, "teardown project differs from the captured proof deployment")):
            PROOF.workload_operation("hostwright", self.manifest, config, CONTROL, None, None, "teardown",
                                     network=True, capture=capture)
        executable.assert_not_called()
        replies = [(0, PROOF.encoded(down_response))] * 2
        with (patch.object(PROOF, "command_output", return_value=VERSION.encode()),
              patch.object(PROOF, "command_result", side_effect=replies),
              patch.object(PROOF.time, "time_ns", side_effect=[300_000_000, 301_000_000])):
            down = PROOF.workload_operation("hostwright", self.manifest, config, self.project,
                                            down_response["clusterPlanSHA256"], down_id, "teardown", network=True, capture=capture)
        self.assertEqual(down["operationWindow"], {"startedAtMilliseconds": 300, "finishedAtMilliseconds": 301})
        documents = {PROOF.S14_PREVIEW: reviewed, PROOF.S14_DEPLOYMENT: deployed, PROOF.S2_TEARDOWN: down}
        (probe / PROOF.S2_TEARDOWN).write_bytes(PROOF.encoded(down))
        planned = {"projectUUID": self.project, "operationUUID": removal_id, "clusterPlanSHA256": "d" * 64,
                   "downOperationUUID": down_id, "downPlanSHA256": down["clusterPlanSHA256"],
                   "nodePlans": plan["nodePlans"], "completedNodes": []}
        with (patch.object(PROOF, "command_output", side_effect=[VERSION.encode(), PROOF.encoded(planned)]),
              patch.object(PROOF, "command_result", return_value=(0, PROOF.encoded({**planned, "completedNodes": nodes}))) as confirm):
            removed = PROOF.remove_proof_workload("hostwright", self.manifest, capture, config, self.project,
                                                 planned["clusterPlanSHA256"], removal_id, network=True)
        self.assertEqual(confirm.call_args.args[0][-2:], ["--confirm-plan", planned["clusterPlanSHA256"]])
        self.assertEqual(removed["manifestSHA256"], pin)

        metrics = dict.fromkeys(("uploadBytesPerSecond", "downloadBytesPerSecond", "connectionsPerSecond"), 1)
        latency = {"samples": 1, "median": 1, "p95": 1, "maximum": 1}
        metrics.update(roundTripMilliseconds=latency, connectToGreetingMilliseconds=latency)
        measurement = {"schemaVersion": 2, "kind": "hostwright-cluster-network-measurement", "tier": config["tier"],
                       "artifactSHA256": config["artifactSHA256"], "proofManifestSHA256": config["proofManifestSHA256"],
                       "networkManifestSHA256": pin,
                       "controlNodeUUID": CONTROL, "workerNodeUUIDs": [WORKER], "probeNodeUUID": WORKER,
                       "probeInstanceSHA256": "e" * 64, "startedAtMilliseconds": 50,
                       "relayedStartedAtMilliseconds": 120, "finishedAtMilliseconds": 250,
                       "transferBytes": 64, "direct": metrics, "relayed": metrics, "relayMedianLatencyDeltaMilliseconds": 0}
        heads = {CONTROL: "6" * 64, WORKER: "7" * 64}
        node_evidence = {node: {"stateSHA256": "5" * 64, "auditHeadSHA256": head, "eventCursor": 1}
                         for node, head in heads.items()}
        receipt = fixture_receipt("S14", "passed", {"direct-and-relayed-measurements": PROOF.S14_MEASUREMENT},
                                  node_evidence, config)
        documents.update({PROOF.S14_MEASUREMENT: measurement, "scenario.json": receipt})
        members = {name: PROOF.encoded(value) for name, value in documents.items()}
        members.update({"transcript.txt": b"operator notes", "screen.mov": b"operator recording"})

        def collect(bound_config=config):
            return PROOF.collect_scenario(bound_config, "S14", set(members),
                                          lambda name: io.BytesIO(members[name.split("/")[1]]), ())

        with self.assertRaisesRegex(PROOF.Rejected, "probe deployment and cleanup"):
            collect()
        members[PROOF.S2_REMOVAL] = PROOF.encoded(removed)
        with self.assertRaisesRegex(PROOF.Rejected, "S14 requires signed control and worker audit exports"):
            collect()
        worker_plan = next(row["nodePlanSHA256"] for row in plan["nodePlans"] if row["nodeUUID"] == WORKER)

        def audit(node, beginning, times=(140, 165, 190, 215), plan_id=worker_plan, first_delay=5):
            head = {"segmentDigest": f"sha256:{heads[node]}"}
            records = [
                {"record": {"action": "operation", "subjectID": CONTROL, "target": f"cluster.node.{WORKER}",
                            "reasonCode": f"cluster.link.service-open.{phase}", "outcome": phase,
                            "requestID": str(uuid.UUID(int=1500 + index)), "operationRef": self.operation,
                            "planRef": f"sha256:{plan_id}", "payloadDigest": f"sha256:{index + 1:064x}",
                            "timestamp": (milliseconds + step * (first_delay if index == 0 else 5)) / 1_000 - 978_307_200}}
                for index, milliseconds in enumerate(times) for step, phase in enumerate((beginning, "opened"))
            ]
            return {"schemaVersion": 1, "verification": {"health": "healthy", "databaseHead": head,
                    "externalHead": head, "recordCount": len(records)}, "records": records}

        control_audit = PROOF.encoded(audit(CONTROL, "issued"))
        worker_audit = PROOF.encoded(audit(WORKER, "accepted"))
        members[PROOF.S14_CONTROL_AUDIT] = control_audit
        members[PROOF.S14_WORKER_AUDIT] = worker_audit
        with patch.object(PROOF, "verify_signed_audit") as verify_audit:
            outcome, evidence = collect()
            self.assertEqual({call.args[1] for call in verify_audit.call_args_list}, {control_audit, worker_audit})
        self.assertEqual(outcome, "passed")
        self.assertEqual(evidence[f"S14/{PROOF.S14_MEASUREMENT}"]["captureWindow"],
                         {"startedAtMilliseconds": 50, "finishedAtMilliseconds": 250})
        self.assertEqual(evidence[f"S14/{PROOF.S2_TEARDOWN}"]["workloadWindow"], {
            "startedAtMilliseconds": deployed["operationWindow"]["startedAtMilliseconds"],
            "finishedAtMilliseconds": 301,
        })
        for change, error in (
            ({"networkManifestSHA256": None}, "measurement binding mismatch"),
            ({"networkManifestSHA256": "1" * 64}, "measurement binding mismatch"),
            ({"startedAtMilliseconds": 8}, "between deployment and teardown"),
            ({"finishedAtMilliseconds": 301}, "between deployment and teardown"),
            ({"relayedStartedAtMilliseconds": 251}, "relayed capture window"),
        ):
            with self.subTest(change=change), self.assertRaisesRegex(PROOF.Rejected, error):
                members[PROOF.S14_MEASUREMENT] = PROOF.encoded({**measurement, **change})
                collect()
        members[PROOF.S14_MEASUREMENT] = PROOF.encoded(measurement)
        for worker_times, plan_id in (((140, 165, 190), worker_plan), ((140, 165, 190, 215), "f" * 64)):
            with self.subTest(times=worker_times, plan=plan_id):
                members[PROOF.S14_WORKER_AUDIT] = PROOF.encoded(audit(WORKER, "accepted", worker_times, plan_id))
                with self.assertRaisesRegex(PROOF.Rejected, "signed worker relay opens"):
                    collect()
        members[PROOF.S14_WORKER_AUDIT] = PROOF.encoded(audit(WORKER, "accepted", (80, 165, 190, 215)))
        members[PROOF.S14_CONTROL_AUDIT] = PROOF.encoded(audit(CONTROL, "issued", (80, 165, 190, 215)))
        with self.assertRaisesRegex(PROOF.Rejected, "direct measurement opened a worker relay"):
            collect()
        for times, delay, error in (
            ((90, 140, 165, 190, 215), 45, "direct measurement opened a worker relay"),
            ((130, 140, 165, 190, 215), 5, "signed worker relay opens"),
        ):
            members[PROOF.S14_WORKER_AUDIT] = PROOF.encoded(audit(WORKER, "accepted", times, first_delay=delay))
            members[PROOF.S14_CONTROL_AUDIT] = PROOF.encoded(audit(CONTROL, "issued", times, first_delay=delay))
            with (self.subTest(times=times), patch.object(PROOF, "verify_signed_audit"),
                  self.assertRaisesRegex(PROOF.Rejected, error)):
                collect()
        members[PROOF.S14_WORKER_AUDIT], members[PROOF.S14_CONTROL_AUDIT] = worker_audit, control_audit
        members[PROOF.S2_REMOVAL] = PROOF.encoded({**removed, "manifestSHA256": config["proofManifestSHA256"]})
        with self.assertRaisesRegex(PROOF.Rejected, "completion on the declared release"):
            collect()

        rehearsal = {**config, "tier": "T3", "mode": "rehearsal"}
        for name, document in {**documents, PROOF.S2_REMOVAL: removed}.items():
            if name == PROOF.S14_MEASUREMENT:
                members[name] = PROOF.encoded({**document, "tier": "T3"})
            else:
                binding = {"scenarioID": "S14", **rehearsal} if name == "scenario.json" else rehearsal
                members[name] = PROOF.encoded({**document, "receiptBinding": binding})
        del members[PROOF.S14_WORKER_AUDIT], members[PROOF.S14_CONTROL_AUDIT]
        with self.assertRaisesRegex(PROOF.Rejected, "probe exit must match the measured instance"):
            collect(rehearsal)
        members[PROOF.S14_PROBE_EXIT] = PROOF.encoded({
            "schemaVersion": 1, "kind": "hostwright-network-probe-exit", "probeNodeUUID": WORKER,
            "probeInstanceSHA256": measurement["probeInstanceSHA256"], "connectionLimit": 8,
            "acceptedConnections": 8, "completedConnections": 8, "startedAtMilliseconds": 40, "finishedAtMilliseconds": 240,
        })
        self.assertEqual(collect(rehearsal)[0], "passed")

    def test_manifest_replacement_refuses_deploy_and_teardown_before_confirmation(self):
        original = self.manifest.read_bytes()
        pin = hashlib.sha256(original).hexdigest()
        config = {**CONFIG, "proofManifestSHA256": pin}
        for action in ("deploy", "teardown"):
            with self.subTest(action=action):
                def replace_manifest(*args, **kwargs):
                    self.manifest.write_bytes(b"version: 3\nproject: replaced\n")
                    return 0, PROOF.encoded(self.preview)

                self.manifest.write_bytes(original)
                with (patch.object(PROOF, "command_output", return_value=VERSION.encode()),
                      patch.object(PROOF, "command_result", side_effect=replace_manifest) as execute):
                    with self.assertRaisesRegex(PROOF.Rejected, "manifest does not match the expected digest"):
                        PROOF.workload_operation("hostwright", self.manifest, config, self.project, self.plan, self.operation, action)
                    self.assertEqual(execute.call_count, 1)
                    self.assertEqual(execute.call_args.args[0][-1], "--dry-run")
                    with self.assertRaisesRegex(PROOF.Rejected, "manifest does not match the expected digest"):
                        PROOF.workload_operation("hostwright", self.manifest, config, self.project, None, None, action)
                    self.assertEqual(execute.call_count, 1)
                self.manifest.write_bytes(original)
                with (patch.object(PROOF, "command_output", return_value=VERSION.encode()),
                      patch.object(PROOF, "command_result", side_effect=[(0, PROOF.encoded(reply)) for reply in (self.preview, self.result)])):
                    receipt = PROOF.workload_operation("hostwright", self.manifest, config, self.project, self.plan, self.operation, action)
                    self.assertEqual(receipt["receiptBinding"]["proofManifestSHA256"], pin)

    def test_deploy_and_teardown_recheck_manifest_after_final_cli_verification(self):
        original = self.manifest.read_bytes()
        config = {**CONFIG, "proofManifestSHA256": hashlib.sha256(original).hexdigest()}
        for action in ("deploy", "teardown"):
            self.manifest.write_bytes(original)
            calls = 0

            def verify_cli(executable, _):
                nonlocal calls
                calls += 1
                if calls == 2:
                    self.manifest.write_bytes(original + b"# changed after preview\n")
                return executable

            with (self.subTest(action=action),
                  patch.object(PROOF, "verified_control_cli", side_effect=verify_cli),
                  patch.object(PROOF, "command_output", return_value=VERSION.encode()),
                  patch.object(PROOF, "command_result", return_value=(0, PROOF.encoded(self.preview))) as dispatch,
                  self.assertRaisesRegex(PROOF.Rejected, "manifest does not match the expected digest")):
                PROOF.workload_operation("hostwright", self.manifest, config,
                                         self.project, self.plan, self.operation, action)
            dispatch.assert_called_once()
            self.assertEqual(dispatch.call_args.args[0][-1], "--dry-run")

    def test_deploy_preserves_the_exact_preview_and_records_partial_worker_outcomes(self):
        command = ["hostwright", "up", *self.command[2:]]
        preview = self.run_operation([self.preview], action="deploy")
        self.assertEqual(preview["kind"], "hostwright-cluster-deployment")
        self.assertEqual(preview["nodePlans"][0]["nodeUUID"], WORKER)
        self.assertEqual(self.output.call_args.args[0], command + ["--dry-run"])

        held = {**self.result, "nodes": [{"nodeUUID": WORKER, "outcome": {"status": "held"}}]}
        incomplete = self.run_operation([self.preview, held], confirmation=self.plan, operation=self.operation,
                                        exit_codes=[0, 72], action="deploy")
        self.assertEqual(incomplete["disposition"], "incomplete")
        self.assertEqual(incomplete["nodes"], [{"nodeUUID": WORKER, "status": "held"}])
        self.assertEqual(self.output.call_args.args[0], command + ["--confirm-plan", self.plan])

        completed = self.run_operation([held, self.result], confirmation=self.plan, operation=self.operation,
                                       exit_codes=[72, 0], action="deploy")
        self.assertEqual(completed["disposition"], "completed")
        self.assertEqual(completed["projectUUID"], self.project)
        self.assertEqual(completed["receiptBinding"], CONFIG)

        with self.assertRaisesRegex(PROOF.Rejected, "preview changed"):
            self.run_operation([held], confirmation="f" * 64, operation=self.operation, exit_codes=[72], action="deploy")
        self.assertEqual(self.output.call_count, 1)
        with self.assertRaisesRegex(PROOF.Rejected, "expected project"):
            self.run_operation([self.preview, dict(self.result, projectUUID=CONTROL)], confirmation=self.plan,
                               operation=self.operation, action="deploy")

    def test_deploy_accepts_control_daemon_preview_and_pending_receipt(self):
        planned = {**self.preview, "projectUUID": self.preview["placement"]["projectUUID"], "status": "planned",
                   "nodeOutcomes": [{"nodeUUID": WORKER, "status": "planned"}], "retryCommand": "hostwright up --cluster"}
        held = {**self.result, "status": "incomplete", "retryCommand": "hostwright up --cluster",
                "nodeOutcomes": [{"nodeUUID": WORKER, "status": "interrupted"}],
                "nodes": [{"nodeUUID": WORKER, "outcome": {"status": "held"}}]}
        preview = self.run_operation([planned], action="deploy")
        self.assertEqual(preview["disposition"], "preview")
        receipt = self.run_operation([held, self.result], confirmation=self.plan, operation=self.operation,
                                     exit_codes=[1, 0], action="deploy")
        self.assertEqual(receipt["disposition"], "completed")
        self.assertIn("--cluster", self.output.call_args.args[0])

    def test_confirmed_receipts_accept_retry_arguments_without_storing_local_paths(self):
        for action, verb in (("deploy", "up"), ("teardown", "down")):
            with self.subTest(action=action):
                receipt = dict(self.result, retryArguments=[
                    verb, str(self.manifest.resolve()), "--cluster", "--confirm-plan", self.plan,
                    "--timeout", "30", "--parallelism", "1", "--output", "json",
                ])
                report = self.run_operation(
                    [self.preview, receipt], confirmation=self.plan, operation=self.operation, action=action
                )
                self.assertEqual(report["disposition"], "completed")
                self.assertNotIn("retryArguments", report)
                self.assertNotIn(str(self.manifest), str(report))
                self.assertEqual(
                    self.output.call_args.args[0], ["hostwright", verb, *self.command[2:], "--confirm-plan", self.plan]
                )

    def test_placement_replan_names_an_excluded_enrolled_worker(self):
        alternate = "01234567-abcd-1234-abcd-0123456789ef"
        config = {**CONFIG, "workerNodeUUIDs": [WORKER, alternate]}
        preview = {**self.preview, "replannedFrom": {"nodeUUID": alternate.upper(), "reason": "image-unavailable"}}
        report = PROOF.placement_dry_run(preview, config)
        self.assertEqual(report["nodePlans"][0]["nodeUUID"], WORKER)
        for node, reason in ((WORKER, "image-unavailable"), (CONTROL, "image-unavailable"), (alternate, "policy-denied")):
            preview["replannedFrom"] = {"nodeUUID": node, "reason": reason}
            with self.subTest(node=node, reason=reason), self.assertRaisesRegex(PROOF.Rejected, "invalid worker refusal"):
                PROOF.placement_dry_run(preview, config)

    def test_teardown_retry_uses_saved_operation_and_keeps_unfinished_workers_visible(self):
        pending = {
            **self.result,
            "nodes": [
                {"nodeUUID": WORKER, "outcome": {"status": "unreachable"}},
                {"nodeUUID": CONTROL, "outcome": {"status": "executed"}},
            ],
            "retryArguments": ["unexpected-program", "--unexpected-flag"],
        }
        report = self.run_operation([pending, pending], confirmation=self.plan, operation=self.operation, exit_codes=[72, 72])
        self.assertEqual(report["disposition"], "incomplete")
        self.assertEqual(
            {node["nodeUUID"]: node["status"] for node in report["nodes"]},
            {CONTROL: "executed", WORKER: "unreachable"},
        )
        self.assertEqual(self.output.call_args.args[0], self.command + ["--confirm-plan", self.plan])
        with self.assertRaisesRegex(PROOF.Rejected, "expected project"):
            self.run_operation([dict(pending, projectUUID=CONTROL)], confirmation=self.plan, operation=self.operation)
        self.assertEqual(self.output.call_count, 1)
        with self.assertRaisesRegex(PROOF.Rejected, "different operation"):
            self.run_operation([pending, dict(self.result, operationUUID=CONTROL)], confirmation=self.plan,
                              operation=self.operation, exit_codes=[72, 0])

    def test_teardown_retry_preserves_verified_node_outcomes(self):
        partial = {
            **self.result,
            "nodes": [
                {"nodeUUID": CONTROL, "outcome": {"status": "executed"}},
                {"nodeUUID": WORKER, "outcome": {"status": "unreachable"}},
            ],
        }
        for regressed_status in ("held", "pending", "unreachable", "failed", "refused"):
            regressed = {
                **partial,
                "nodes": [
                    {"nodeUUID": CONTROL, "outcome": {"status": regressed_status}},
                    {"nodeUUID": WORKER, "outcome": {"status": "executed"}},
                ],
            }
            with self.subTest(status=regressed_status), self.assertRaisesRegex(PROOF.Rejected, "lost a verified node outcome"):
                self.run_operation([partial, regressed], confirmation=self.plan, operation=self.operation, exit_codes=[72, 72])

        complete = {**partial, "nodes": [
            {"nodeUUID": node, "outcome": {"status": "executed"}} for node in (WORKER, CONTROL)
        ]}
        report = self.run_operation([partial, complete], confirmation=self.plan, operation=self.operation, exit_codes=[72, 0])
        self.assertEqual(report["disposition"], "completed")
        self.assertEqual({entry["nodeUUID"] for entry in report["nodes"]}, {CONTROL, WORKER})

    def test_teardown_refuses_exit_status_that_disagrees_with_outcomes(self):
        pending = {**self.result, "nodes": [{"nodeUUID": WORKER, "outcome": {"status": "held"}}]}
        with self.assertRaisesRegex(PROOF.Rejected, "preview exit status"):
            self.run_operation([pending])
        with self.assertRaisesRegex(PROOF.Rejected, "confirmed teardown exit status"):
            self.run_operation([self.preview, self.result], confirmation=self.plan, operation=self.operation, exit_codes=[0, 72])
        with self.assertRaisesRegex(PROOF.Rejected, "confirmed teardown exit status"):
            self.run_operation([self.preview, pending], confirmation=self.plan, operation=self.operation)


class CleanupVerificationTests(unittest.TestCase):
    def test_requires_complete_distinct_cleanup_for_all_five_deployments(self):
        config = {**CONFIG, "proofManifestSHA256": "9" * 64, "ingressManifestSHA256": "8" * 64,
                  "rolloutBaseManifestSHA256": "7" * 64, "restartManifestSHA256": "6" * 64, "networkManifestSHA256": "5" * 64}
        distinct_node_plans = [{"nodeUUID": node, "assignmentGeneration": 1, "nodePlanSHA256": "a" * 64}
                               for node in sorted((CONTROL, WORKER))]
        outcomes = [{"nodeUUID": row["nodeUUID"], "status": "executed"} for row in distinct_node_plans]
        assignments = {
            "S2": [("api", 0, CONTROL), ("db", 0, CONTROL), ("queue", 0, WORKER), ("web", 0, CONTROL), ("web", 1, WORKER)],
            "S4": [("control-anchor", 0, CONTROL), ("web", 0, WORKER)],
            "S8": [("web", 0, CONTROL), ("web", 1, WORKER)],
            "S11": [("db", 0, CONTROL), ("web", 0, WORKER)],
            "S14": [("control-anchor", 0, CONTROL), ("probe", 0, WORKER)],
        }
        pins = (None, "8" * 64, "7" * 64, "6" * 64, "5" * 64)
        deployment_names = {
            "S2": (PROOF.S2_DEPLOYMENT_PREVIEW, PROOF.S2_DEPLOYMENT),
            "S4": (PROOF.S4_PREVIEW, PROOF.S4_DEPLOYMENT),
            "S8": ("deployment-preview.json", "deployment-completed.json"),
            "S11": (PROOF.S11_PREVIEW, PROOF.S11_RECOVERED),
            "S14": (PROOF.S14_PREVIEW, PROOF.S14_DEPLOYMENT),
        }
        with tempfile.TemporaryDirectory() as temporary:
            capture = Path(temporary) / "capture"
            rollout = Path(temporary) / "s8-raw"
            rollout.mkdir()
            by_scenario = {}
            for index, ((scenario, replicas), pin) in enumerate(zip(assignments.items(), pins), start=1):
                project, up_id, down_id, removal_id = (str(uuid.UUID(int=index * 10 + offset)) for offset in range(4))
                scope = {"schemaVersion": 1, "receiptBinding": config, "projectUUID": project}
                if pin is not None:
                    scope["manifestSHA256"] = pin
                up = {**scope, "kind": "hostwright-cluster-deployment", "operationUUID": up_id, "clusterPlanSHA256": "4" * 64}
                preview = {**up, "disposition": "preview", "nodePlans": distinct_node_plans,
                           "replicas": [{"service": service, "replicaIndex": replica, "nodeUUID": node, "epoch": 1}
                                        for service, replica, node in replicas]}
                completion = {**up, "disposition": "completed", "nodes": outcomes}
                down = {**scope, "kind": "hostwright-cluster-teardown", "operationUUID": down_id, "clusterPlanSHA256": "3" * 64,
                        "disposition": "completed", "nodes": outcomes}
                if scenario in ("S4", "S14"):
                    completion["operationWindow"] = {"startedAtMilliseconds": 1, "finishedAtMilliseconds": 2}
                    down["operationWindow"] = {"startedAtMilliseconds": 3, "finishedAtMilliseconds": 4}
                if scenario == "S2":
                    explanations = {}
                    for service, replica, node in replicas:
                        result = explanations.setdefault(service, {"kind": "placement.explain", "service": service,
                            "decisionID": CONTROL, "inputDigest": "e" * 64, "replicas": []})
                        result["replicas"].append({"index": replica, "decision": {"outcome": "placed", "chosenNodeID": node,
                            "scoreComponents": {"binPackBasisPoints": 1}, "feasibleAlternatives": [], "filterFailures": []}})
                    preview["explanations"] = explanations
                removal = {**scope, "kind": "hostwright-cluster-removal", "operationUUID": removal_id,
                           "clusterPlanSHA256": "2" * 64, "downOperationUUID": down_id, "downPlanSHA256": down["clusterPlanSHA256"],
                           "disposition": "completed", "nodePlans": distinct_node_plans,
                           "completedNodes": [row["nodeUUID"] for row in outcomes]}
                scenario_path = capture / scenario
                scenario_path.mkdir(parents=True)
                up_path = rollout if scenario == "S8" else scenario_path
                preview_name, completed_name = deployment_names[scenario]
                (up_path / preview_name).write_bytes(PROOF.encoded(preview))
                (up_path / completed_name).write_bytes(PROOF.encoded(completion))
                (scenario_path / PROOF.S2_TEARDOWN).write_bytes(PROOF.encoded(down))
                (scenario_path / PROOF.S2_REMOVAL).write_bytes(PROOF.encoded(removal))
                by_scenario[scenario] = removal

            report = PROOF.verify_cleanup(capture, rollout, config)
            self.assertNotIn("localInventory", report)
            unrelated = {"id": "private", "configuration": {"id": "private",
                         "labels": {"dev.hostwright.project-uuid": str(uuid.uuid4())}}}
            default = {"id": "default", "configuration": {"name": "default", "labels": {}}}
            with patch.object(PROOF, "command_output", side_effect=[PROOF.encoded([unrelated]), PROOF.encoded([default])]) as invoke:
                checked = PROOF.verify_cleanup(capture, rollout, config, check_local_inventory=True)
            self.assertEqual([call.args[0] for call in invoke.call_args_list],
                             [["container", "list", "--all", "--format", "json"],
                              ["container", "network", "list", "--format", "json"]])
            summary = checked.pop("localInventory")
            self.assertEqual(checked, report)
            self.assertEqual(summary["scope"], "local-apple-container")
            self.assertEqual((summary["matchingContainers"], summary["matchingNetworks"]), (0, 0))
            self.assertNotIn(b"private", PROOF.encoded(summary))
            self.assertEqual(report["workloads"].keys(), assignments.keys())
            self.assertEqual(report["workloads"]["S8"]["manifestSHA256"], config["rolloutBaseManifestSHA256"])
            self.assertEqual(report["workloads"]["S4"]["completedNodes"], [row["nodeUUID"] for row in outcomes])
            for scenario, (_, completed_name) in deployment_names.items():
                with self.subTest(partial_deployment=scenario):
                    directory = rollout if scenario == "S8" else capture / scenario
                    completed_path = directory / completed_name
                    completed = PROOF.read_proof_receipt(completed_path)
                    partial = {**completed, "disposition": "incomplete",
                               "nodes": [outcomes[0], {**outcomes[1], "status": "unreachable"}]}
                    partial_path = directory / PROOF.S11_INTERRUPTED if scenario == "S11" else completed_path
                    completed_path.unlink()
                    partial_path.write_bytes(PROOF.encoded(partial))
                    self.assertEqual(PROOF.verify_cleanup(capture, rollout, config), report)
                    partial_path.write_bytes(PROOF.encoded({**partial, "clusterPlanSHA256": "0" * 64}))
                    with self.assertRaisesRegex(PROOF.Rejected, "must match the exact preview"):
                        PROOF.verify_cleanup(capture, rollout, config)
                    partial_path.unlink()
                    completed_path.write_bytes(PROOF.encoded(completed))
            path = capture / "S14" / PROOF.S2_REMOVAL
            original = by_scenario["S14"]
            for update, error in (
                ({"operationUUID": report["workloads"]["S14"]["deploymentOperationUUID"]}, "operation distinct from Up"),
                ({"completedNodes": [CONTROL]}, "removal has missing nodes"),
                ({"downPlanSHA256": "f" * 64}, "does not match the verified Down"),
                ({"operationUUID": by_scenario["S4"]["operationUUID"]}, "reuses a project or operation"),
            ):
                path.write_bytes(PROOF.encoded({**original, **update}))
                with self.subTest(update=update), self.assertRaisesRegex(PROOF.Rejected, error):
                    PROOF.verify_cleanup(capture, rollout, config)
            path.unlink()
            with self.assertRaisesRegex(PROOF.Rejected, "S14 is missing"):
                PROOF.verify_cleanup(capture, rollout, config)


class IngressEvidenceTests(unittest.TestCase):
    def test_generated_ingress_manifest_pins_one_anchor_and_one_worker(self):
        image = "hostwright-proof-workload@sha256:" + "a" * 64
        challenge = "b" * 64
        command = [sys.executable, WORKLOAD.__file__, "--render-ingress-manifest", "--image", image,
                   "--worker-name", "proof-worker"]
        environment = {**os.environ, "HOSTWRIGHT_PROOF_CHALLENGE": challenge}
        result = subprocess.run(command, capture_output=True, check=True, timeout=5, env=environment)
        manifest = PROOF.decode(result.stdout)
        anchor, web = (manifest["services"][service] for service in ("control-anchor", "web"))
        self.assertEqual(anchor["scheduling"]["requiredAffinity"][0]["values"], ["control"])
        self.assertEqual(web["scheduling"]["requiredAffinity"][0]["values"], ["proof-worker"])
        self.assertEqual(anchor["networks"], web["networks"])
        self.assertNotIn("ports", anchor)
        self.assertEqual(web["env"], {"HOSTWRIGHT_PROOF_CHALLENGE": challenge})
        routes = manifest["ingress"]["proof"]["routes"]
        self.assertEqual({(r["protocol"], r["pathPrefix"], r["targetService"], r["targetPort"]) for r in routes},
                         {("http", "/proof-http", "web", 8080), ("websocket", "/proof-ws", "web", 8080)})
        for option, value in (("--worker-name", "control"), ("--ingress-port", "8080"),
                              ("--image", "hostwright-proof-workload:latest")):
            with self.subTest(option=option):
                refused = subprocess.run([*command, option, value], capture_output=True, timeout=5, env=environment)
                self.assertEqual(refused.returncode, 1)
                self.assertEqual(refused.stdout, b"")

    @staticmethod
    def control_anchor(observed):
        placement, instance = str(uuid.UUID(int=201)), str(uuid.UUID(int=202))
        return {"service": "control-anchor", "index": 0, "nodeUUID": CONTROL, "placementID": placement,
                "assignmentGeneration": 1, "assignmentOutcome": "executed", "observationStatus": "observed",
                "observation": {"lifecycle": "running", "resourceUUID": placement,
                                "runtimeInstanceUUID": instance, "observedAtMilliseconds": observed}}

    def test_proof_workload_sends_server_first_greeting_then_echoes_fresh_nonce(self):
        challenge = "b" * 64
        nonce = b"a" * 64 + b"\n"
        with WORKLOAD.ServerFirstProofServer(("127.0.0.1", 0), challenge) as workload:
            serving = threading.Thread(target=workload.serve_forever)
            serving.start()
            try:
                with socket.create_connection(workload.server_address, timeout=2) as connection, connection.makefile("rb") as stream:
                    self.assertEqual(stream.readline(), challenge.encode() + b"\n")
                    connection.sendall(nonce)
                    self.assertEqual(stream.readline(), nonce)
                    self.assertEqual(stream.read(1), b"")
                with socket.create_connection(workload.server_address, timeout=2) as connection, connection.makefile("rb") as stream:
                    self.assertEqual(stream.readline(), challenge.encode() + b"\n")
                    connection.sendall(b"invalid\n")
                    self.assertEqual(stream.read(1), b"")
                host, port = workload.server_address
                command = [sys.executable, WORKLOAD.__file__, "--probe-server-first", host, "--port", str(port)]
                environment = {**os.environ, "HOSTWRIGHT_PROOF_CHALLENGE": challenge}
                result = subprocess.run(command, capture_output=True, check=True, timeout=3, env=environment)
                report = json.loads(result.stdout)
                self.assertEqual((report["target"], report["port"], report["peerAddress"]), (host, port, host))
                self.assertTrue(report["greetingBeforeWrite"])
                self.assertRegex(report["nonce"], "^[a-f0-9]{64}$")
                self.assertNotIn(challenge.encode(), result.stdout)

                environment["HOSTWRIGHT_PROOF_CHALLENGE"] = "c" * 64
                refused = subprocess.run(command, capture_output=True, timeout=3, env=environment)
                self.assertEqual(refused.returncode, 1)
                self.assertEqual(refused.stdout, b"")
                self.assertIn(b"unexpected initial TCP greeting", refused.stderr)
            finally:
                workload.shutdown()
                serving.join(timeout=2)

    def test_proof_workload_http_probe_verifies_fresh_response(self):
        challenge = "b" * 64
        host = "127.0.0.1"
        with WORKLOAD.ProofServer((host, 0), challenge) as workload:
            port = workload.server_address[1]
            serving = threading.Thread(target=workload.serve_forever)
            serving.start()
            try:
                command = [sys.executable, WORKLOAD.__file__, "--probe-http", host, "--port", str(port)]
                environment = {**os.environ, "HOSTWRIGHT_PROOF_CHALLENGE": challenge}
                nonces = set()
                for _ in range(2):
                    result = subprocess.run(command, capture_output=True, timeout=3, check=True, env=environment)
                    report = json.loads(result.stdout)
                    self.assertEqual((report["target"], report["port"], report["peerAddress"]), (host, port, host))
                    self.assertEqual(report["status"], 200)
                    self.assertRegex(report["nonce"], "^[a-f0-9]{64}$")
                    self.assertLessEqual(report["startedAtMilliseconds"], report["finishedAtMilliseconds"])
                    self.assertNotIn(challenge.encode(), result.stdout)
                    nonces.add(report["nonce"])
                self.assertEqual(len(nonces), 2)

                environment["HOSTWRIGHT_PROOF_CHALLENGE"] = "c" * 64
                refused = subprocess.run(command, capture_output=True, timeout=3, env=environment)
                self.assertEqual(refused.returncode, 1)
                self.assertEqual(refused.stdout, b"")
                self.assertIn(b"unexpected HTTP challenge or nonce response", refused.stderr)
            finally:
                workload.shutdown()
                serving.join(timeout=2)

    def test_proof_workload_serves_s4_and_s10_nonce_responses(self):
        challenge = "b" * 64
        project, instance = (str(uuid.UUID(int=i)) for i in (7, 8))
        with WORKLOAD.ProofServer(("127.0.0.1", 0), challenge) as workload:
            port = workload.server_address[1]
            serving = threading.Thread(target=workload.serve_forever)
            serving.start()
            try:
                http_response = PROOF.ingress_probe("proof.example", port, challenge, websocket=False)
                websocket = PROOF.ingress_probe("proof.example", port, challenge, websocket=True)
                self.assertEqual((http_response["status"], websocket["status"]), (200, 101))
                self.assertNotEqual(http_response["nonce"], websocket["nonce"])
                traffic = PROOF.observe_s10_traffic(project, WORKER, instance, "127.0.0.1", port, challenge, CONFIG)
                self.assertEqual(traffic["status"], 200)
                self.assertEqual(len(traffic["nonce"]), 64)
                for path, expected in (("/readyz", 200), ("/proof-http", 400), ("/missing", 404)):
                    with self.subTest(path=path):
                        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
                        try:
                            connection.request("GET", path)
                            with connection.getresponse() as response:
                                self.assertEqual(response.status, expected)
                                self.assertNotIn(challenge.encode(), response.read())
                        finally:
                            connection.close()
            finally:
                workload.shutdown()
                serving.join(timeout=2)

    def test_observes_real_http_and_websocket_responses_and_seals_only_exact_worker_evidence(self):
        challenge = "e" * 64
        routes = []
        faults = set()

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def do_GET(self):
                request = urlsplit(self.path)
                nonce = parse_qs(request.query)["nonce"][0]
                routes.append((self.headers["Host"], request.path))
                if "stale-nonce" in faults:
                    nonce = ("1" if nonce[0] == "0" else "0") + nonce[1:]
                marker = b"f" * 64 if "wrong-body" in faults else f"{challenge}\n{nonce}".encode("ascii")
                self.close_connection = True
                if request.path == "/proof-http":
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(marker)))
                    self.end_headers()
                    self.wfile.write(marker)
                elif request.path == "/proof-ws":
                    key = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
                    accept = base64.b64encode(hashlib.sha1(key.encode("ascii")).digest()).decode("ascii")
                    self.send_response(101)
                    self.send_header("Connection", "Upgrade")
                    self.send_header("Upgrade", "websocket")
                    self.send_header("Sec-WebSocket-Accept", "wrong" if "wrong-nonce" in faults else accept)
                    self.end_headers()
                    self.wfile.write(bytes((0x81, len(marker))) + marker)

            def log_message(self, *_):
                pass

        project, operation, placement, instance = (str(uuid.UUID(int=i)) for i in range(1, 5))
        status = {"kind": "status.cluster.project", "projectUUID": project, "operationUUID": operation, "replicas": [{
            "service": "web", "index": 0, "nodeUUID": WORKER, "placementID": placement,
            "assignmentGeneration": 7, "assignmentOutcome": "executed", "observationStatus": "observed",
            "observation": {"lifecycle": "running", "resourceUUID": placement, "runtimeInstanceUUID": instance,
                            "observedAtMilliseconds": 1},
        }]}
        def observed_status(*_):
            observed = copy.deepcopy(status)
            sampled = time.time_ns() // 1_000_000
            observed["replicas"][0]["observation"]["observedAtMilliseconds"] = sampled
            observed["replicas"].append(self.control_anchor(sampled))
            return observed

        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            port = server.server_address[1]
            serving = threading.Thread(target=server.serve_forever)
            serving.start()
            try:
                with patch.object(PROOF, "read_project_status", side_effect=observed_status) as read_status:
                    report = PROOF.observe_s4("hostwright", project, "proof.example", port, challenge, CONFIG)
                self.assertEqual(read_status.call_count, 2)
                self.assertEqual(routes, [("proof.example", "/proof-http"), ("proof.example", "/proof-ws")])
                self.assertNotEqual(report["http"]["nonce"], report["websocket"]["nonce"])
                faults.add("stale-nonce")
                for websocket in (False, True):
                    with self.subTest(websocket=websocket), self.assertRaisesRegex(PROOF.Rejected, "did not match"):
                        PROOF.ingress_probe("proof.example", port, challenge, websocket=websocket)
                faults.remove("stale-nonce")
                faults.add("wrong-nonce")
                with self.assertRaisesRegex(PROOF.Rejected, "upgrade was not verified"):
                    PROOF.ingress_probe("proof.example", port, challenge, websocket=True)
                faults.add("wrong-body")
                with self.assertRaisesRegex(PROOF.Rejected, "did not match"):
                    PROOF.ingress_probe("proof.example", port, challenge, websocket=False)
            finally:
                server.shutdown()
                serving.join()

        def collect(observation, check_attachment=PROOF.S4_INGRESS, node_ids=(CONTROL, WORKER)):
            evidence = {node: {"stateSHA256": "a" * 64, "auditHeadSHA256": "b" * 64, "eventCursor": 1}
                        for node in node_ids}
            receipt = fixture_receipt("S4", "passed", {check: check_attachment for check in PROOF.CHECKS["S4"]}, evidence)
            files = {"scenario.json": PROOF.encoded(receipt), "transcript.txt": b"test transcript",
                     "screen.mp4": b"test video", PROOF.S4_INGRESS: PROOF.encoded(observation)}
            return PROOF.collect_scenario(CONFIG, "S4", set(files), lambda member: io.BytesIO(files[member[3:]]), ())

        self.assertEqual(collect(report)[0], "passed")
        named = copy.deepcopy(report)
        for page in ("statusBefore", "statusAfter"):
            sample = named[page]["replicas"][1]["observation"]
            del sample["runtimeInstanceUUID"]
            sample["appleInstance"] = {
                "identifier": "hostwright-v2-hostwri-control-" + "a" * 32,
                "timestamps": {"createdAt": "2026-01-01T00:00:00Z", "startedAt": "2026-01-01T00:00:01Z"},
            }
        self.assertEqual(collect(named)[0], "passed")
        self.assertIsNone(PROOF.replica_instance(sample, "S5"))
        self.assertLess(PROOF.apple_instant("2026-01-01T00:00:01.000000001Z"),
                        PROOF.apple_instant("2026-01-01T00:00:01.000000002Z"))
        wrong_provider = copy.deepcopy(report)
        for page in ("statusBefore", "statusAfter"):
            worker = wrong_provider[page]["replicas"][0]["observation"]
            del worker["runtimeInstanceUUID"]
            worker["appleInstance"] = sample["appleInstance"]
        with self.assertRaisesRegex(PROOF.Rejected, "recording worker needs a native UUID"):
            collect(wrong_provider)
        for field, value in (("identifier", "hostwright-v2-hostwri-control-" + "b" * 32),
                             ("identifier", "unmanaged"), ("startedAt", "2026-01-01T00:00:02Z"),
                             ("createdAt", "2026-01-01T00:00:03Z"), ("startedAt", None),
                             ("startedAt", "2100-01-01T00:00:00Z"), ("runtimeInstanceUUID", instance)):
            with self.subTest(field=field, value=value), self.assertRaises(PROOF.Rejected):
                changed = copy.deepcopy(named)
                sample = changed["statusAfter"]["replicas"][1]["observation"]
                if field == "runtimeInstanceUUID":
                    sample[field] = value
                elif field == "identifier":
                    sample["appleInstance"][field] = value
                else:
                    sample["appleInstance"]["timestamps"][field] = value
                collect(changed)
        with self.assertRaisesRegex(PROOF.Rejected, "ingress observation for both"):
            collect(report, check_attachment="transcript.txt")
        with self.assertRaisesRegex(PROOF.Rejected, "control node and the observed worker"):
            collect(report, node_ids=(CONTROL,))
        worker_only = copy.deepcopy(report)
        worker_only["statusBefore"]["replicas"].pop()
        with self.assertRaisesRegex(PROOF.Rejected, "control anchor and one running worker"):
            collect(worker_only)
        for change, message in (
            (("statusAfter", "replicas", 0, "nodeUUID", CONTROL), "control anchor and one running worker"),
            (("statusAfter", "replicas", 0, "assignmentGeneration", 8), "placement changed"),
            (("statusAfter", "replicas", 1, "assignmentGeneration", 8), "control-anchor placement changed"),
            (("statusBefore", "replicas", 0, "observation", "observedAtMilliseconds", 1), "must bracket the ingress probes"),
            (("websocket", "nonce", report["http"]["nonce"]), "distinct request nonce"),
            (("websocket", "status", 200), "websocket response"),
            (("http", "responseSHA256", "a" * 64), "http response"),
        ):
            with self.subTest(change=change):
                tampered = PROOF.decode(PROOF.encoded(report))
                location = tampered
                for part in change[:-2]:
                    location = location[part]
                location[change[-2]] = change[-1]
                with self.assertRaisesRegex(PROOF.Rejected, message):
                    collect(tampered)

    def test_live_ingress_requires_distinct_signed_opens_in_both_probe_windows(self):
        config = {**CONFIG, "tier": "T4", "mode": "live", "ingressManifestSHA256": "d" * 64}
        project, operation, down_operation, instance = [str(uuid.UUID(int=index)) for index in range(81, 85)]
        challenge, start = "e" * 64, 1_801_000_000_000

        placement = PROOF.s2_placement_id(project, "web", 0, WORKER, 1)

        def status(observed):
            anchor = self.control_anchor(observed)
            anchor["placementID"] = anchor["observation"]["resourceUUID"] = PROOF.s2_placement_id(project, "control-anchor", 0, CONTROL, 1)
            return {"kind": "status.cluster.project", "operationKind": "up", "projectUUID": project, "operationUUID": operation,
                    "replicas": [{"service": "web", "index": 0, "nodeUUID": WORKER, "placementID": placement,
                                  "assignmentGeneration": 1, "assignmentOutcome": "executed", "observationStatus": "observed",
                                  "observation": {"lifecycle": "running", "resourceUUID": placement,
                                                  "runtimeInstanceUUID": instance, "observedAtMilliseconds": observed}},
                                 anchor]}

        def response(nonce, code):
            return {"status": code, "nonce": nonce,
                    "responseSHA256": hashlib.sha256(f"{challenge}\n{nonce}".encode()).hexdigest()}

        report = {"receiptBinding": {"scenarioID": "S4", **config}, "projectUUID": project,
                  "ingressHost": "proof.example", "loopbackPort": 8080, "challenge": challenge,
                  "statusBefore": status(start), "statusAfter": status(start + 5_000),
                  "http": response("a" * 32, 200), "websocket": response("b" * 32, 101),
                  "startedAtMilliseconds": start, "probesStartedAtMilliseconds": start + 1_000,
                  "httpFinishedAtMilliseconds": start + 2_000, "probesFinishedAtMilliseconds": start + 4_000,
                  "finishedAtMilliseconds": start + 5_000}
        heads = {CONTROL: "b" * 64, WORKER: "c" * 64}
        receipt = fixture_receipt("S4", "passed", dict.fromkeys(PROOF.CHECKS["S4"], PROOF.S4_INGRESS),
                                  {node: {"auditHeadSHA256": head, "stateSHA256": "d" * 64, "eventCursor": 1}
                                   for node, head in heads.items()}, config)

        def audit(node, beginning):
            head = {"segmentDigest": f"sha256:{heads[node]}"}
            records = []
            for index, offset in enumerate((1_150, 2_200, 3_100)):
                for step, phase in enumerate((beginning, "opened")):
                    records.append({"record": {
                        "requestID": str(uuid.UUID(int=90 + index)), "operationRef": operation,
                        "target": f"cluster.node.{WORKER}", "subjectID": CONTROL,
                        "action": "operation", "outcome": phase, "reasonCode": f"cluster.link.service-open.{phase}",
                        "timestamp": (start + offset + step * 15) / 1_000 - 978_307_200,
                        "planRef": "sha256:" + "a" * 64, "payloadDigest": "sha256:" + str(index + 1) * 64,
                    }})
            return {"schemaVersion": 1, "verification": {"health": "healthy", "databaseHead": head,
                    "externalHead": head, "recordCount": len(records)}, "records": records}

        pin = config["ingressManifestSHA256"]
        nodes = sorted((CONTROL, WORKER))
        plans = [{"nodeUUID": node, "assignmentGeneration": 1, "nodePlanSHA256": "a" * 64} for node in nodes]
        outcomes = [{"nodeUUID": node, "status": "executed"} for node in nodes]
        binding = {"schemaVersion": 1, "receiptBinding": config, "manifestSHA256": pin, "projectUUID": project}
        up = {**binding, "kind": "hostwright-cluster-deployment", "operationUUID": operation, "clusterPlanSHA256": "6" * 64}
        down = {**binding, "kind": "hostwright-cluster-teardown", "operationUUID": down_operation, "clusterPlanSHA256": "7" * 64,
                "disposition": "completed", "nodes": outcomes,
                "operationWindow": {"startedAtMilliseconds": start + 6_000, "finishedAtMilliseconds": start + 7_000}}
        documents = {
            PROOF.S4_PREVIEW: {**up, "disposition": "preview", "nodePlans": plans, "replicas": [
                {"service": service, "replicaIndex": 0, "nodeUUID": node, "epoch": 1}
                for service, node in (("control-anchor", CONTROL), ("web", WORKER))
            ]},
            PROOF.S4_DEPLOYMENT: {**up, "disposition": "completed", "nodes": outcomes,
                                  "operationWindow": {"startedAtMilliseconds": start - 2_000, "finishedAtMilliseconds": start - 1_000}},
            PROOF.S2_TEARDOWN: down,
            PROOF.S2_REMOVAL: {**binding, "kind": "hostwright-cluster-removal", "disposition": "completed",
                               "operationUUID": str(uuid.UUID(int=85)), "clusterPlanSHA256": "8" * 64,
                               "downOperationUUID": down_operation, "downPlanSHA256": down["clusterPlanSHA256"],
                               "nodePlans": plans, "completedNodes": nodes},
            "scenario.json": receipt, PROOF.S4_INGRESS: report,
                     PROOF.S4_CONTROL_AUDIT: audit(CONTROL, "issued"), PROOF.S4_WORKER_AUDIT: audit(WORKER, "accepted")}

        def collect(inputs):
            files = {name: PROOF.encoded(content) for name, content in inputs.items()}
            files.update({"transcript.txt": b"operator transcript", "screen.mp4": b"operator recording"})
            return PROOF.collect_scenario(config, "S4", set(files), lambda member: io.BytesIO(files[member[3:]]), ())

        with patch.object(PROOF, "verify_signed_audit") as signed:
            outcome, reviewed = collect(documents)
            self.assertEqual(outcome, "passed")
            self.assertEqual(reviewed[f"S4/{PROOF.S4_INGRESS}"]["captureWindow"],
                             {"startedAtMilliseconds": start, "finishedAtMilliseconds": start + 5_000})
            self.assertEqual(reviewed[f"S4/{PROOF.S2_TEARDOWN}"]["workloadWindow"],
                             {"startedAtMilliseconds": start - 2_000, "finishedAtMilliseconds": start + 7_000})
            self.assertEqual(signed.call_count, 2)
            self.assertEqual({call.args[1] for call in signed.call_args_list},
                             {PROOF.encoded(documents[name]) for name in PROOF.SIGNED_AUDIT_EXPORTS["S4"]})
            with self.assertRaisesRegex(PROOF.Rejected, "requires signed control and worker audit exports"):
                collect({key: value for key, value in documents.items() if key != PROOF.S4_WORKER_AUDIT})
            for field, value in (("payloadDigest", "sha256:" + "f" * 64), ("timestamp", 100), ("operationRef", project)):
                with self.subTest(field=field):
                    invalid = copy.deepcopy(documents)
                    worker_audit = invalid[PROOF.S4_WORKER_AUDIT]
                    for record in worker_audit["records"][:2]:
                        record["record"][field] = value
                    with self.assertRaisesRegex(PROOF.Rejected, "distinct matching worker service opens"):
                        collect(invalid)

            invalid = copy.deepcopy(documents)
            for name in PROOF.SIGNED_AUDIT_EXPORTS["S4"]:
                for row in invalid[name]["records"]:
                    row["record"]["planRef"] = "sha256:" + "f" * 64
            with self.assertRaisesRegex(PROOF.Rejected, "distinct matching worker service opens"):
                collect(invalid)
            for name in PROOF.S4_WORKLOAD_RECEIPTS:
                with self.subTest(missing=name), self.assertRaisesRegex(PROOF.Rejected, "exact ingress deployment and cleanup"):
                    collect({key: value for key, value in documents.items() if key != name})
            for name, field, value, message in (
                (PROOF.S4_PREVIEW, "manifestSHA256", "9" * 64, "deployment preview differs"),
                (PROOF.S4_DEPLOYMENT, "operationUUID", down_operation, "completion must match"),
                (PROOF.S2_TEARDOWN, "nodes", outcomes[:1], "Down nodes differ"),
                (PROOF.S2_TEARDOWN, "operationWindow", {"startedAtMilliseconds": start, "finishedAtMilliseconds": start + 8_000},
                 "captured between deployment and teardown"),
                (PROOF.S2_REMOVAL, "completedNodes", nodes[:1], "removal has missing nodes"),
            ):
                invalid = copy.deepcopy(documents)
                invalid[name][field] = value
                with self.subTest(receipt=name, changed=field), self.assertRaisesRegex(PROOF.Rejected, message):
                    collect(invalid)
            invalid = copy.deepcopy(documents)
            for status_page in ("statusBefore", "statusAfter"):
                invalid[PROOF.S4_INGRESS][status_page]["replicas"][0]["assignmentGeneration"] = 2
            with self.assertRaisesRegex(PROOF.Rejected, "status differs from the exact assignment"):
                collect(invalid)


class SecretSurfaceEvidenceTests(unittest.TestCase):
    project = "11111111-2222-3333-4444-555555555551"
    canary = "disposable-surface-canary-value"

    def setUp(self):
        self.config = {**CONFIG, "secretManifestSHA256": "d" * 64, "secretScaleDownManifestSHA256": "e" * 64}
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.state = self.root / PROOF.S5_SURFACES["state"]
        for surface in ("logs", "events", "diagnostics"):
            (self.root / PROOF.S5_SURFACES[surface]).write_text("redacted evidence\n")
        with sqlite3.connect(self.state) as connection:
            connection.execute("CREATE TABLE observed (sample TEXT)")
            connection.execute("INSERT INTO observed VALUES ('safe value')")
        connection.close()
        with patch.object(PROOF.getpass, "getpass", return_value=self.canary):
            self.patterns = PROOF.canary_values(True)

    def scan(self, node=WORKER):
        return PROOF.scan_secret_surfaces(self.root, node, self.project, self.config, self.patterns)

    def test_scans_real_state_and_exports_only_surface_digests(self):
        (self.root / PROOF.S5_SIDECARS["stateJournal"]).touch()
        with patch.object(PROOF.time, "time_ns", side_effect=(3_400_000_000, 3_500_000_000)):
            report = self.scan()
        self.assertEqual(report["captureWindow"], {"startedAtMilliseconds": 3_400, "finishedAtMilliseconds": 3_500})
        self.assertEqual(report["receiptBinding"], self.config)
        self.assertEqual(report["nodeUUID"], WORKER)
        self.assertEqual(report["surfaces"]["state"], {
            "bytes": self.state.stat().st_size,
            "sha256": hashlib.sha256(self.state.read_bytes()).hexdigest(),
        })
        self.assertEqual(report["surfaces"]["stateJournal"]["bytes"], 0)
        encoded = PROOF.encoded(report)
        for ignored in (self.canary, "safe value", "redacted evidence", str(self.root)):
            self.assertNotIn(ignored.encode(), encoded)

    def test_refuses_a_canary_committed_to_sqlite_wal(self):
        connection = sqlite3.connect(self.state)
        try:
            connection.execute("PRAGMA journal_mode=WAL")
            connection.execute("PRAGMA wal_autocheckpoint=0")
            connection.execute("INSERT INTO observed VALUES (?)", (self.canary,))
            connection.commit()
            self.assertNotIn(self.canary.encode(), self.state.read_bytes())
            with self.assertRaisesRegex(PROOF.Rejected, "credential found"):
                self.scan()
        finally:
            connection.close()

    def test_refuses_join_token_in_base64_diagnostic_at_every_alignment(self):
        token = b"hwjoin1." + b"sample_token-body" * 4
        log = self.root / PROOF.S5_SURFACES["diagnostics"]
        for width in range(3):
            for encode in (base64.b64encode, base64.urlsafe_b64encode):
                with self.subTest(width=width, encoder=encode.__name__):
                    payload = encode(b"\xff" * width + token).rstrip(b"=")
                    log.write_bytes(b"x" * (PROOF.CHUNK - 10) + payload)
                    with self.assertRaisesRegex(PROOF.Rejected, "credential found"):
                        self.scan()
        log.write_bytes(base64.b64encode(b"hwjoin1. [redacted] sample only") + b" aHdqb2lu!!")
        self.scan()

    def test_refuses_utf16_canary_across_scan_chunks(self):
        needle = self.canary.encode("utf-16-le")
        (self.root / PROOF.S5_SURFACES["diagnostics"]).write_bytes(b"x" * (PROOF.CHUNK - 7) + needle)
        with self.assertRaisesRegex(PROOF.Rejected, "credential found"):
            self.scan()

    def test_refuses_duplicate_or_missing_surfaces(self):
        diagnostics = self.root / PROOF.S5_SURFACES["diagnostics"]
        diagnostics.unlink()
        with self.assertRaises(FileNotFoundError):
            self.scan()
        diagnostics.hardlink_to(self.root / PROOF.S5_SURFACES["logs"])
        with self.assertRaisesRegex(PROOF.Rejected, "distinct files"):
            self.scan()

    def test_s5_capture_requires_the_pinned_manifest_and_policy_diagnostic(self):
        manifest = self.root / "secret.yaml"
        manifest.write_text("project: proof-s5-secret\n")
        pin = hashlib.sha256(manifest.read_bytes()).hexdigest()
        cli = self.root / "fixture-cli"
        preview_arguments = ['up', str(manifest.resolve()), '--cluster', '--dry-run', '--json', '--manifest-sha256', pin]
        cli.write_text(
            "#!/usr/bin/env python3\nimport sys\n"
            f"if sys.argv[1:] == ['--version']:\n    print({VERSION!r})\n    sys.exit(0)\n"
            f"if sys.argv[1:] == {['plan', str(manifest.resolve()), '--output', 'json']!r}:\n"
            "    print('{\"kind\":\"plan\",\"project\":\"proof-s5-secret\"}')\n    sys.exit(0)\n"
            f"assert sys.argv[1:] in ({preview_arguments!r}, {preview_arguments + ['--runtime-provider', 'containerization']!r})\n"
            f"sys.stderr.buffer.write({PROOF.encoded(PROOF.S5_POLICY_REFUSAL)!r})\nsys.exit(71)\n"
        )
        cli.chmod(0o700)
        config = {**self.config, "secretManifestSHA256": pin, "verifiedRelease": {**self.config["verifiedRelease"],
                                                 "controlCLISHA256": hashlib.sha256(cli.read_bytes()).hexdigest()}}
        report = PROOF.observe_s5_denial(str(cli), manifest, pin, config)
        self.assertEqual(report["projectUUID"], "743cfd62-9b90-887d-b034-0ed6214e4e70")
        self.assertEqual(report["manifestSHA256"], pin)
        self.assertEqual(report["diagnostic"], PROOF.S5_POLICY_REFUSAL)
        with patch.object(PROOF, "command_result", wraps=PROOF.command_result) as invoked:
            PROOF.observe_s5_denial(str(cli), manifest, pin, {**config, "tier": "T4", "mode": "live"})
        live_preview = next(call.args[0][1:] for call in invoked.call_args_list if call.args[0][1] == "up")
        self.assertEqual(live_preview, preview_arguments + ["--runtime-provider", "containerization"])
        with self.assertRaisesRegex(PROOF.Rejected, "does not match the expected digest"):
            PROOF.observe_s5_denial(str(self.root / "must-not-run"), manifest, "f" * 64, self.config)

    def test_s5_capture_refuses_cli_changed_after_planning(self):
        manifest = self.root / "secret.yaml"
        manifest.write_text("project: proof-s5-secret\n")
        pin = hashlib.sha256(manifest.read_bytes()).hexdigest()
        cli = self.root / "changing-cli"
        invoked = self.root / "up-invoked"
        cli.write_text(
            "#!/usr/bin/env python3\nimport sys\nfrom pathlib import Path\n"
            f"if sys.argv[1:] == ['--version']:\n    print({VERSION!r})\n    sys.exit(0)\n"
            "if sys.argv[1] == 'plan':\n"
            "    with Path(__file__).open('a') as source:\n        source.write('\\n# changed\\n')\n"
            "    print('{\"kind\":\"plan\",\"project\":\"proof-s5-secret\"}')\n    sys.exit(0)\n"
            f"Path({str(invoked)!r}).touch()\n"
            f"sys.stderr.buffer.write({PROOF.encoded(PROOF.S5_POLICY_REFUSAL)!r})\nsys.exit(71)\n"
        )
        cli.chmod(0o700)
        config = {**self.config, "secretManifestSHA256": pin, "verifiedRelease": {**self.config["verifiedRelease"],
                                                 "controlCLISHA256": hashlib.sha256(cli.read_bytes()).hexdigest()}}
        with self.assertRaisesRegex(PROOF.Rejected, "control CLI bytes differ"):
            PROOF.observe_s5_denial(str(cli), manifest, pin, config)
        self.assertFalse(invoked.exists())

    def test_s5_bundle_requires_both_scans_and_exact_node_evidence(self):
        checks = dict.fromkeys(PROOF.CHECKS["S5"], "transcript.txt")
        checks["redacted-surfaces"] = PROOF.S5_CONTROL_SCAN
        checks["delivered-after-grant"] = PROOF.S5_WORKER_EVENTS
        checks["removed-on-scale-down"] = PROOF.S5_SCALE_DOWN
        receipt = fixture_receipt("S5", "passed", checks, {
            node: {"auditHeadSHA256": "a" * 64, "eventCursor": 1, "stateSHA256": "b" * 64}
            for node in (CONTROL, WORKER)
        }, config=self.config)
        with patch.object(PROOF.time, "time_ns", side_effect=(4_400_000_000, 4_500_000_000, 3_400_000_000, 3_500_000_000)):
            control_scan, worker_scan = self.scan(CONTROL), self.scan()
        documents = {
            "scenario.json": receipt, PROOF.S5_CONTROL_SCAN: control_scan, PROOF.S5_WORKER_SCAN: worker_scan,
            PROOF.S5_GRANT: {"kind": "cluster.policy.secrets", "allowed": True, "nodeUUID": WORKER, "projectUUID": self.project},
        }

        original, reduced, down_id, rm_id = (str(uuid.uuid4()) for _ in range(4))
        replicas = [str(uuid.uuid4()), str(uuid.uuid4())]
        instances = [str(uuid.uuid4()), str(uuid.uuid4())]

        def status(operation, generation, count):
            return {"kind": "status.cluster.project", "projectUUID": self.project, "operationUUID": operation,
                    "replicas": [
                        {"service": "api", "index": i, "nodeUUID": WORKER, "placementID": replicas[i],
                         "assignmentGeneration": generation, "assignmentOutcome": "executed", "observationStatus": "observed",
                         "observation": {"lifecycle": "running", "resourceUUID": replicas[i],
                                         "runtimeInstanceUUID": instances[i], "observedAtMilliseconds": 2_000 * generation + 1_000}}
                        for i in range(count)
                    ]}

        def event(kind, operation):
            return {"id": str(uuid.uuid4()), "type": "cluster.secret." + kind, "clusterOperationUUID": operation, "cursor": kind,
                    "position": 1 if kind == "delivered" else 3, "source": "cluster",
                    "timestamp": "1970-01-01T00:00:02Z" if kind == "delivered" else "1970-01-01T00:00:06Z",
                    "payloadJSONRedacted": PROOF.encoded({
                        "nodeUUID": WORKER, "clusterOperationUUID": operation, "name": "API_TEST_VALUE",
                    }).decode()}

        documents.update({
            PROOF.S5_BEFORE: status(original, 1, 2), PROOF.S5_AFTER: status(reduced, 2, 1),
            PROOF.S5_SCALE_DOWN: {"projectUUID": self.project, "operationUUID": reduced,
                                 "clusterPlanSHA256": "c" * 64, "manifestSHA256": "e" * 64,
                                 "nodes": [{"nodeUUID": WORKER, "outcome": {"status": "executed"}}]},
            PROOF.S5_WORKER_EVENTS: {"kind": "cluster.events", "schemaVersion": 1, "status": "ready",
                                    "cursorSchemaVersion": 1, "mode": "cursor-page", "nextCursor": "revoked",
                                    "events": [event("delivered", original),
                                               {**event("delivered", original), "cursor": "second", "position": 2},
                                               event("revoked", reduced)]},
        })

        cleanup_receipt = {"schemaVersion": 1, "receiptBinding": self.config, "projectUUID": self.project,
                           "manifestSHA256": self.config["secretScaleDownManifestSHA256"], "disposition": "completed"}
        down = {**cleanup_receipt, "kind": "hostwright-cluster-teardown", "operationUUID": down_id,
                "clusterPlanSHA256": "b" * 64, "nodes": [{"nodeUUID": WORKER, "status": "executed"}]}
        removal = {**cleanup_receipt, "kind": "hostwright-cluster-removal", "operationUUID": rm_id,
                   "clusterPlanSHA256": "a" * 64, "downOperationUUID": down_id, "downPlanSHA256": down["clusterPlanSHA256"],
                   "nodePlans": [{"nodeUUID": WORKER, "assignmentGeneration": 3, "nodePlanSHA256": "c" * 64}],
                   "completedNodes": [WORKER]}

        def collect():
            captures = {name: PROOF.encoded(document) for name, document in documents.items()}
            captures.update({"transcript.txt": b"reviewed S5 transcript", "screen.mov": b"reviewed capture"})
            return PROOF.collect_scenario(
                self.config, "S5", set(captures), lambda member: io.BytesIO(captures[member.split("/")[1]]), self.patterns,
            )

        with self.assertRaisesRegex(PROOF.Rejected, "pre-grant policy refusal"):
            collect()
        checks["deny-before-grant"] = PROOF.S5_DENIAL
        documents[PROOF.S5_DENIAL] = {
            "schemaVersion": 1, "kind": "hostwright-cluster-secret-policy-refusal", "receiptBinding": self.config,
            "projectUUID": self.project, "manifestSHA256": "d" * 64, "diagnostic": PROOF.S5_POLICY_REFUSAL.copy(),
        }
        with self.assertRaisesRegex(PROOF.Rejected, "S5 proof requires completed Down and removal"):
            collect()
        documents.update({PROOF.S2_TEARDOWN: down, PROOF.S2_REMOVAL: removal})
        result, members = collect()
        self.assertEqual(result, "passed")
        self.assertEqual(members[f"S5/{PROOF.S2_REMOVAL}"]["workloadCleanup"],
                         {"projectUUID": self.project, "deploymentOperationUUID": reduced,
                          "downOperationUUID": down_id, "removalOperationUUID": rm_id})
        for item, changed, message in ((down, {"manifestSHA256": "d" * 64}, "verified Down receipt"),
                                       (down, {"operationUUID": reduced}, "verified Down receipt"),
                                       (down, {"operationUUID": original}, "verified Down receipt"),
                                       (removal, {"operationUUID": original}, "removal requires an operation distinct from Up"),
                                       (removal, {"downOperationUUID": original}, "does not match the verified Down"),
                                       (removal, {"completedNodes": []}, "removal has missing nodes")):
            with self.subTest(cleanup=changed), patch.dict(item, changed):
                with self.assertRaisesRegex(PROOF.Rejected, message):
                    collect()
        with tempfile.TemporaryDirectory() as root:
            capture = Path(root)
            (capture / "S5").mkdir()
            for name in (PROOF.S5_GRANT, PROOF.S5_BEFORE, PROOF.S5_AFTER, PROOF.S5_SCALE_DOWN):
                (capture / "S5" / name).write_bytes(PROOF.encoded(documents[name]))
            deployment, cleanup_dir = PROOF.captured_workload_for_cleanup(capture, self.config, secret=True)
            self.assertEqual(cleanup_dir, capture / "S5")
            self.assertEqual(deployment["operationUUID"], reduced)
            self.assertEqual(deployment["nodePlans"], [{"nodeUUID": WORKER}])
            self.assertEqual(PROOF.workload_manifest_pin(self.config, secret=True), "e" * 64)
            control_placement = str(uuid.uuid4())
            running_worker_replica = documents[PROOF.S5_BEFORE]["replicas"][0]
            control_replica = {**running_worker_replica, "nodeUUID": CONTROL, "index": 2, "placementID": control_placement,
                               "observation": {**running_worker_replica["observation"], "resourceUUID": control_placement,
                                               "runtimeInstanceUUID": str(uuid.uuid4())}}
            both_nodes = {**documents[PROOF.S5_BEFORE],
                          "replicas": [*documents[PROOF.S5_BEFORE]["replicas"], control_replica]}
            (capture / "S5" / PROOF.S5_BEFORE).write_bytes(PROOF.encoded(both_nodes))
            confirmation = documents[PROOF.S5_SCALE_DOWN]
            (capture / "S5" / PROOF.S5_SCALE_DOWN).write_bytes(PROOF.encoded({
                **confirmation, "nodes": [*confirmation["nodes"], {"nodeUUID": CONTROL, "outcome": {"status": "executed"}}],
            }))
            deployment, _ = PROOF.captured_workload_for_cleanup(capture, self.config, secret=True)
            self.assertEqual(deployment["nodePlans"], [{"nodeUUID": WORKER}])
        for filename, message in ((PROOF.S5_DENIAL, "approved manifest"), (PROOF.S5_SCALE_DOWN, "approved scale-down manifest")):
            with self.subTest(receipt=filename), patch.dict(documents[filename], {"manifestSHA256": "f" * 64}):
                with self.assertRaisesRegex(PROOF.Rejected, message):
                    collect()
        documents[PROOF.S5_DENIAL]["diagnostic"]["code"] = "HW-DAEMON-103"
        with self.assertRaisesRegex(PROOF.Rejected, "pre-grant policy refusal"):
            collect()
        documents[PROOF.S5_DENIAL]["diagnostic"] = PROOF.S5_POLICY_REFUSAL.copy()
        documents[PROOF.S5_GRANT]["projectUUID"] = CONTROL
        with self.assertRaisesRegex(PROOF.Rejected, "for the exact project"):
            collect()
        documents[PROOF.S5_GRANT]["projectUUID"] = self.project
        documents[PROOF.S5_WORKER_SCAN]["nodeUUID"] = CONTROL
        with self.assertRaisesRegex(PROOF.Rejected, "control and granted worker"):
            collect()
        documents[PROOF.S5_WORKER_SCAN]["nodeUUID"] = WORKER
        documents[PROOF.S5_AFTER] = status(reduced, 2, 2)
        with self.assertRaisesRegex(PROOF.Rejected, "must remove a granted worker replica"):
            collect()
        documents[PROOF.S5_AFTER] = status(reduced, 2, 1)
        documents[PROOF.S5_AFTER]["replicas"][0]["observation"]["runtimeInstanceUUID"] = str(uuid.uuid4())
        with self.assertRaisesRegex(PROOF.Rejected, "exact retained replicas"):
            collect()
        documents[PROOF.S5_AFTER] = status(reduced, 2, 1)
        documents[PROOF.S5_SCALE_DOWN]["operationUUID"] = original
        with self.assertRaisesRegex(PROOF.Rejected, "exact new operation"):
            collect()
        documents[PROOF.S5_SCALE_DOWN]["operationUUID"] = reduced
        documents[PROOF.S5_WORKER_EVENTS]["events"][-1] = event("revoked", original)
        with self.assertRaisesRegex(PROOF.Rejected, "matching delivery before scale-down revocation"):
            collect()
        documents[PROOF.S5_WORKER_EVENTS]["events"][-1] = event("revoked", reduced)
        self.assertEqual(collect()[0], "passed")
        page = documents[PROOF.S5_WORKER_EVENTS]
        ordered = page["events"]
        with patch.dict(ordered[1], {"id": ordered[0]["id"]}):
            with self.assertRaisesRegex(PROOF.Rejected, "distinct secret event IDs"):
                collect()
        for invalid in (ordered[1:],
                        [*ordered, {**ordered[-1], "id": str(uuid.uuid4()), "cursor": "duplicate", "position": 4}],
                        [ordered[0], {**ordered[1], "payloadJSONRedacted":
                            ordered[1]["payloadJSONRedacted"].replace("API_TEST_VALUE", "OTHER")}, ordered[2]]):
            with patch.dict(page, {"events": invalid, "nextCursor": invalid[-1]["cursor"]}):
                with self.assertRaisesRegex(PROOF.Rejected, "one canary delivery per worker replica"):
                    collect()
        page["events"] = list(reversed(ordered))
        page["nextCursor"] = "delivered"
        with self.assertRaisesRegex(PROOF.Rejected, "forward worker event positions"):
            collect()
        page["events"] = [{**entry, "position": position} for position, entry in enumerate(page["events"], start=1)]
        with self.assertRaisesRegex(PROOF.Rejected, "delivery before scale-down revocation"):
            collect()
        page["events"] = ordered
        page["nextCursor"] = "revoked"
        self.assertEqual(collect()[0], "passed")
        for name, window in (
            (PROOF.S5_WORKER_SCAN, {"startedAtMilliseconds": 2_999, "finishedAtMilliseconds": 3_500}),
            (PROOF.S5_WORKER_SCAN, {"startedAtMilliseconds": 3_500, "finishedAtMilliseconds": 6_001}),
            (PROOF.S5_CONTROL_SCAN, {"startedAtMilliseconds": 4_400, "finishedAtMilliseconds": 5_001}),
            (PROOF.S5_CONTROL_SCAN, {"startedAtMilliseconds": 3_999, "finishedAtMilliseconds": 4_500}),
        ):
            with self.subTest(scan=name, window=window), patch.dict(documents[name], {"captureWindow": window}):
                with self.assertRaisesRegex(PROOF.Rejected, "S5 surface scans must run while the bindings are active"):
                    collect()
        del documents[PROOF.S5_WORKER_SCAN]["surfaces"]["state"]
        with self.assertRaisesRegex(PROOF.Rejected, "must cover logs"):
            collect()


class WorkerImageTrustEvidenceTests(unittest.TestCase):
    def test_s6_binds_the_running_worker_image_to_both_trust_receipts(self):
        project = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        placement = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
        instance = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
        operation = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
        signed_digest = "sha256:" + "a" * 64
        unsigned_digest = "sha256:" + "b" * 64
        checks = {"signed-worker-image": PROOF.S6_IMAGE, "control-only-trust": "transcript.txt",
                  "unsigned-refused": PROOF.S6_DENIAL}
        nodes = {node: {"stateSHA256": "a" * 64, "auditHeadSHA256": "b" * 64, "eventCursor": 1}
                 for node in (CONTROL, WORKER)}
        receipt = fixture_receipt("S6", "passed", checks, nodes)
        trust = {"apiVersion": "hostwright.dev/image-trust/v1", "projectID": "project-proof",
                 "serviceName": "web", "policySHA256": "c" * 64}
        ownership = {"providerID": "apple-containerization", "projectUUID": project, "resourceUUID": placement}
        container = {"runtimeID": instance, "imageID": signed_digest, "lifecycle": "running", "ownership": ownership}
        image = {"schemaVersion": 1, "providerID": "apple-containerization", "capabilitySHA256": "a" * 64,
                 "inventorySHA256": "b" * 64, "container": container}
        status = {"kind": "status.cluster.project", "projectUUID": project, "projectName": "proof", "operationUUID": operation,
                  "nextReplicaOffset": None, "replicas": [{"service": "web", "index": 0, "nodeUUID": WORKER,
                  "placementID": placement, "assignmentGeneration": 1, "assignmentOutcome": "executed", "observationStatus": "observed",
                  "observation": {"lifecycle": "running", "resourceUUID": placement, "runtimeInstanceUUID": instance,
                                  "observedAtMilliseconds": 1}}]}
        verification = {"discoveryID": project, "operationGroupID": operation, "evidenceGraphSHA256": "e" * 64,
                        "matchedAuthorityIDs": ["release"], "threshold": 1}
        signed = {**trust, "operation": "verify", "status": "passed", "descriptorDigest": signed_digest,
                  "details": verification}
        unsigned = {**trust, "operation": "status", "status": "unverified", "descriptorDigest": unsigned_digest,
                    "details": {"activeException": None, "latestVerification": None}}
        diagnostic = {"kind": "error", "code": "HW-IMAGE-004", "exitCode": 71,
                      "message": f"No current image trust for project project-proof, service web, digest {unsigned_digest}, "
                                 f"policy {trust['policySHA256']}, workers {WORKER}."}
        with tempfile.TemporaryDirectory() as directory:
            manifest = Path(directory) / "unsigned.yaml"
            manifest.write_text("project: proof")
            pin = hashlib.sha256(manifest.read_bytes()).hexdigest()
            with patch.object(PROOF, "command_result", return_value=(71, PROOF.encoded(diagnostic))) as command:
                denial = PROOF.observe_s6_denial("hostwright", manifest, pin, CONFIG)
            command.assert_called_once_with(
                ["hostwright", "up", str(manifest.resolve()), "--cluster", "--dry-run", "--json", "--manifest-sha256", pin],
                timeout=90, label="S6 unsigned Up preview", exit_codes=(71,), standard_error=True,
            )
            live = {**CONFIG, "mode": "live", "tier": "T4"}
            with patch.object(PROOF, "command_result", return_value=(71, PROOF.encoded(diagnostic))) as command:
                live_denial = PROOF.observe_s6_denial("hostwright", manifest, pin, live)
            self.assertEqual(live_denial["receiptBinding"], live)
            command.assert_called_once_with(
                ["hostwright", "up", str(manifest.resolve()), "--cluster", "--dry-run", "--json",
                 "--manifest-sha256", pin, "--runtime-provider", "containerization"],
                timeout=90, label="S6 unsigned Up preview", exit_codes=(71,), standard_error=True,
            )
            with patch.object(PROOF, "command_result", return_value=(71, PROOF.encoded({**diagnostic, "code": "HW-SECRET-005"}))):
                with self.assertRaisesRegex(PROOF.Rejected, "delegated image-trust refusal"):
                    PROOF.observe_s6_denial("hostwright", manifest, pin, CONFIG)
        documents = {PROOF.S6_SIGNED_TRUST: signed, PROOF.S6_UNSIGNED_TRUST: unsigned,
                     PROOF.S6_STATUS: status, PROOF.S6_IMAGE: image, PROOF.S6_DENIAL: denial}
        entries = {name: PROOF.encoded(value) for name, value in {**documents, "scenario.json": receipt}.items()}
        entries.update({"transcript.txt": b"local capture fixture", "screen.mp4": b"reviewed video fixture"})
        outcome, _ = PROOF.collect_scenario(CONFIG, "S6", entries.keys(), lambda member: io.BytesIO(entries[member.split("/")[1]]), ())
        self.assertEqual(outcome, "passed")
        recording = {**image, "providerID": "hostwright-test-recording-v1",
                     "container": {**container, "ownership": {**ownership, "providerID": "apple-container-cli"}}}
        recorded = {**documents, PROOF.S6_IMAGE: recording}
        PROOF.validate_worker_image_trust(receipt, recorded, CONFIG)
        with self.assertRaisesRegex(PROOF.Rejected, "only evidence for a T3"):
            PROOF.validate_worker_image_trust(receipt, recorded, {**CONFIG, "mode": "live", "tier": "T4"})
        with self.assertRaisesRegex(PROOF.Rejected, "Hostwright-owned"):
            PROOF.validate_worker_image_trust(receipt, {**documents, PROOF.S6_IMAGE: {
                **image, "providerID": "hostwright-test-recording-v1"}}, CONFIG)
        for name, replacement, message in (
            (PROOF.S6_DENIAL, {**denial, "diagnostic": {**diagnostic, "message": diagnostic["message"].replace(WORKER, CONTROL)}},
             "exact unsigned digest, policy, project, service and worker"),
            (PROOF.S6_DENIAL, {**denial, "diagnostic": {**diagnostic, "message": diagnostic["message"].replace(unsigned_digest, signed_digest)}},
             "exact unsigned digest, policy, project, service and worker"),
            (PROOF.S6_IMAGE, {**image, "container": {**container, "imageID": unsigned_digest}}, "exact verified digest"),
            (PROOF.S6_IMAGE, {**image, "container": {**container, "runtimeID": operation}}, "replica identity"),
            (PROOF.S6_STATUS, {**status, "replicas": [{**status["replicas"][0], "nodeUUID": CONTROL}]}, "replica identity"),
            (PROOF.S6_SIGNED_TRUST, {**signed, "details": {**verification, "discoveryID": None}}, "cached evidence graph"),
            (PROOF.S6_SIGNED_TRUST, {**signed, "details": {**verification, "threshold": True}}, "distinct matched authorities"),
            (PROOF.S6_SIGNED_TRUST, {**signed, "details": {**verification, "threshold": 2}}, "distinct matched authorities"),
            (PROOF.S6_SIGNED_TRUST, {**signed, "details": {**verification, "matchedAuthorityIDs": ["release", "release"]}},
             "distinct matched authorities"),
            (PROOF.S6_UNSIGNED_TRUST, {**unsigned, "details": {"activeException": {}}}, "no active trust exception"),
            (PROOF.S6_UNSIGNED_TRUST, {**unsigned, "descriptorDigest": signed_digest}, "distinct pinned image digests"),
            (PROOF.S6_UNSIGNED_TRUST, {**unsigned, "policySHA256": "d" * 64}, "same project, service, and policy"),
            (PROOF.S6_UNSIGNED_TRUST, {**unsigned, "details": {"activeException": None,
                "latestVerification": {"outcome": "passed"}}}, "differs from its verification record"),
        ):
            with self.subTest(name=name, message=message), self.assertRaisesRegex(PROOF.Rejected, message):
                PROOF.validate_worker_image_trust(receipt, {**documents, name: replacement}, CONFIG)


class DrainEvidenceTests(unittest.TestCase):
    def captures(self):
        project, stateful, scheduled = ("11111111-2222-3333-4444-55555555555" + value for value in "123")
        before, drained, queue_op, preview_op = ("11111111-2222-3333-4444-55555555555" + value for value in "4567")
        confirmation = "a" * 64
        receipt = fixture_receipt("S9", "passed", {
            "stateless-moved": PROOF.S9_COMPLETION, "stateful-refusal": PROOF.S9_QUEUE_REFUSAL, "uncordon": PROOF.S9_UNCORDON,
        }, {node: {"stateSHA256": "b" * 64, "auditHeadSHA256": "c" * 64, "eventCursor": 1} for node in (CONTROL, WORKER)})
        drain = {"projectUUID": project.upper(), "nodeUUID": WORKER.upper(), "drainPlanSHA256": confirmation}
        source = {"serviceName": "api", "replicaIndex": 0, "nodeUUID": WORKER.upper(), "epoch": 1}
        destination = {**source, "nodeUUID": CONTROL.upper(), "epoch": 2}
        source_plan = {"operationUUID": "11111111-2222-3333-4444-555555555559", "assignmentGeneration": 3,
                       "nodePlanSHA256": "b" * 64}
        destination_plan = {"nodeUUID": CONTROL.upper(), "operationUUID": drained.upper(), "assignmentGeneration": 2,
                            "nodePlanSHA256": "c" * 64}
        empty_preview = {"kind": "node.drain.preview", "admitted": [], "held": [], "statefulServices": [],
                         "destinations": [], "heldForDestination": [], "destinationPlans": []}

        def status(proj, operation, service, node, epoch, moment):
            placement = PROOF.s2_placement_id(proj, service, 0, node, epoch)
            return {
                "kind": "status.cluster.project", "projectUUID": proj.upper(), "operationUUID": operation.upper(),
                "replicas": [{
                    "service": service, "index": 0, "nodeUUID": node.upper(), "placementID": placement.upper(),
                    "assignmentGeneration": 2, "assignmentOutcome": "executed", "observationStatus": "observed",
                    "observation": {
                        "lifecycle": "running", "resourceUUID": placement.upper(), "observedAtMilliseconds": moment,
                        "runtimeInstanceUUID": str(uuid.uuid5(uuid.UUID(placement), "test-runtime")),
                    },
                }],
            }

        return {
            "scenario.json": receipt,
            PROOF.S9_BEFORE: status(project, before, "api", WORKER, 1, 100),
            PROOF.S9_PREVIEW: {**empty_preview, **drain, "operationUUID": before.upper(), "admitted": [source],
                               "destinations": [{"source": source, "destination": destination}], "sourceStop": source_plan,
                               "destinationPlans": [destination_plan]},
            PROOF.S9_COMPLETION: {"kind": "node.drain", **drain, "sourceStopped": True,
                                  "destinationsStarted": [CONTROL.upper()], "remainingSourceReplicas": 0},
            PROOF.S9_AFTER: status(project, drained, "api", CONTROL, 2, 200),
            PROOF.S9_QUEUE_BEFORE: status(stateful, queue_op, "queue", WORKER, 1, 200),
            PROOF.S9_QUEUE_REFUSAL: {**empty_preview, "projectUUID": stateful.upper(), "nodeUUID": WORKER.upper(),
                                     "operationUUID": queue_op.upper(), "statefulServices": ["queue"]},
            PROOF.S9_QUEUE_AFTER: status(stateful, queue_op, "queue", WORKER, 1, 300),
            PROOF.S9_UNCORDON: {"kind": "node.uncordon", "nodeUUID": WORKER, "cordoned": False},
            PROOF.S9_SCHEDULING: {
                "operationUUID": preview_op.upper(), "clusterPlanSHA256": "d" * 64,
                "placement": {"projectUUID": scheduled.upper(), "replicas": [
                    {"serviceName": "api", "replicaIndex": 0, "nodeUUID": WORKER.upper(), "epoch": 1},
                ]},
                "nodePlans": [{"nodeUUID": WORKER.upper(), "assignmentGeneration": 1, "nodePlanSHA256": "e" * 64}],
            },
        }

    def collect(self, documents):
        captures = {name: PROOF.encoded(document) for name, document in documents.items()}
        captures.update({"transcript.txt": b"recorded S9 commands", "screen.mov": b"reviewed capture"})
        return PROOF.collect_scenario(
            CONFIG, "S9", set(captures), lambda member: io.BytesIO(captures[member.split("/")[1]]), (),
        )

    def test_s9_binds_movement_queue_refusal_and_uncordon(self):
        result, members = self.collect(self.captures())
        self.assertEqual(result, "passed")
        self.assertTrue({f"S9/{name}" for name in PROOF.S9_RECEIPTS} <= members.keys())

    def test_s9_refuses_partial_or_unrelated_captures(self):
        changes = [
            (PROOF.S9_COMPLETION, ("drainPlanSHA256",), "d" * 64, "does not match the preview"),
            (PROOF.S9_COMPLETION, ("sourceStopped",), False, "did not execute"),
            (PROOF.S9_COMPLETION, ("destinationsStarted",), [WORKER], "did not execute"),
            (PROOF.S9_PREVIEW, ("destinations", 0, "destination", "epoch"), 3, "does not move"),
            (PROOF.S9_PREVIEW, ("destinationPlans", 0, "nodeUUID"), WORKER, "destination plans"),
            (PROOF.S9_AFTER, ("operationUUID",), WORKER, "did not move"),
            (PROOF.S9_AFTER, ("replicas", 0, "assignmentGeneration"), 4, "did not move"),
            (PROOF.S9_AFTER, ("replicas", 0, "observationStatus"), "last-known", "current executed assignment"),
            (PROOF.S9_QUEUE_AFTER, ("replicas", 0, "assignmentGeneration"), 3, "retain its original"),
            (PROOF.S9_QUEUE_AFTER, ("replicas", 0, "observation", "runtimeInstanceUUID"), WORKER, "retain its original"),
            (PROOF.S9_QUEUE_REFUSAL, ("statefulServices",), ["api"], "queue-specific"),
            (PROOF.S9_QUEUE_REFUSAL, ("operationUUID",), WORKER, "queue-specific"),
            (PROOF.S9_UNCORDON, ("nodeUUID",), CONTROL, "same worker"),
            (PROOF.S9_UNCORDON, ("cordoned",), 0, "same worker"),
        ]
        for filename, keys, value, message in changes:
            with self.subTest(filename=filename, keys=keys):
                documents = self.captures()
                subject = documents[filename]
                for key in keys[:-1]:
                    subject = subject[key]
                subject[keys[-1]] = value
                with self.assertRaisesRegex(PROOF.Rejected, message):
                    self.collect(documents)

    def test_s9_requires_distinct_moved_instance_and_keeps_the_queue_instance(self):
        documents = self.captures()
        source = documents[PROOF.S9_BEFORE]["replicas"][0]["observation"]
        destination = documents[PROOF.S9_AFTER]["replicas"][0]["observation"]
        destination["runtimeInstanceUUID"] = source["runtimeInstanceUUID"]
        with self.assertRaisesRegex(PROOF.Rejected, "did not move"):
            self.collect(documents)

        documents = self.captures()
        for key in (PROOF.S9_QUEUE_BEFORE, PROOF.S9_QUEUE_AFTER):
            del documents[key]["replicas"][0]["observation"]["runtimeInstanceUUID"]
        with self.assertRaisesRegex(PROOF.Rejected, "running observation of the exact placement and runtime instance"):
            self.collect(documents)

    def test_s9_native_lifetime_is_limited_to_the_t3_control_destination(self):
        documents = self.captures()
        after = documents[PROOF.S9_AFTER]
        sample = after["replicas"][0]["observation"]
        sample["appleInstance"] = {
            "identifier": "hostwright-v2-proof-api-" + "a" * 32,
            "timestamps": {"createdAt": "1970-01-01T00:00:00.110Z", "startedAt": "1970-01-01T00:00:00.130Z"},
        }
        with self.assertRaisesRegex(PROOF.Rejected, "unambiguous"):
            self.collect(documents)
        del sample["runtimeInstanceUUID"]
        self.assertEqual(self.collect(documents)[0], "passed")
        with self.assertRaisesRegex(PROOF.Rejected, "T3 control destination"):
            PROOF.validate_drain(documents["scenario.json"], documents, {**CONFIG, "tier": "T4", "mode": "live"})
        with self.assertRaisesRegex(PROOF.Rejected, "T3 control destination"):
            PROOF.drain_status(after, after["projectUUID"].lower(), recording_control=WORKER)
        sample["appleInstance"]["timestamps"]["startedAt"] = "1970-01-01T00:00:00.201Z"
        with self.assertRaisesRegex(PROOF.Rejected, "lifetime"):
            self.collect(documents)

    def test_s9_requires_new_placement_on_the_uncordoned_worker(self):
        documents = self.captures()
        scheduling = documents[PROOF.S9_SCHEDULING]
        scheduling["placement"]["replicas"][0]["nodeUUID"] = CONTROL
        scheduling["nodePlans"][0]["nodeUUID"] = CONTROL
        with self.assertRaisesRegex(PROOF.Rejected, "using the uncordoned worker"):
            self.collect(documents)


class PartitionEvidenceTests(unittest.TestCase):
    def capture_source_traffic(self, config, project, instance):
        challenge = "d" * 64
        routes = []

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                routes.append(self.path)
                nonce = self.path.removeprefix("/proof-http?nonce=")
                echoed = nonce if len(routes) == 1 else "0" * 64
                body = f"{challenge}\n{echoed}".encode("ascii")
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_):
                pass

        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            port = server.server_address[1]
            serving = threading.Thread(target=server.serve_forever)
            serving.start()
            try:
                with patch.object(PROOF.time, "time_ns", side_effect=[35_000_000_000, 36_000_000_000]):
                    report = PROOF.observe_s10_traffic(project, WORKER, instance, "127.0.0.1", port, challenge, config)
                with self.assertRaisesRegex(PROOF.Rejected, "fresh nonce"):
                    PROOF.observe_s10_traffic(project, WORKER, instance, "127.0.0.1", port, challenge, config)
                self.assertEqual(routes[0], f"/proof-http?nonce={report['nonce']}")
                self.assertNotEqual(routes[0], routes[1])
                return report
            finally:
                server.shutdown()
                serving.join()

    def test_requires_running_replacement_while_source_is_unknown_and_keeps_exact_queue(self):
        self.verify_partition(replacement_on_control=False)

    def test_accepts_the_control_destination_with_one_enrolled_worker(self):
        self.verify_partition(replacement_on_control=True)

    def verify_partition(self, *, replacement_on_control):
        project, original, successor, web, web_instance, queue, queue_instance, moved, moved_instance, extra = (
            str(uuid.UUID(int=i)) for i in range(21, 31)
        )
        destination = CONTROL if replacement_on_control else extra
        config = CONFIG if replacement_on_control else {**CONFIG, "workerNodeUUIDs": [WORKER, destination]}
        unknown_node = str(uuid.UUID(int=31))


        def replica(service, node, placement, instance, generation, observed_at=10_500):
            return {"service": service, "index": 0, "nodeUUID": node, "placementID": placement,
                    "assignmentGeneration": generation, "assignmentOutcome": "executed", "observationStatus": "observed",
                    "observation": {"lifecycle": "running", "resourceUUID": placement, "runtimeInstanceUUID": instance,
                                    "observedAtMilliseconds": observed_at}}

        def status(operation, *replicas):
            return {"kind": "status.cluster.project", "projectUUID": project, "operationUUID": operation, "replicas": list(replicas)}

        stateful = replica("queue", WORKER, queue, queue_instance, 4)
        source = replica("web", WORKER, web, web_instance, 4)
        # A destination's first assignment starts at one even when the source had several generations.
        target = replica("web", destination, moved, moved_instance, 1, 30_500)
        isolated_queue = {key: value for key, value in stateful.items() if key != "observation"}
        isolated_queue.update(assignmentOutcome="unreachable", observationStatus="unavailable")
        snapshots = {
            "before": status(original, source, stateful),
            "unknown": status(successor, target, isolated_queue),
            "recovered": status(successor, replica("web", destination, moved, moved_instance, 1, 40_500),
                                replica("queue", WORKER, queue, queue_instance, 5, 40_750)),
        }
        source_stop = {
            "kind": "node.replacement.status", "projectUUID": project, "sourceNodeUUID": WORKER,
            "baseOperationUUID": original, "operationUUID": successor,
            "sourceStopStatus": "verified", "status": "completed", "nodeOutcomes": {destination: "executed"},
            "automaticReplacementConfigured": False,
            "isolatedSourceStop": {"previousGeneration": 4, "fenceGeneration": 5, "planSHA256": "c" * 64},
        }
        documents = {}
        for sequence, (stage, condition) in enumerate(PROOF.S10_STAGES.items(), start=1):
            sampled = roster()
            if not replacement_on_control:
                sampled["nodes"].append({**sampled["nodes"][0], "nodeUUID": destination, "condition": "Ready"})
            sampled["nodes"][0]["condition"] = condition
            with (patch.object(PROOF, "read_roster", return_value=sampled),
                  patch.object(PROOF, "read_project_status", return_value=snapshots.get(stage)) as read_status,
                  patch.object(PROOF, "command_output", return_value=PROOF.encoded(source_stop)) as read_stop,
                  patch.object(PROOF.time, "time_ns", side_effect=[sequence * 10_000_000_000, sequence * 10_000_000_000 + 1_000_000_000])):
                documents[f"partition-{stage}.json"] = PROOF.observe_s10("hostwright", project, WORKER, stage, config)
                self.assertEqual(read_status.call_count, int(stage != "not-ready"))
                if stage == "recovered":
                    read_stop.assert_called_once_with(
                        ["hostwright", "node", "drain", WORKER, "--project", project, "--replacement-plan", "--json"],
                        timeout=45, label="hostwright node drain --replacement-plan",
                    )
                else:
                    read_stop.assert_not_called()

        documents[PROOF.S10_TRAFFIC] = self.capture_source_traffic(config, project, web_instance)
        checks = {"worker-serving": PROOF.S10_TRAFFIC, "not-ready-then-unknown": "partition-unknown.json",
                  "stateless-replaced": "partition-unknown.json", "superseded-stopped": "partition-recovered.json",
                  "stateful-singleton": "native-queue.txt"}
        evidence = {node: {"stateSHA256": "a" * 64, "auditHeadSHA256": "b" * 64, "eventCursor": 1}
                    for node in (CONTROL, WORKER, destination)}
        receipt = fixture_receipt("S10", "passed", checks, evidence)
        receipt["receiptBinding"] = {"scenarioID": "S10", **config}

        def collect(observations, scenario_receipt=receipt):
            files = {name: PROOF.encoded(value) for name, value in observations.items()}
            files.update({name: b"fixture evidence" for name in ("transcript.txt", "native-queue.txt", "screen.mp4")})
            files["scenario.json"] = PROOF.encoded(scenario_receipt)
            return PROOF.collect_scenario(config, "S10", set(files), lambda member: io.BytesIO(files[member[4:]]), ())

        outcome, members = collect(documents)
        self.assertEqual(outcome, "passed")
        named = copy.deepcopy(documents)
        for stage in ("partition-unknown.json", "partition-recovered.json"):
            sample = named[stage]["status"]["replicas"][0]["observation"]
            del sample["runtimeInstanceUUID"]
            sample["appleInstance"] = {
                "identifier": "hostwright-v2-proof-web-" + "a" * 32,
                "timestamps": {"createdAt": "1970-01-01T00:00:26Z", "startedAt": "1970-01-01T00:00:27Z"},
            }
        if replacement_on_control:
            self.assertEqual(collect(named)[0], "passed")
            sample["appleInstance"]["timestamps"]["startedAt"] = "1970-01-01T00:00:36Z"
            with self.assertRaisesRegex(PROOF.Rejected, "retain the replacement"):
                collect(named)
        else:
            with self.assertRaisesRegex(PROOF.Rejected, "only on the T3 control"):
                collect(named)
        self.assertEqual(members["S10/partition-recovered.json"].get("captureWindow"),
                         {"startedAtMilliseconds": 10_000, "finishedAtMilliseconds": 41_000})
        skewed = PROOF.decode(PROOF.encoded(documents))
        skewed["partition-before.json"]["status"]["replicas"][0]["observation"]["observedAtMilliseconds"] = 9_000
        skewed["partition-recovered.json"]["status"]["replicas"][1]["observation"]["observedAtMilliseconds"] = 42_000
        self.assertEqual(collect(skewed)[0], "passed")
        if replacement_on_control:
            skewed["partition-unknown.json"]["status"]["replicas"][0]["observation"]["observedAtMilliseconds"] = 29_999
            with self.assertRaisesRegex(PROOF.Rejected, "unknown replica observation is outside"):
                collect(skewed)

        delayed = {**documents, "partition-unknown.json": {**documents["partition-unknown.json"], "status": snapshots["before"]}}
        with self.assertRaisesRegex(PROOF.Rejected, "sole source placement"):
            collect(delayed)
        for file, path, value, reason in (
            ("partition-unknown.json", ("rosterAfter", "nodes", 0, "condition"), "Ready", "source worker Unknown"),
            ("partition-not-ready.json", ("startedAtMilliseconds",), 1, "phases must be ordered"),
            ("partition-unknown.json", ("status", "replicas", 0, "nodeUUID"), unknown_node, "exact running assignments"),
            ("partition-unknown.json", ("status", "replicas", 1, "assignmentOutcome"), "executed", "sole source placement"),
            ("partition-unknown.json", ("status", "replicas", 1, "assignmentGeneration"), 5, "sole source placement"),
            ("partition-unknown.json", ("status", "replicas", 1, "nodeUUID"), CONTROL, "sole source placement"),
            ("partition-recovered.json", ("status", "replicas", 1, "observation", "runtimeInstanceUUID"), web_instance, "original queue instance"),
            ("partition-recovered.json", ("status", "replicas", 1, "assignmentGeneration"), 4, "next source generation"),
            ("partition-recovered.json", ("status", "replicas", 0, "assignmentGeneration"), 2, "same destination generation"),
            ("partition-recovered.json", ("status", "replicas", 0, "observation", "observedAtMilliseconds"), 30_500, "fresh observation"),
            ("partition-before.json", ("status", "replicas", 0, "observation", "observedAtMilliseconds"), 8_999, "before replica observation is outside"),
            ("partition-unknown.json", ("status", "replicas", 0, "observation", "observedAtMilliseconds"), 28_999, "unknown replica observation is outside"),
            ("partition-recovered.json", ("status", "replicas", 1, "observation", "observedAtMilliseconds"), 42_001, "recovered replica observation is outside"),
            ("partition-recovered.json", ("sourceStop",), None, "verified source stop receipt"),
            ("partition-recovered.json", ("sourceStop", "operationUUID"), original, "exact replacement operation"),
            ("partition-recovered.json", ("sourceStop", "sourceNodeUUID"), destination, "exact replacement operation"),
            ("partition-recovered.json", ("sourceStop", "sourceStopStatus"), "pending", "verified source stop receipt"),
            ("partition-recovered.json", ("sourceStop", "isolatedSourceStop", "previousGeneration"), 3, "exact former generation"),
            ("partition-recovered.json", ("sourceStop", "isolatedSourceStop", "fenceGeneration"), 6, "successor fence"),
            ("partition-recovered.json", ("sourceStop", "isolatedSourceStop", "planSHA256"), "", "stop plan"),
            (PROOF.S10_TRAFFIC, ("runtimeInstanceUUID",), moved_instance, "original source instance"),
            (PROOF.S10_TRAFFIC, ("startedAtMilliseconds",), 31_000, "after the Unknown observation"),
            (PROOF.S10_TRAFFIC, ("finishedAtMilliseconds",), 40_000, "before recovery"),
            (PROOF.S10_TRAFFIC, ("address",), "203.0.113.7", "private or loopback"),
            (PROOF.S10_TRAFFIC, ("responseSHA256",), "0" * 64, "exact challenge and nonce"),
        ):
            with self.subTest(path=path):
                tampered = PROOF.decode(PROOF.encoded(documents))
                location = tampered[file]
                for part in path[:-1]:
                    location = location[part]
                location[path[-1]] = value
                with self.assertRaisesRegex(PROOF.Rejected, reason):
                    collect(tampered)
        collapsed = {**receipt, "checks": {**checks, "worker-serving": "native-queue.txt"}}
        with self.assertRaisesRegex(PROOF.Rejected, "local traffic observation"):
            collect(documents, collapsed)
        manual_stop = {**receipt, "checks": {**checks, "superseded-stopped": "transcript.txt"}}
        with self.assertRaisesRegex(PROOF.Rejected, "receipt captured after the source reconnects"):
            collect(documents, manual_stop)


class WorkerRemovalEvidenceTests(unittest.TestCase):
    def setUp(self):
        # Public CLI envelopes in ClusterNodeRemoveCommand and ClusterWorkerResetCommand.
        self.documents = {
            PROOF.S12_REMOVAL: {
                "kind": "node.remove", "condition": "Revoked", "nodeUUID": WORKER,
                "clusterOperationUUID": "6e45de92-832e-4d12-979e-4f2aa04eef81",
                "membershipEpoch": 3, "revokedAtMilliseconds": 1_800_000_000_000,
            },
            PROOF.S12_RESET_PREVIEW: {
                "kind": "node.reset", "disposition": "preview", "nodeUUID": WORKER,
                "planSHA256": "a" * 64, "targets": 1,
            },
            PROOF.S12_RESET_COMPLETION: {
                "kind": "node.reset", "disposition": "completed", "nodeUUID": WORKER, "planSHA256": "a" * 64,
            },
        }
        checks = dict.fromkeys(PROOF.CHECKS["S12"], "transcript.txt")
        checks["credentials-revoked"] = PROOF.S12_REMOVAL
        checks["owned-only-reset"] = PROOF.S12_INVENTORY["after"]
        self.project = "fa77b971-3d4b-455e-8e45-c3fe1fcb2038"
        self.owned = {"id": "proof-s12-target", "configuration": {"labels": {
            "dev.hostwright.managed": "true", "dev.hostwright.project-uuid": self.project,
            "dev.hostwright.provider-id": "apple-container-cli",
        }, "initProcess": {"environment": ["TEST_ONLY_VALUE=never-emit-raw-inventory"]}},
            "status": {"state": "running", "startedDate": "2026-12-08T08:00:00Z"}}
        self.unrelated = {"id": "proof-s12-unrelated", "configuration": {"labels": {}},
                          "status": {"state": "running", "startedDate": "2026-12-08T08:01:00Z"}}
        self.revoked_at = self.documents[PROOF.S12_REMOVAL]["revokedAtMilliseconds"]
        for stage, rows, offset in (("before", [self.owned, self.unrelated], -4_000),
                                    ("after", [self.unrelated], 4_000)):
            with patch.object(PROOF.time, "time_ns", return_value=(self.revoked_at + offset) * 1_000_000):
                self.documents[PROOF.S12_INVENTORY[stage]] = self.observe(rows, stage)
        self.receipt = fixture_receipt("S12", "passed", checks, {
            node: {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}
            for node in (CONTROL, WORKER)
        })

    def observe(self, rows, stage):
        with patch.object(PROOF, "command_output", return_value=PROOF.encoded(rows)) as native:
            observation = PROOF.observe_s12_inventory(
                self.project, WORKER, self.owned["id"], self.unrelated["id"], stage, CONFIG)
        native.assert_called_once_with(["container", "list", "--all", "--format", "json"],
                                       timeout=15, label="Apple container inventory")
        return observation

    def collect(self):
        members = {name: PROOF.encoded(document) for name, document in self.documents.items()}
        members["scenario.json"] = PROOF.encoded(self.receipt)
        members["transcript.txt"] = b"synthetic independent observation fixture"
        members["screen.mov"] = b"synthetic recording fixture"
        return PROOF.collect_scenario(CONFIG, "S12", set(members), lambda path: io.BytesIO(members[path.split("/")[1]]), ())

    def test_passed_removal_binds_exact_worker_and_completed_reset(self):
        outcome, members = self.collect()
        self.assertEqual(outcome, "passed")
        self.assertTrue({f"S12/{name}" for name in PROOF.S12_RECEIPTS} <= members.keys())
        self.assertTrue({f"S12/{name}" for name in PROOF.S12_INVENTORY.values()} <= members.keys())
        for file, field, replacement, error in (
            (PROOF.S12_REMOVAL, "condition", "Ready", "must record a revocation"),
            (PROOF.S12_REMOVAL, "clusterOperationUUID", "invalid", "operation UUID is invalid"),
            (PROOF.S12_REMOVAL, "nodeUUID", CONTROL, "must record a revocation"),
            (PROOF.S12_RESET_PREVIEW, "targets", True, "must identify the revoked worker"),
            (PROOF.S12_RESET_PREVIEW, "targets", 0, "at least one owned cleanup target"),
            (PROOF.S12_RESET_COMPLETION, "nodeUUID", CONTROL, "must complete the exact previewed worker plan"),
            (PROOF.S12_RESET_COMPLETION, "disposition", "preview", "must complete the exact previewed worker plan"),
            (PROOF.S12_RESET_COMPLETION, "planSHA256", "b" * 64, "must complete the exact previewed worker plan"),
        ):
            with self.subTest(file=file, field=field), patch.dict(self.documents[file], {field: replacement}):
                with self.assertRaisesRegex(PROOF.Rejected, error):
                    self.collect()

    def test_passed_removal_requires_machine_receipts_and_separate_observations(self):
        with patch.dict(self.receipt["checks"], {"active-stream-closed": PROOF.S12_REMOVAL}):
            with self.assertRaisesRegex(PROOF.Rejected, "requires separate observations"):
                self.collect()
        del self.receipt["nodeEvidence"][WORKER]
        with self.assertRaisesRegex(PROOF.Rejected, "requires node evidence"):
            self.collect()
        del self.documents[PROOF.S12_RESET_COMPLETION]
        with self.assertRaisesRegex(PROOF.Rejected, "requires node remove, reset preview and reset completion JSON"):
            self.collect()

    def test_scoped_reset_requires_current_inventory_and_the_same_unrelated_instance(self):
        before = self.documents[PROOF.S12_INVENTORY["before"]]
        after = self.documents[PROOF.S12_INVENTORY["after"]]
        self.assertNotIn(b"never-emit-raw-inventory", PROOF.encoded(before))
        for mutation, error in (
            ({"workerNodeUUID": CONTROL}, "bound to this worker"),
            ({"ownedContainerPresent": True}, "bound to this worker"),
            ({"ownedContainerID": "other-reset-target"}, "same owned target"),
            ({"unrelatedContainer": {"id": self.unrelated["id"], "startedAt": "2026-12-08T08:02:00Z"}},
             "same running unrelated container instance"),
            ({"startedAtMilliseconds": self.revoked_at - 2_000, "finishedAtMilliseconds": self.revoked_at - 2_000},
             "must bracket the worker revocation"),
        ):
            with self.subTest(mutation=mutation), patch.dict(after, mutation):
                with self.assertRaisesRegex(PROOF.Rejected, error):
                    self.collect()
        del self.documents[PROOF.S12_INVENTORY["before"]]
        with self.assertRaisesRegex(PROOF.Rejected, "before native inventory"):
            self.collect()

    def test_live_reset_requires_native_evidence_with_recording_rehearsal_unchanged(self):
        captures = {name: self.documents[name] for name in PROOF.S12_RECEIPTS}
        with patch.dict(self.receipt["checks"], {"owned-only-reset": "transcript.txt"}):
            PROOF.validate_removal_and_reset(self.receipt, captures, CONFIG)
            with self.assertRaisesRegex(PROOF.Rejected, "must reference the after-reset native inventory"):
                PROOF.validate_removal_and_reset(self.receipt, captures, {**CONFIG, "mode": "live", "tier": "T4"})

    def test_worker_inventory_rejects_a_retained_target_or_unsafe_unrelated_workload(self):
        for rows, stage, message in (
            ([self.owned, self.unrelated], "after", "still exists"),
            ([{**self.owned, "configuration": {"labels": {}}}, self.unrelated], "after", "still exists"),
            ([{**self.owned, "id": "unexpected-survivor"}, self.unrelated], "after", "still exists"),
            ([self.owned], "before", "was not found"),
            ([self.owned, {**self.unrelated, "status": {"state": "stopped"}}], "before", "must be running"),
            ([self.owned, {**self.unrelated, "configuration": {"labels": {"dev.hostwright.managed": "true"}}}],
             "before", "no Hostwright ownership"),
        ):
            with self.subTest(stage=stage, message=message):
                with self.assertRaisesRegex(PROOF.Rejected, message):
                    self.observe(rows, stage)

    def test_observe_s12_cli_emits_the_worker_inventory_receipt(self):
        release = CONFIG["verifiedRelease"]
        args = [PROOF.__file__, "observe-s12-inventory", "--tier", "T3", "--control-node", CONTROL,
                "--worker-node", WORKER, "--artifact", "hostwright.pkg", "--artifact-sha256", CONFIG["artifactSHA256"],
                "--release-dir", ".", "--team-id", release["signerTeamIdentifier"], "--source-commit", release["sourceCommit"],
                "--project", self.project, "--reset-worker", WORKER, "--reset-stage", "after",
                "--reset-owned-container", self.owned["id"], "--reset-unrelated-container", self.unrelated["id"]]
        with (io.TextIOWrapper(io.BytesIO()) as stdout,
              patch.object(sys, "argv", args), patch.object(sys, "stdout", stdout),
              patch.object(PROOF, "configuration", return_value=CONFIG),
              patch.object(PROOF, "command_output", return_value=PROOF.encoded([self.unrelated]))):
            self.assertEqual(PROOF.main(), 0)
            report = PROOF.decode(stdout.buffer.getvalue())
        self.assertEqual(report["receiptBinding"], CONFIG)
        self.assertEqual(report["unrelatedContainer"]["id"], self.unrelated["id"])
        self.assertIs(report["ownedContainerPresent"], False)

    def test_removal_delivery_accepts_only_exact_unverified_or_staged_metadata(self):
        removal = self.documents[PROOF.S12_REMOVAL]
        revoked = removal["revokedAtMilliseconds"]
        acknowledgement = "cleanupAcknowledgedAtMilliseconds"
        for metadata in (
            {"cleanupDelivery": "unverified"},
            {"cleanupDelivery": "staged", acknowledgement: revoked},
            {"cleanupDelivery": "staged", acknowledgement: 2**63 - 1},
        ):
            with self.subTest(metadata=metadata), patch.dict(removal, metadata):
                self.assertEqual(self.collect()[0], "passed")
        for metadata in (
            {"cleanupDelivery": "completed", acknowledgement: revoked},
            {"cleanupDelivery": True},
            {"cleanupDelivery": None},
            {"cleanupDelivery": "unverified", acknowledgement: revoked},
            {"cleanupDelivery": "unverified", "cleanupComplete": True},
            {"cleanupDelivery": "staged"},
            {"cleanupDelivery": "staged", acknowledgement: revoked - 1},
            {"cleanupDelivery": "staged", acknowledgement: 2**63},
            {"cleanupDelivery": "staged", acknowledgement: float(revoked)},
            {"cleanupDelivery": "staged", acknowledgement: str(revoked)},
            {"cleanupDelivery": "staged", acknowledgement: True},
            {"cleanupDelivery": "staged", acknowledgement: None},
            {acknowledgement: revoked},
            {"unknown": "legacy extra field"},
        ):
            with self.subTest(metadata=metadata), patch.dict(removal, metadata):
                with self.assertRaisesRegex(PROOF.Rejected, "cleanup delivery metadata is invalid"):
                    self.collect()

    def test_staging_acknowledgement_cannot_substitute_for_completed_reset(self):
        removal = self.documents[PROOF.S12_REMOVAL]
        removal["cleanupDelivery"] = "staged"
        removal["cleanupAcknowledgedAtMilliseconds"] = removal["revokedAtMilliseconds"]
        self.documents[PROOF.S12_RESET_COMPLETION]["disposition"] = "preview"
        with self.assertRaisesRegex(PROOF.Rejected, "must complete the exact previewed worker plan"):
            self.collect()


class OperatorObservabilityEvidenceTests(unittest.TestCase):
    def test_capture_audit_uses_owner_cli_and_bounds_only_audit_attachments(self):
        socket = "/private/tmp/rehearsal/control-v2.sock"
        args = [PROOF.__file__, "capture-audit", "--tier", "T3", "--audit-socket", socket,
                "--hostwright", "pinned-hostwright"]
        original = PROOF.encoded({"verification": {"health": "healthy"}})
        with (patch.object(sys, "argv", args), patch.object(PROOF, "command_result", return_value=(0, original)) as command,
              io.TextIOWrapper(io.BytesIO()) as stdout, patch.object(sys, "stdout", stdout)):
            self.assertEqual(PROOF.main(), 0)
            self.assertEqual(stdout.buffer.getvalue(), original)
            self.assertEqual(command.call_args.args[0], ["pinned-hostwright", "audit", "export", "--socket", socket])
            self.assertEqual(command.call_args.kwargs["output_limit"], PROOF.AUDIT_LIMIT)
        self.assertEqual(PROOF.attachment_limit("S7", "control-audit.json"), PROOF.AUDIT_LIMIT)
        self.assertEqual(PROOF.attachment_limit("S7", "scenario.json"), PROOF.TEXT_LIMIT)
        self.assertEqual(PROOF.attachment_limit("S1", "control-audit.json"), PROOF.TEXT_LIMIT)

    def test_capture_audit_requests_authenticated_export_and_retains_original_bytes(self):
        socket = Path("/private/tmp/rehearsal/control-v2.sock")
        original = b'{"schemaVersion":1,"verification":{"health":"healthy"}}'

        def response(arguments, *, timeout, label, exit_codes, stdin):
            self.assertEqual(arguments, ["pinned-hostwright-control", "--socket", str(socket)])
            self.assertEqual((timeout, label, exit_codes), (35, "hostwright-control audit export", (0,)))
            request = PROOF.decode(stdin.read())
            self.assertEqual(request["apiVersion"], 2)
            self.assertEqual(request["operation"], "audit.export")
            self.assertEqual(request["protocolRevision"], "2.1")
            return 0, PROOF.encoded({"apiVersion": 2, "requestID": request["requestID"],
                                    "status": "completed", "reasonCode": "completed",
                                    "result": {"encoding": "base64", "payload": base64.b64encode(original).decode()}})

        args = [PROOF.__file__, "capture-audit", "--tier", "T4", "--audit-socket", str(socket),
                "--audit-control-tool", "pinned-hostwright-control"]
        with (patch.object(sys, "argv", args), patch.object(PROOF, "command_result", side_effect=response),
              io.TextIOWrapper(io.BytesIO()) as stdout, patch.object(sys, "stdout", stdout)):
            self.assertEqual(PROOF.main(), 0)
            self.assertEqual(stdout.buffer.getvalue(), original)
        with patch.object(PROOF, "command_result", return_value=(0, PROOF.encoded({
                "apiVersion": 2, "requestID": "another-request", "status": "completed", "reasonCode": "completed",
        }))):
            with self.assertRaisesRegex(PROOF.Rejected, "for the audit export request"):
                PROOF.capture_audit_export("pinned-hostwright-control", socket)

    def test_assemble_s7_records_exact_worker_without_raw_exec_output(self):
        documents = self.captures()
        expected = documents[PROOF.S7_EXEC]
        raw = {key: value for key, value in expected.items() if key not in {"schemaVersion", "kind", "receiptBinding"}}
        raw.update({"standardOutput": "", "standardError": "", "truncated": False})
        with tempfile.TemporaryDirectory() as temporary:
            capture = Path(temporary)
            (capture / PROOF.S7_LOGS).write_bytes(PROOF.encoded(documents[PROOF.S7_LOGS]))
            result = capture / PROOF.S7_EXEC_OUTPUT
            result.write_bytes(PROOF.encoded(raw))
            self.assertEqual(PROOF.assemble_s7_exec(capture, CONFIG), expected)
            result.write_bytes(PROOF.encoded({**raw, "standardOutput": "unexpected command output"}))
            with self.assertRaisesRegex(PROOF.Rejected, "empty, untruncated output"):
                PROOF.assemble_s7_exec(capture, CONFIG)
            result.write_bytes(PROOF.encoded({**raw, "operationUUID": WORKER}))
            with self.assertRaisesRegex(PROOF.Rejected, "same remote assignment"):
                PROOF.assemble_s7_exec(capture, CONFIG)

    def captures(self):
        project = "11111111-2222-3333-4444-555555555555"
        assignment = "11111111-2222-3333-4444-555555555556"
        placement = "11111111-2222-3333-4444-555555555557"
        request = "11111111-2222-3333-4444-555555555558"
        target = f"cluster.node.{WORKER}.placement.{placement}"
        exec_request = "11111111-2222-3333-4444-55555555555b"
        control_head, worker_head = "c" * 64, "d" * 64

        def audit_export(head, phases):
            anchor = {"segmentDigest": f"sha256:{head}"}
            return {
                "schemaVersion": 1,
                "verification": {"health": "healthy", "databaseHead": anchor, "externalHead": anchor, "recordCount": 4},
                "records": [{"record": {
                    "action": "operation", "reasonCode": f"cluster.{operation}.{phase}", "outcome": phase,
                    "operationRef": assignment, "requestID": request_id, "target": target,
                    "payloadDigest": "sha256:" + payload * 64, "planRef": "sha256:" + "f" * 64,
                }} for operation, request_id, payload in [("logs", request, "e"), ("exec", exec_request, "a")]
                    for phase in phases],
            }

        receipt = fixture_receipt("S7", "passed", {
            "worker-logs": PROOF.S7_LOGS, "worker-events": PROOF.S7_EVENTS,
            "correlated-audit-chains": PROOF.S7_CONTROL_AUDIT, "worker-exec": PROOF.S7_EXEC,
        }, {node: {"eventCursor": 1, "auditHeadSHA256": head, "stateSHA256": "a" * 64}
            for node, head in [(CONTROL, control_head), (WORKER, worker_head)]})
        kind = "cluster.assignment.accepted"
        event = {
            "id": "11111111-2222-3333-4444-55555555555a", "type": kind, "message": kind,
            "source": "cluster", "severity": "info", "timestamp": "2026-12-01T00:00:00Z",
            "payloadJSONRedacted": json.dumps({"clusterOperationUUID": assignment.upper(), "nodeUUID": WORKER.upper()},
                                              separators=(",", ":")),
        }
        event_digest = hashlib.sha256(json.dumps(event, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
        cursor_data = ('{"eventID":"%s","eventSHA256":"%s","schemaVersion":1}' % (event["id"], event_digest)).encode()
        cursor = "hwe1." + base64.urlsafe_b64encode(cursor_data).decode().rstrip("=")
        event.update({"cursor": cursor, "eventReference": f"sha256:{event_digest}", "clusterOperationUUID": assignment})
        return {
            "scenario.json": receipt,
            PROOF.S7_LOGS: {
                "nodeUUID": WORKER.upper(), "placementID": placement.upper(), "requestUUID": request.upper(),
                "operationUUID": assignment.upper(), "projectUUID": project.upper(), "text": "worker started\n", "lineLimit": 1,
            },
            PROOF.S7_EVENTS: {
                "kind": "cluster.events", "schemaVersion": 1, "mode": "cursor-page", "status": "ready",
                "nodeUUID": WORKER, "nextCursor": cursor, "events": [event],
            },
            PROOF.S7_EXEC: {
                "schemaVersion": 1, "kind": "hostwright-cluster-worker-exec-observation",
                "receiptBinding": receipt["receiptBinding"], "nodeUUID": WORKER, "projectUUID": project,
                "placementID": placement, "operationUUID": assignment, "requestUUID": exec_request, "exitCode": 0,
            },
            PROOF.S7_CONTROL_AUDIT: audit_export(control_head, ("issued", "succeeded")),
            PROOF.S7_WORKER_AUDIT: audit_export(worker_head, ("accepted", "succeeded")),
        }

    def collect(self, documents, *, run_verifier=False):
        captures = {name: PROOF.encoded(value) for name, value in documents.items()}
        captures.update({"transcript.txt": b"reviewed scenario", "exec.txt": b"reviewed remote exec", "screen.mov": b"reviewed capture"})

        def collect():
            return PROOF.collect_scenario(
                CONFIG, "S7", set(captures), lambda member: io.BytesIO(captures[member.split("/")[1]]), (),
                audit_tool="approved-hostwright-dist",
            )

        if run_verifier:
            return collect()
        with patch.object(PROOF, "verify_signed_audit"):
            return collect()

    def test_s7_verifies_original_signed_exports_and_refuses_a_bad_chain(self):
        documents = self.captures()
        expected = [PROOF.encoded(documents[name]) for name in sorted(PROOF.SIGNED_AUDIT_EXPORTS["S7"])]
        seen = []

        def verify(arguments, *, timeout, label):
            self.assertEqual(arguments[:3], ["approved-hostwright-dist", "verify-audit-export", "--input"])
            self.assertEqual(label, "S7 signed audit verification")
            original = Path(arguments[3]).read_bytes()
            seen.append(original)
            self.assertIn(original, expected)
            return PROOF.encoded(PROOF.decode(original)["verification"])

        with patch.object(PROOF, "command_output", side_effect=verify):
            self.assertEqual(self.collect(documents, run_verifier=True)[0], "passed")
        self.assertEqual(seen, expected)
        with patch.object(PROOF, "command_output", side_effect=PROOF.Rejected("invalid audit signature")):
            with self.assertRaisesRegex(PROOF.Rejected, "invalid audit signature"):
                self.collect(documents, run_verifier=True)
        with patch.object(PROOF, "command_output", return_value=PROOF.encoded({"health": "healthy"})):
            with self.assertRaisesRegex(PROOF.Rejected, "differs from the captured export"):
                self.collect(documents, run_verifier=True)

    def test_s7_binds_log_request_and_assignment_to_both_nodes(self):
        documents = self.captures()
        audit = documents[PROOF.S7_WORKER_AUDIT]
        unrelated = copy.deepcopy(audit["records"][0])
        unrelated["record"]["requestID"] = "11111111-2222-3333-4444-555555555559"
        audit["records"].append(unrelated)
        audit["verification"]["recordCount"] += 1
        outcome, members = self.collect(documents)
        self.assertEqual(outcome, "passed")
        self.assertTrue({f"S7/{name}" for name in PROOF.S7_RECEIPTS} <= members.keys())

    def test_s7_refuses_changed_audit_operation_identity_or_event_source(self):
        changes = [
            (PROOF.S7_LOGS, ("requestUUID",), WORKER, "audit phases"),
            (PROOF.S7_EVENTS, ("nodeUUID",), CONTROL, "same worker"),
            (PROOF.S7_EVENTS, ("events", 0, "clusterOperationUUID"), WORKER, "page's assignment"),
            (PROOF.S7_EVENTS, ("events", 0, "payloadJSONRedacted"),
             json.dumps({"nodeUUID": CONTROL, "clusterOperationUUID": WORKER}), "worker or assignment operation"),
            (PROOF.S7_EVENTS, ("events", 0, "timestamp"), "2026-12-01T00:01:00Z", "cursor and event digest"),
            (PROOF.S7_EVENTS, ("events", 0, "eventReference"), "sha256:" + "b" * 64, "cursor and event digest"),
            (PROOF.S7_WORKER_AUDIT, ("verification", "externalHead", "segmentDigest"), "sha256:" + "b" * 64, "audit head"),
            (PROOF.S7_WORKER_AUDIT, ("records", 1, "record", "operationRef"), WORKER, "record differs"),
            (PROOF.S7_WORKER_AUDIT, ("records", 1, "record", "payloadDigest"), "sha256:" + "b" * 64, "digests differ"),
            (PROOF.S7_CONTROL_AUDIT, ("records", 0, "record", "target"), "cluster.node.other", "record differs"),
        ]
        for filename, keys, value, message in changes:
            with self.subTest(filename=filename, keys=keys):
                documents = self.captures()
                subject = documents[filename]
                for key in keys[:-1]:
                    subject = subject[key]
                subject[keys[-1]] = value
                with self.assertRaisesRegex(PROOF.Rejected, message):
                    self.collect(documents)

    def test_s7_refuses_a_page_and_event_sharing_an_invented_cursor(self):
        documents = self.captures()
        events = documents[PROOF.S7_EVENTS]
        events["nextCursor"] = events["events"][0]["cursor"] = "hwe1.invented"
        with self.assertRaisesRegex(PROOF.Rejected, "cursor and event digest"):
            self.collect(documents)

    def test_s7_refuses_a_transcript_or_an_exec_missing_from_the_worker_audit(self):
        documents = self.captures()
        del documents[PROOF.S7_EXEC]
        documents["scenario.json"]["checks"]["worker-exec"] = "exec.txt"
        with self.assertRaisesRegex(PROOF.Rejected, "exec evidence"):
            self.collect(documents)

        documents = self.captures()
        audit = documents[PROOF.S7_WORKER_AUDIT]
        del audit["records"][2:]
        audit["verification"]["recordCount"] = 2
        with self.assertRaisesRegex(PROOF.Rejected, "audit phases do not match the exec request"):
            self.collect(documents)

    def test_s7_refuses_exec_from_another_assignment_or_a_failed_process(self):
        for key, value in (("placementID", WORKER), ("operationUUID", WORKER), ("exitCode", 1)):
            with self.subTest(key=key):
                documents = self.captures()
                documents[PROOF.S7_EXEC][key] = value
                with self.assertRaisesRegex(PROOF.Rejected, "successful exec on the same remote assignment"):
                    self.collect(documents)

    def test_s7_refuses_agreeing_exec_audits_for_a_different_plan(self):
        documents = self.captures()
        for filename in (PROOF.S7_CONTROL_AUDIT, PROOF.S7_WORKER_AUDIT):
            for record in documents[filename]["records"][2:]:
                record["record"]["planRef"] = "sha256:" + "0" * 64
        with self.assertRaisesRegex(PROOF.Rejected, "different assignment plans"):
            self.collect(documents)


class StarRelayEvidenceTests(unittest.TestCase):
    destination = "01234567-abcd-1234-abcd-0123456789ef"
    config = {**CONFIG, "workerNodeUUIDs": [WORKER, destination]}
    response = b"challenge echoed by destination\n"

    def captures(self):
        binding = {"scenarioID": "S15", **self.config}
        source_operation = "11111111-2222-3333-4444-555555555556"
        destination_operation = "11111111-2222-3333-4444-555555555558"
        request = "a1111111-2222-3333-4444-555555555557"
        heads = {CONTROL: "c" * 64, WORKER: "d" * 64, self.destination: "e" * 64}
        receipt = fixture_receipt("S15", "passed", {"worker-to-worker-via-control": PROOF.S15_OBSERVATION}, {
            node: {"eventCursor": 1, "auditHeadSHA256": head, "stateSHA256": "a" * 64} for node, head in heads.items()
        })
        receipt["receiptBinding"] = binding

        def audit_export(node, phases):
            anchor = {"segmentDigest": f"sha256:{heads[node]}"}
            records = []
            for scope, phase, subject in phases:
                relay = scope == "relay"
                record = {
                    "action": "operation", "reasonCode": f"cluster.{scope}.service-open.{phase}", "outcome": phase,
                    "requestID": request, "operationRef": source_operation if relay else destination_operation,
                    "subjectID": subject, "target": f"cluster.node.{self.destination}",
                    "payloadDigest": "sha256:" + ("a" if relay else "d") * 64,
                }
                if not relay:
                    record["planRef"] = "sha256:" + "b" * 64
                records.append({"record": record})
            return {
                "schemaVersion": 1,
                "verification": {
                    "health": "healthy", "databaseHead": anchor, "externalHead": anchor, "recordCount": len(records),
                },
                "records": records,
            }

        return {
            "scenario.json": receipt,
            PROOF.S15_OBSERVATION: {
                "schemaVersion": 2, "kind": "hostwright-cluster-star-relay-observation", "receiptBinding": binding,
                "sourceWorkerUUID": WORKER, "destinationWorkerUUID": self.destination,
                "sourceOperationUUID": source_operation, "destinationOperationUUID": destination_operation,
                "requestUUID": request, "responseSHA256": hashlib.sha256(self.response).hexdigest(),
            },
            PROOF.S15_SOURCE_AUDIT: audit_export(WORKER, [("relay", "issued", WORKER), ("relay", "opened", WORKER)]),
            PROOF.S15_CONTROL_AUDIT: audit_export(CONTROL, [
                ("relay", "accepted", WORKER), ("link", "issued", WORKER),
                ("link", "opened", WORKER), ("relay", "opened", WORKER),
            ]),
            PROOF.S15_WORKER_AUDIT: audit_export(self.destination, [
                ("link", "accepted", CONTROL), ("link", "opened", CONTROL),
            ]),
        }

    def collect(self, documents, response=None):
        captures = {name: PROOF.encoded(value) for name, value in documents.items()}
        captures.update({"transcript.txt": b"worker relay invocation", "screen.mov": b"reviewed capture",
                         PROOF.S15_RESPONSE: self.response if response is None else response})
        with patch.object(PROOF, "verify_signed_audit"):
            return PROOF.collect_scenario(
                self.config, "S15", set(captures), lambda member: io.BytesIO(captures[member.split("/")[1]]), (),
            )

    def test_s15_requires_the_exact_worker_to_worker_open(self):
        outcome, members = self.collect(self.captures())
        self.assertEqual(outcome, "passed")
        self.assertIn(f"S15/{PROOF.S15_RESPONSE}", members)

    def test_s15_handles_unrelated_local_request_ids_but_checks_matching_phases(self):
        documents = self.captures()
        audit = documents[PROOF.S15_CONTROL_AUDIT]
        local = {"record": {"requestID": "docs-examples-web", "action": "request"}}
        audit["records"].insert(0, local)
        audit["verification"]["recordCount"] += 1
        self.assertEqual(self.collect(documents)[0], "passed")
        local["record"]["requestID"] = documents[PROOF.S15_OBSERVATION]["requestUUID"].upper()
        with self.assertRaisesRegex(PROOF.Rejected, "audit phases"):
            self.collect(documents)

    def test_s15_refuses_changed_scope_or_phases(self):
        changes = [
            (PROOF.S15_OBSERVATION, ("destinationWorkerUUID",), WORKER, "distinct enrolled workers"),
            (PROOF.S15_OBSERVATION, ("sourceWorkerUUID",), CONTROL, "distinct enrolled workers"),
            (PROOF.S15_OBSERVATION, ("requestUUID",), self.destination, "audit phases"),
            (PROOF.S15_WORKER_AUDIT, ("records", 1, "record", "operationRef"), WORKER, "record differs"),
            (PROOF.S15_SOURCE_AUDIT, ("records", 0, "record", "payloadDigest"), "sha256:" + "c" * 64, "digests differ"),
            (PROOF.S15_CONTROL_AUDIT, ("records", 1, "record", "planRef"), None, "destination plan digest"),
            (PROOF.S15_CONTROL_AUDIT, ("records", 2, "record", "requestID"), self.destination, "audit phases"),
            (PROOF.S15_CONTROL_AUDIT, ("records", 0, "record", "subjectID"), CONTROL, "record differs"),
            (PROOF.S15_WORKER_AUDIT, ("records", 0, "record", "target"), f"cluster.node.{WORKER}.service", "record differs"),
            (PROOF.S15_WORKER_AUDIT, ("records", 1, "record", "outcome"), "failed", "audit phases"),
            (PROOF.S15_WORKER_AUDIT, ("records", 1, "record", "payloadDigest"), "sha256:" + "c" * 64, "digests differ"),
            (PROOF.S15_WORKER_AUDIT, ("verification", "databaseHead", "segmentDigest"), "sha256:" + "c" * 64, "audit head"),
        ]
        for filename, keys, value, message in changes:
            with self.subTest(filename=filename, keys=keys):
                documents = self.captures()
                subject = documents[filename]
                for key in keys[:-1]:
                    subject = subject[key]
                subject[keys[-1]] = value
                with self.assertRaisesRegex(PROOF.Rejected, message):
                    self.collect(documents)

    def test_s15_refuses_swapped_response_or_missing_audit(self):
        with self.assertRaisesRegex(PROOF.Rejected, "response digest differs"):
            self.collect(self.captures(), response=b"unrelated response")
        for name in (PROOF.S15_SOURCE_AUDIT, PROOF.S15_CONTROL_AUDIT, PROOF.S15_WORKER_AUDIT):
            with self.subTest(name=name):
                documents = self.captures()
                del documents[name]
                with self.assertRaisesRegex(PROOF.Rejected, "three audit exports"):
                    self.collect(documents)


class BundleTests(unittest.TestCase):
    def test_bundle_binds_s3_to_the_s2_deployment(self):
        files = {scenario: set() for scenario in PROOF.CHECKS if scenario != "S15"}
        s2 = {PROOF.S2_DEPLOYMENT_PREVIEW: "a" * 64, PROOF.S2_DEPLOYMENT: "b" * 64,
              PROOF.S2_OBSERVATION: "c" * 64}
        s3 = {**s2, PROOF.S2_OBSERVATION: "d" * 64}

        def collect_scenario(config, scenario, names, open_member, canaries, output, *, audit_tool):
            receipts = {"S2": s2, "S3": s3}.get(scenario)
            if receipts is None:
                return "failed", {}
            return "passed", {f"{scenario}/{name}": {"sha256": digest} for name, digest in receipts.items()}

        with patch.object(PROOF, "collect_scenario", side_effect=collect_scenario):
            index = PROOF.collect(CONFIG, files, None, ())
            self.assertEqual(index["scenarios"]["S3"], "passed")
            for name in (PROOF.S2_DEPLOYMENT_PREVIEW, PROOF.S2_DEPLOYMENT):
                with self.subTest(receipt=name), patch.dict(s3, {name: "e" * 64}):
                    with self.assertRaisesRegex(PROOF.Rejected, "same approved deployment as S2"):
                        PROOF.collect(CONFIG, files, None, ())

    def test_bundle_rejects_cleanup_identity_reused_by_two_scenarios(self):
        cleanup = {
            scenario: dict(zip(("projectUUID", "deploymentOperationUUID", "downOperationUUID", "removalOperationUUID"),
                               (str(uuid.UUID(int=base + offset)) for offset in range(4))))
            for scenario, base in (("S2", 100), ("S4", 200))
        }

        def collect_scenario(config, scenario, names, open_member, canaries, output, *, audit_tool):
            if scenario not in cleanup:
                return "failed", {}
            return "passed", {f"{scenario}/{PROOF.S2_REMOVAL}": {"workloadCleanup": cleanup[scenario]}}

        names = {scenario: set() for scenario in PROOF.CHECKS if scenario != "S15"}
        with patch.object(PROOF, "collect_scenario", side_effect=collect_scenario):
            self.assertEqual(PROOF.collect(CONFIG, names, None, ())["scenarios"]["S4"], "passed")
            for key in ("projectUUID", "deploymentOperationUUID", "downOperationUUID", "removalOperationUUID"):
                with self.subTest(field=key), patch.dict(cleanup["S4"], {key: cleanup["S2"][key]}):
                    with self.assertRaisesRegex(PROOF.Rejected, "S4 cleanup reuses a project or operation"):
                        PROOF.collect(CONFIG, names, None, ())

    def test_bundle_requires_probe_down_before_worker_revocation(self):
        files = {scenario: set() for scenario in PROOF.CHECKS if scenario != "S15"}
        revocation = {"nodeUUID": WORKER, "revokedAtMilliseconds": 300}

        def collect_scenario(config, scenario, names, open_member, canaries, output, *, audit_tool):
            if scenario == "S14":
                return "passed", {f"S14/{PROOF.S2_TEARDOWN}": {
                    "workloadWindow": {"startedAtMilliseconds": 100, "finishedAtMilliseconds": 300},
                }}
            if scenario == "S12":
                return "passed", {f"S12/{PROOF.S12_REMOVAL}": {"revocation": revocation}}
            return "failed", {}

        with patch.object(PROOF, "collect_scenario", side_effect=collect_scenario):
            self.assertEqual(PROOF.collect(CONFIG, files, None, ())["scenarios"]["S12"], "passed")
            revocation["revokedAtMilliseconds"] = 299
            with self.assertRaisesRegex(PROOF.Rejected, "S14 Down must finish before S12 revokes"):
                PROOF.collect(CONFIG, files, None, ())

    def test_failed_or_interrupted_attempt_resets_the_passing_streak(self):
        config = {**CONFIG, "proofManifestSHA256": "9" * 64}
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "rehearsal-log.json"
            for outcome in ("failed", "incomplete"):
                with self.subTest(outcome=outcome):
                    attempts = [
                        {"attempt": n, "startedAtMilliseconds": n * 100, "finishedAtMilliseconds": n * 100 + 50,
                         "outcome": result, "bundleSHA256": str(n) * 64 if result == "passed" else None}
                        for n, result in enumerate(("passed", "passed", outcome, "passed", "passed"), start=1)
                    ]
                    for count in (3, 4, 5):
                        path.write_bytes(PROOF.encoded({**PROOF.rehearsal_log_binding(config), "attempts": attempts[:count]}))
                        with self.assertRaisesRegex(PROOF.Rejected, "later failed or incomplete attempt"):
                            PROOF.rehearsal_log_pair(path, config, ["1" * 64, "2" * 64], ())
                    recovered = PROOF.rehearsal_log_pair(path, config, ["4" * 64, "5" * 64], ())
                    self.assertEqual(recovered["attempts"], [4, 5])

    def test_rehearsal_pair_requires_two_green_distinct_runs_of_the_same_artifact(self):
        first_config = {**CONFIG, "recordingWorkerDaemonSHA256": "1a" * 32,
                        "proofManifestSHA256": "9" * 64, "restartManifestSHA256": "8" * 64,
                        "networkManifestSHA256": "7" * 64, "ingressManifestSHA256": "4" * 64,
                        "secretManifestSHA256": "e" * 64, "secretScaleDownManifestSHA256": "f" * 64}
        other = {**first_config, "controlNodeUUID": str(uuid.UUID(int=123)), "workerNodeUUIDs": [str(uuid.UUID(int=124))],
                 "networkManifestSHA256": "5" * 64, "ingressManifestSHA256": "3" * 64}
        paths = (Path("first.zip"), Path("second.zip"))
        canaries = ((b"disposable-first-test-canary",), (b"disposable-second-test-canary",))
        outcomes = {**dict.fromkeys(PROOF.CHECKS, "passed"), "S15": "unproved-two-node-topology"}

        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        run_log = Path(directory.name) / "rehearsal-log.json"
        log = {**PROOF.rehearsal_log_binding(first_config), "attempts": [
            {"attempt": index, "startedAtMilliseconds": index * 10_000, "finishedAtMilliseconds": index * 10_000 + 1,
             "outcome": "passed", "bundleSHA256": str(index) * 64}
            for index in (1, 2)
        ]}
        run_log.write_bytes(PROOF.encoded(log))

        def index(video, identities, probe, capture_start, config):
            installed = dict.fromkeys((config["controlNodeUUID"], *config["workerNodeUUIDs"]), capture_start)
            capture = {"startedAtMilliseconds": capture_start, "finishedAtMilliseconds": capture_start + 1}
            return {"scenarios": outcomes, "members": {
                "S1/screen.mov": {"sha256": video},
                f"S1/{PROOF.S1_INSTALLATIONS}": {"installationIdentities": identities, "installedAtMilliseconds": installed},
                f"S2/{PROOF.S2_OBSERVATION}": {"captureWindow": dict(capture)},
                f"S3/{PROOF.S3_SERVER_FIRST}": {"captureWindow": dict(capture)},
                f"S4/{PROOF.S4_INGRESS}": {"captureWindow": dict(capture)},
                "S10/partition-recovered.json": {"captureWindow": dict(capture)},
                f"S14/{PROOF.S14_MEASUREMENT}": {"probeInstanceSHA256": probe, "captureWindow": dict(capture)},
                f"S2/{PROOF.S2_TEARDOWN}": {"sha256": "6" * 64},
                f"S2/{PROOF.S2_REMOVAL}": {"sha256": "7" * 64},
                f"S8/{PROOF.S2_TEARDOWN}": {"sha256": "a" * 64},
                f"S8/{PROOF.S2_REMOVAL}": {"sha256": "b" * 64},
                f"S11/{PROOF.S2_TEARDOWN}": {"sha256": "8" * 64},
                f"S11/{PROOF.S2_REMOVAL}": {"sha256": "9" * 64},
                f"S12/{PROOF.S12_REMOVAL}": {"revocation": {
                    "nodeUUID": config["workerNodeUUIDs"][0], "revokedAtMilliseconds": capture_start + 1,
                }},
                **{f"S4/{name}": {"sha256": "d" * 64} for name in PROOF.S4_WORKLOAD_RECEIPTS},
                **{f"S14/{name}": {"sha256": "c" * 64} for name in PROOF.S14_WORKLOAD_RECEIPTS},
                **{f"{scenario}/{PROOF.S2_TEARDOWN}": {"workloadWindow": dict(capture)}
                   for scenario in ("S4", "S14")},
            }}

        first = index("c" * 64, ["3" * 64, "4" * 64], "a" * 64, 10_000, first_config), "1" * 64
        second = index("d" * 64, ["5" * 64, "6" * 64], "b" * 64, 20_000, other), "2" * 64

        with patch.object(PROOF, "verify_bundle", side_effect=[first, second]) as verify:
            report = PROOF.verify_rehearsal_pair(*paths, first_config, other, *canaries, run_log)
        self.assertEqual(report["artifactSHA256"], CONFIG["artifactSHA256"])
        self.assertEqual(report["recordingWorkerDaemonSHA256"], first_config["recordingWorkerDaemonSHA256"])
        self.assertEqual(log["recordingWorkerDaemonSHA256"], first_config["recordingWorkerDaemonSHA256"])
        self.assertEqual(report["runLog"], {
            "sha256": hashlib.sha256(run_log.read_bytes()).hexdigest(),
            "attempts": [1, 2],
            "attemptWindows": [{"startedAtMilliseconds": 10_000, "finishedAtMilliseconds": 10_001},
                               {"startedAtMilliseconds": 20_000, "finishedAtMilliseconds": 20_001}],
        })
        self.assertEqual([run["bundleSHA256"] for run in report["runs"]], ["1" * 64, "2" * 64])
        self.assertEqual([run["s14ProbeInstanceSHA256"] for run in report["runs"]], ["a" * 64, "b" * 64])
        self.assertEqual([run["networkManifestSHA256"] for run in report["runs"]], ["7" * 64, "5" * 64])
        for scenario, attachment in (("S3", PROOF.S3_SERVER_FIRST), ("S4", PROOF.S4_INGRESS),
                                     ("S10", "partition-recovered.json")):
            stale = copy.deepcopy(second[0])
            stale["members"][f"{scenario}/{attachment}"]["captureWindow"] = {
                "startedAtMilliseconds": 10_000, "finishedAtMilliseconds": 10_001,
            }
            with (patch.object(PROOF, "verify_bundle", side_effect=[first, (stale, second[1])]),
                  self.assertRaisesRegex(PROOF.Rejected, f"{scenario} capture is outside the recorded attempt")):
                PROOF.verify_rehearsal_pair(*paths, first_config, other, *canaries, run_log)
        for scenario in ("S4", "S14"):
            for field, stamp in (("startedAtMilliseconds", 19_999), ("finishedAtMilliseconds", 20_002)):
                displaced = copy.deepcopy(second[0])
                displaced["members"][f"{scenario}/{PROOF.S2_TEARDOWN}"]["workloadWindow"][field] = stamp
                with (self.subTest(scenario=scenario, field=field),
                      patch.object(PROOF, "verify_bundle", side_effect=[first, (displaced, second[1])]),
                      self.assertRaisesRegex(PROOF.Rejected, f"{scenario} deployment and Down are outside the recorded attempt")):
                    PROOF.verify_rehearsal_pair(*paths, first_config, other, *canaries, run_log)
        for stamp in (19_999, 20_002):
            displaced = copy.deepcopy(second[0])
            displaced["members"][f"S12/{PROOF.S12_REMOVAL}"]["revocation"]["revokedAtMilliseconds"] = stamp
            with (self.subTest(revoked_at=stamp),
                  patch.object(PROOF, "verify_bundle", side_effect=[first, (displaced, second[1])]),
                  self.assertRaisesRegex(PROOF.Rejected, "S12 worker revocation is outside the recorded attempt")):
                PROOF.verify_rehearsal_pair(*paths, first_config, other, *canaries, run_log)
        for scenario, workload in (("S8", "rollout"), ("S11", "restart")):
            missing = copy.deepcopy(second[0])
            del missing["members"][f"{scenario}/{PROOF.S2_REMOVAL}"]
            with (patch.object(PROOF, "verify_bundle", side_effect=[first, (missing, second[1])]),
                  self.assertRaisesRegex(PROOF.Rejected, f"{workload} workload removal")):
                PROOF.verify_rehearsal_pair(*paths, first_config, other, *canaries, run_log)
        s14_member = f"S14/{PROOF.S14_MEASUREMENT}"
        for change, message in (
            ({"probeInstanceSHA256": "a" * 64}, "reuses an S14 probe instance"),
            ({"captureWindow": {"startedAtMilliseconds": 10_000, "finishedAtMilliseconds": 10_001}},
             "S14 capture is outside the recorded attempt"),
        ):
            changed = copy.deepcopy(second[0])
            changed["members"][s14_member].update(change)
            with patch.object(PROOF, "verify_bundle", side_effect=[first, (changed, second[1])]):
                with self.assertRaisesRegex(PROOF.Rejected, message):
                    PROOF.verify_rehearsal_pair(*paths, first_config, other, *canaries, run_log)
        displaced_log = copy.deepcopy(log)
        displaced_log["attempts"][1]["startedAtMilliseconds"] = 22_000
        displaced_log["attempts"][1]["finishedAtMilliseconds"] = 25_000
        run_log.write_bytes(PROOF.encoded(displaced_log))
        with patch.object(PROOF, "verify_bundle", side_effect=[first, second]):
            with self.assertRaisesRegex(PROOF.Rejected, "capture is outside the recorded attempt"):
                PROOF.verify_rehearsal_pair(*paths, first_config, other, *canaries, run_log)
        run_log.write_bytes(PROOF.encoded(log))
        for offset in (-2_000, 2_000):
            changed = copy.deepcopy(second[0])
            changed["members"][f"S1/{PROOF.S1_INSTALLATIONS}"]["installedAtMilliseconds"][other["controlNodeUUID"]] = 20_000 + offset
            with (patch.object(PROOF, "verify_bundle", side_effect=[first, (changed, second[1])]),
                  self.assertRaisesRegex(PROOF.Rejected, "S1 installation is outside")):
                PROOF.verify_rehearsal_pair(*paths, first_config, other, *canaries, run_log)
        all_canaries = (*canaries[0], *canaries[1])
        self.assertEqual(verify.call_args_list[0].args, (paths[0], first_config, all_canaries))
        self.assertEqual(verify.call_args_list[1].args, (paths[1], other, all_canaries))

        for changed, error in (({**first_config, "networkManifestSHA256": "5" * 64, "ingressManifestSHA256": "3" * 64},
                                "distinct enrolled nodes"),
                               ({**other, "artifactSHA256": "3" * 64}, "same verified artifact"),
                               ({**other, "recordingWorkerDaemonSHA256": None}, "same approved T3 recording worker"),
                               ({**other, "recordingWorkerDaemonSHA256": "2a" * 32}, "same approved T3 recording worker"),
                               ({**other, "proofManifestSHA256": "5" * 64}, "same approved proof manifest"),
                               ({**other, "networkManifestSHA256": "7" * 64}, "distinct approved S14"),
                               ({**other, "ingressManifestSHA256": "4" * 64}, "distinct approved S4"),
                               ({**other, "secretScaleDownManifestSHA256": "d" * 64}, "same distinct approved S5"),
                               ({**other, "tier": "T4", "mode": "live"}, "same rehearsal tier")):
            with self.subTest(error=error), self.assertRaisesRegex(PROOF.Rejected, error):
                PROOF.verify_rehearsal_pair(*paths, first_config, changed, *canaries, run_log)
        with self.assertRaisesRegex(PROOF.Rejected, "distinct disposable S5 canaries"):
            PROOF.verify_rehearsal_pair(*paths, first_config, other, canaries[0], canaries[0], run_log)
        failed = ({**second[0], "scenarios": {**outcomes, "S12": "failed"}}, second[1])
        with patch.object(PROOF, "verify_bundle", side_effect=[first, failed]):
            with self.assertRaisesRegex(PROOF.Rejected, "rehearsal 2 must pass every applicable scenario"):
                PROOF.verify_rehearsal_pair(*paths, first_config, other, *canaries, run_log)
        with patch.object(PROOF, "verify_bundle", side_effect=[first, (first[0], second[1])]):
            with self.assertRaisesRegex(PROOF.Rejected, "reuses the S1 installation recording"):
                PROOF.verify_rehearsal_pair(*paths, first_config, other, *canaries, run_log)
        with patch.object(PROOF, "verify_bundle", side_effect=[first, (index("d" * 64, ["3" * 64, "6" * 64], "b" * 64, 20_000, other), second[1])]):
            with self.assertRaisesRegex(PROOF.Rejected, "reuses an installation identity"):
                PROOF.verify_rehearsal_pair(*paths, first_config, other, *canaries, run_log)
        with self.assertRaisesRegex(PROOF.Rejected, "same approved proof manifest"):
            PROOF.verify_rehearsal_pair(*paths, CONFIG, other, *canaries, run_log)
        incomplete = {**second[0], "members": {
            name: proof for name, proof in second[0]["members"].items() if name != f"S2/{PROOF.S2_REMOVAL}"
        }}
        with patch.object(PROOF, "verify_bundle", side_effect=[first, (incomplete, second[1])]):
            with self.assertRaisesRegex(PROOF.Rejected, "rehearsal 2 must record verified Down and proof workload removal"):
                PROOF.verify_rehearsal_pair(*paths, first_config, other, *canaries, run_log)

        gap = copy.deepcopy(log)
        gap["attempts"].insert(1, {"attempt": 2, "startedAtMilliseconds": 13_000, "finishedAtMilliseconds": 15_000,
                                  "outcome": "failed", "bundleSHA256": None})
        gap["attempts"][2]["attempt"] = 3
        run_log.write_bytes(PROOF.encoded(gap))
        with patch.object(PROOF, "verify_bundle", side_effect=[first, second]):
            with self.assertRaisesRegex(PROOF.Rejected, "consecutive passing attempts"):
                PROOF.verify_rehearsal_pair(*paths, first_config, other, *canaries, run_log)
        for change, message in (
            ({"attempt": 3}, "attempt numbers must be contiguous"),
            ({"startedAtMilliseconds": 10_000}, "nonoverlapping times"),
            ({"bundleSHA256": "1" * 64}, "reuses a bundle"),
            ({"outcome": "incomplete"}, "consecutive passing attempts"),
        ):
            invalid = {**log, "attempts": [log["attempts"][0], {**log["attempts"][1], **change}]}
            run_log.write_bytes(PROOF.encoded(invalid))
            with self.subTest(change=change), self.assertRaisesRegex(PROOF.Rejected, message):
                PROOF.rehearsal_log_pair(run_log, first_config, ["1" * 64, "2" * 64], ())
        run_log.write_bytes(PROOF.encoded(log))
        with self.assertRaisesRegex(PROOF.Rejected, "in run order"):
            PROOF.rehearsal_log_pair(run_log, first_config, ["2" * 64, "1" * 64], ())

    def test_release_report_must_have_the_artifact_canonical_tag_and_pinned_commit(self):
        release = CONFIG["verifiedRelease"]
        args = SimpleNamespace(team_id=release["signerTeamIdentifier"], source_commit=release["sourceCommit"],
                               dist_tool="unused-fixture", release_dir=Path("fixture"))
        report = {
            "schemaVersion": 1, "kind": "trustedReleaseVerification", "status": "passed",
            "signerTeamIdentifier": args.team_id, "sourceCommit": release["sourceCommit"],
            "releaseTag": release["releaseTag"], "packageVersion": release["packageVersion"],
            "controlCLISHA256": release["controlCLISHA256"], "daemonSHA256": release["daemonSHA256"],
            "networkHelperSHA256": release["networkHelperSHA256"],
            "archive": {"sha256": CONFIG["artifactSHA256"], "sizeBytes": 10},
            "package": {"sha256": "f" * 64, "sizeBytes": 25},
        }
        with patch.object(PROOF, "command_output", return_value=PROOF.encoded(report)):
            self.assertEqual(PROOF.verified_release(args, CONFIG["artifactSHA256"], 10), release)
        with patch.object(PROOF, "command_output", return_value=PROOF.encoded(report)):
            with self.assertRaisesRegex(PROOF.Rejected, "package receipt version"):
                PROOF.verified_release(args, "f" * 64, 25)
        with patch.object(PROOF, "command_output", return_value=PROOF.encoded({**report, "packageReceiptVersion": "0.0.3.1"})):
            self.assertEqual(PROOF.verified_release(args, "f" * 64, 25),
                             {**release, "artifactKind": "package", "packageReceiptVersion": "0.0.3.1"})
            with self.assertRaisesRegex(PROOF.Rejected, "artifact is absent"):
                PROOF.verified_release(args, CONFIG["artifactSHA256"], 11)
        missing_cli = {key: value for key, value in report.items() if key != "controlCLISHA256"}
        with patch.object(PROOF, "command_output", return_value=PROOF.encoded(missing_cli)):
            with self.assertRaisesRegex(PROOF.Rejected, "signed control CLI digest"):
                PROOF.verified_release(args, CONFIG["artifactSHA256"], 10)
        missing_helper = {key: value for key, value in report.items() if key != "networkHelperSHA256"}
        with patch.object(PROOF, "command_output", return_value=PROOF.encoded(missing_helper)):
            with self.assertRaisesRegex(PROOF.Rejected, "signed network helper digest"):
                PROOF.verified_release(args, CONFIG["artifactSHA256"], 10)
        malformed = {**report, "releaseTag": "v0.0.2"}
        with patch.object(PROOF, "command_output", return_value=PROOF.encoded(malformed)):
            with self.assertRaisesRegex(PROOF.Rejected, "identity is invalid"):
                PROOF.verified_release(args, CONFIG["artifactSHA256"], 10)
        wrong_source = {**report, "sourceCommit": "e" * 40}
        with patch.object(PROOF, "command_output", return_value=PROOF.encoded(wrong_source)):
            with self.assertRaisesRegex(PROOF.Rejected, "source commit differs"):
                PROOF.verified_release(args, CONFIG["artifactSHA256"], 10)
        args.source_commit = release["sourceCommit"][:8]
        with patch.object(PROOF, "command_output", side_effect=AssertionError("unexpected verifier call")):
            with self.assertRaisesRegex(PROOF.Rejected, "full lowercase source commit"):
                PROOF.verified_release(args, CONFIG["artifactSHA256"], 10)

    def test_teardown_refuses_same_version_cli_outside_verified_release_before_dispatch(self):
        with tempfile.TemporaryDirectory() as temp:
            executable = Path(temp) / "hostwright"
            verified = f"#!/bin/sh\nprintf '%s\\n' '{VERSION}'\n".encode()
            executable.write_bytes(verified)
            executable.chmod(0o700)
            release = {**CONFIG["verifiedRelease"], "controlCLISHA256": hashlib.sha256(verified).hexdigest()}
            config = {**CONFIG, "verifiedRelease": release}
            self.assertEqual(PROOF.verified_control_cli(str(executable), config), str(executable.resolve()))

            executable.write_bytes(verified + b"# different build of the same version\n")
            arguments = [str(Path(PROOF.__file__)), "teardown", "--tier", "T3", "--hostwright", str(executable),
                         "--control-node", CONTROL, "--worker-node", WORKER, "--artifact", str(Path(temp) / "artifact"),
                         "--artifact-sha256", CONFIG["artifactSHA256"], "--release-dir", temp,
                         "--team-id", release["signerTeamIdentifier"], "--source-commit", release["sourceCommit"],
                         "--manifest", str(Path(temp) / "manifest.yaml"), "--project", CONTROL, "--capture", temp]
            with patch.object(sys, "argv", arguments), patch.object(PROOF, "configuration", return_value=config), \
                    patch.object(PROOF, "workload_operation", side_effect=AssertionError("unverified CLI reached teardown")), \
                    patch.object(sys, "stderr", new_callable=io.StringIO) as diagnostic:
                self.assertEqual(PROOF.main(), 2)
                self.assertIn("control CLI bytes differ from the verified release", diagnostic.getvalue())

    def test_receipt_requires_the_exact_scenario_release_and_topology(self):
        scenario = "S3"
        receipt = fixture_receipt(
            scenario, "failed", dict.fromkeys(PROOF.CHECKS[scenario], "transcript.txt"),
            {CONTROL: {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}},
        )
        names = {"scenario.json", "transcript.txt"}
        self.assertEqual(PROOF.validate_scenario(scenario, receipt, names, CONFIG), "failed")
        for field, different in (
            ("scenarioID", "S4"), ("mode", "live"), ("tier", "T2b"), ("artifactSHA256", "e" * 64),
            ("controlNodeUUID", WORKER), ("workerNodeUUIDs", [CONTROL]),
            ("verifiedRelease", {**CONFIG["verifiedRelease"], "sourceCommit": "f" * 40}),
        ):
            changed = {**receipt, "receiptBinding": {**receipt["receiptBinding"], field: different}}
            with self.subTest(field=field), self.assertRaisesRegex(PROOF.Rejected, "does not match the verified release"):
                PROOF.validate_scenario(scenario, changed, names, CONFIG)
        old_receipt = {key: value for key, value in receipt.items() if key != "receiptBinding"}
        with self.assertRaisesRegex(PROOF.Rejected, "fields differ"):
            PROOF.validate_scenario(scenario, old_receipt, names, CONFIG)

    def test_verify_bounds_zip_directory_reads(self):
        with tempfile.TemporaryDirectory() as temporary:
            args = SimpleNamespace(bundle=Path(temporary) / "oversized-directory.zip")
            comment = b" " * 65_535
            with zipfile.ZipFile(args.bundle, "x") as archive:
                for index in range(PROOF.ZIP_METADATA_LIMIT // len(comment) + 1):
                    member = zipfile.ZipInfo(f"S1/entry-{index}.txt")
                    member.comment = comment
                    archive.writestr(member, b"observation")
            with self.assertRaisesRegex(PROOF.Rejected, "ZIP metadata exceeds"):
                PROOF.verify(args, CONFIG, (b"disposable-bundle-canary",))

    def test_seal_checks_every_capture_and_verify_rechecks_digests(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            capture = root / "capture"
            capture.mkdir()
            args = SimpleNamespace(capture=capture, bundle=root / "proof.zip")
            canary = b"disposable-bundle-canary"
            enrollment_token = b"hwjoin1.synthetic-token-fixture-only"
            for scenario, checks in PROOF.CHECKS.items():
                if scenario == "S15":
                    continue
                directory = capture / scenario
                directory.mkdir()
                (directory / "transcript.txt").write_bytes(b"observed failure fixture")
                (directory / "scenario.json").write_bytes(PROOF.encoded(fixture_receipt(
                    scenario, "failed", dict.fromkeys(checks, "transcript.txt"),
                    {CONTROL: {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}},
                )))

            transcript = capture / "S1" / "transcript.txt"
            wide_tokens = tuple(enrollment_token.decode("ascii").encode(encoding) for encoding in ("utf-16-le", "utf-16-be"))
            escaped_token = b"".join(f"\\u{byte:04x}".encode() for byte in enrollment_token)
            escaped_canary = b"".join(f"\\u{byte:04X}".encode() for byte in canary)
            percent_token = b"".join(f"%{byte:02X}".encode() for byte in enrollment_token)
            mixed_token = b"".join(bytes((byte,)) if index % 2 else f"%{byte:02x}".encode()
                                   for index, byte in enumerate(enrollment_token))
            scan_cases = ((forbidden, 4) for forbidden in (canary, enrollment_token, *wide_tokens, percent_token, mixed_token))
            for forbidden, split_after in (*scan_cases, (escaped_token, 133), (escaped_canary, 131)):
                transcript.write_bytes(b" " * (PROOF.CHUNK - split_after) + forbidden)
                with self.assertRaisesRegex(PROOF.Rejected, "credential found"):
                    PROOF.seal(args, CONFIG, (canary,))
                self.assertFalse(args.bundle.exists())

            transcript.write_bytes(b"observed S1 failure fixture")
            credential_name = transcript.with_name(canary.decode("ascii") + ".txt")
            credential_name.write_bytes(b"ordinary attachment contents")
            with self.assertRaisesRegex(PROOF.Rejected, "credential found"):
                PROOF.seal(args, CONFIG, (canary,))
            self.assertFalse(args.bundle.exists())
            credential_name.unlink()

            expected = PROOF.seal(args, CONFIG, (canary,))
            self.assertEqual(expected["scenarios"]["S1"], "failed")
            self.assertEqual(expected["scenarios"]["S15"], "unproved-two-node-topology")
            self.assertEqual(stat.S_IMODE(args.bundle.stat().st_mode), 0o600)
            self.assertEqual(PROOF.verify(args, CONFIG, (canary,)), expected)
            self.assertEqual(PROOF.verify_bundle(args.bundle, CONFIG, (canary,)),
                             (expected, hashlib.sha256(args.bundle.read_bytes()).hexdigest()))

            with self.assertRaisesRegex(PROOF.Rejected, "verification requires the disposable S5 canary"):
                PROOF.verify(args, CONFIG, ())

            leaked_bundle = root / "leaked.zip"
            leaked_bundle.write_bytes(args.bundle.read_bytes())
            with zipfile.ZipFile(leaked_bundle, "a") as archive:
                archive.comment = canary
            arguments = [
                str(Path(PROOF.__file__)), "verify", "--tier", "T3", "--bundle", str(leaked_bundle),
                "--control-node", CONTROL, "--worker-node", WORKER, "--artifact", str(root / "artifact"),
                "--artifact-sha256", CONFIG["artifactSHA256"], "--release-dir", str(root),
                "--team-id", CONFIG["verifiedRelease"]["signerTeamIdentifier"],
                "--source-commit", CONFIG["verifiedRelease"]["sourceCommit"],
            ]
            clean_args = [str(args.bundle) if arg == str(leaked_bundle) else arg for arg in arguments]
            with (
                patch.object(sys, "argv", clean_args),
                patch.object(PROOF, "configuration", return_value=CONFIG),
                patch.object(PROOF.getpass, "getpass", return_value=canary.decode("ascii")),
                patch.object(sys, "stdout", new_callable=io.StringIO) as result,
            ):
                self.assertEqual(PROOF.main(), 1)  # Valid ZIP with failed scenarios.
                report = json.loads(result.getvalue())
                self.assertEqual(report["kind"], "hostwright.cluster-verification.v1")
                self.assertEqual(report["bundleSHA256"], hashlib.sha256(args.bundle.read_bytes()).hexdigest())
                self.assertEqual(report["scenarios"], expected["scenarios"])
                self.assertNotIn(canary.decode("ascii"), result.getvalue())
            with (
                patch.object(sys, "argv", arguments),
                patch.object(PROOF, "configuration", return_value=CONFIG),
                patch.object(PROOF.getpass, "getpass", return_value=canary.decode("ascii")) as prompt,
                patch.object(sys, "stdout", new_callable=io.StringIO) as output,
                patch.object(sys, "stderr", new_callable=io.StringIO) as diagnostic,
            ):
                self.assertEqual(PROOF.main(), 2)
                prompt.assert_called_once()
                self.assertEqual(output.getvalue(), "")
                self.assertIn("credential found in evidence", diagnostic.getvalue())
                self.assertNotIn(canary.decode("ascii"), diagnostic.getvalue())

            changed_bundle = root / "changed.zip"
            changed_bundle.write_bytes(args.bundle.read_bytes())
            collect = PROOF.collect

            def append_after_read(*arguments, **keywords):
                index = collect(*arguments, **keywords)
                with changed_bundle.open("ab") as archive:
                    archive.write(b"benign text appended during verification")
                return index

            with patch.object(PROOF, "collect", side_effect=append_after_read):
                with self.assertRaisesRegex(PROOF.Rejected, "bundle changed while verifying"):
                    PROOF.verify_bundle(changed_bundle, CONFIG, (canary,))
            other = {**CONFIG, "controlNodeUUID": str(uuid.UUID(int=124)), "workerNodeUUIDs": [str(uuid.UUID(int=125))]}
            with self.assertRaisesRegex(PROOF.Rejected, "same approved proof manifest"):
                PROOF.verify_rehearsal_pair(args.bundle, root / "unopened.zip", CONFIG, other, (canary,), (b"distinct-canary",),
                                           root / "unopened-log.json")
            with self.assertRaises(FileExistsError):
                PROOF.seal(args, CONFIG, (canary,))

            original_path = args.bundle
            for field in ("archive comment", "member comment", "trailing bytes"):
                with self.subTest(field=field):
                    args.bundle = root / (field + ".zip")
                    with zipfile.ZipFile(original_path) as original, zipfile.ZipFile(args.bundle, "x") as archive:
                        if field == "archive comment":
                            archive.comment = escaped_token
                        for member in original.namelist():
                            info = zipfile.ZipInfo(member)
                            if field == "member comment" and member == "S1/transcript.txt":
                                info.comment = percent_token
                            archive.writestr(info, original.read(member))
                    if field == "trailing bytes":
                        with args.bundle.open("ab") as output:
                            output.write(enrollment_token)
                    with self.assertRaisesRegex(PROOF.Rejected, "credential found"):
                        PROOF.verify(args, CONFIG, (canary,))

            replacements = [(b"changed", "member digest"),
                            *((token, "credential found") for token in (enrollment_token, *wide_tokens, escaped_token, percent_token, mixed_token))]
            for index, (replacement, error) in enumerate(replacements):
                args.bundle = root / f"changed-{index}.zip"
                with zipfile.ZipFile(original_path) as original, zipfile.ZipFile(args.bundle, "x") as archive:
                    for member in original.namelist():
                        archive.writestr(member, replacement if member == "S1/transcript.txt" else original.read(member))
                with self.assertRaisesRegex(PROOF.Rejected, error):
                    PROOF.verify(args, CONFIG, (canary,))

            live = {**CONFIG, "mode": "live", "tier": "T4", "artifactSHA256": "e" * 64}
            args.bundle = root / "relabeled.zip"
            with zipfile.ZipFile(original_path) as original, zipfile.ZipFile(args.bundle, "x") as archive:
                for member in original.namelist():
                    data = PROOF.encoded({**expected, **live}) if member == "index.json" else original.read(member)
                    archive.writestr(member, data)
            with self.assertRaisesRegex(PROOF.Rejected, "does not match the verified release"):
                PROOF.verify(args, live, (canary,))


if __name__ == "__main__":
    unittest.main()
