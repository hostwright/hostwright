#!/usr/bin/env python3
"""Exercise cluster proof validation without producing qualification evidence."""
import base64
import copy
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import importlib.util
import io
import json
from pathlib import Path
import sqlite3
import stat
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
import uuid
import zipfile
from unittest.mock import patch


SPEC = importlib.util.spec_from_file_location("cluster_proof_evidence", Path(__file__).with_name("cluster-proof-evidence.py"))
PROOF = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PROOF)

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
        "signerTeamIdentifier": "ABCDEFGHIJ", "artifactKind": "archive",
    },
}


def fixture_receipt(scenario, outcome, checks, node_evidence):
    return {
        "receiptBinding": {"scenarioID": scenario, **CONFIG},
        "outcome": outcome, "durationMilliseconds": 1,
        "checks": checks, "nodeEvidence": node_evidence,
    }


def roster():
    return {"nodes": [
        {
            "nodeUUID": node_id.upper(), "role": role, "condition": "Ready",
            "versions": {"product": VERSION}, "requiresReauthorization": False,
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
            {"versions": {"product": "0.0.2"}},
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
            PROOF.readiness_report({**roster(), "nextNodeName": "worker"}, VERSION, CONFIG)
        with self.assertRaisesRegex(PROOF.Rejected, "control CLI differs"):
            PROOF.readiness_report(roster(), "0.0.2", CONFIG)

    def test_observation_must_bind_to_the_same_artifact_and_tier(self):
        report = PROOF.readiness_report(roster(), VERSION, CONFIG)
        for field, different in (("tier", "T4"), ("sourceCommit", "c" * 40), ("artifactSHA256", "d" * 64)):
            with self.subTest(field=field), self.assertRaisesRegex(PROOF.Rejected, "not bound"):
                PROOF.validate_readiness({**report, field: different}, CONFIG)

    def test_passed_s1_requires_machine_observation_and_separate_install_evidence(self):
        checks = {"nodes-ready": PROOF.S1_READINESS, "same-release": PROOF.S1_READINESS, "clean-installs": "transcript.txt"}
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

        def index():
            files = {}
            for member in members:
                scenario, name = member.split("/")
                files.setdefault(scenario, set()).add(name)
            return PROOF.collect(CONFIG, files, lambda member: io.BytesIO(members[member]), ())

        self.assertEqual(index()["scenarios"]["S1"], "passed")
        for check, attachment in (("nodes-ready", "transcript.txt"), ("clean-installs", PROOF.S1_READINESS)):
            changed = copy.deepcopy(receipt)
            changed["checks"][check] = attachment
            members["S1/scenario.json"] = PROOF.encoded(changed)
            with self.subTest(check=check), self.assertRaises(PROOF.Rejected):
                index()


class DeploymentEvidenceTests(unittest.TestCase):
    def test_s2_requires_the_exact_four_service_deployment_on_both_hosts(self):
        plan = plain_up_preview()
        plan["placement"]["replicas"] = [
            {"serviceName": service, "replicaIndex": index, "epoch": 1, "nodeUUID": node.upper()}
            for service, index, node in (("api", 0, WORKER), ("db", 0, CONTROL), ("queue", 0, WORKER),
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
            page = explanations.setdefault(service, {"kind": "placement.explain", "source": "confirmed", "service": service,
                                                     "projectUUID": identity["projectUUID"].upper(), "replicas": []})
            page["replicas"].append({"serviceName": service, "replicaIndex": index, "nodeUUID": node.upper(), "epoch": epoch})
        status_header = {"kind": "status.cluster.project", "projectUUID": identity["projectUUID"].upper(),
                         "operationUUID": identity["operationUUID"].upper(), "operationKind": "up"}
        pages = [{**status_header, "replicas": status[:4], "nextReplicaOffset": 4},
                 {**status_header, "replicas": status[4:]}]
        observation = {**PROOF.s2_observation_binding(projected, CONFIG), "statusPages": pages, "explanations": explanations,
                       "startedAtMilliseconds": 10_000, "finishedAtMilliseconds": 11_000}
        node_evidence = {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}
        checks = {"confirmed-plan": PROOF.S2_DEPLOYMENT, "all-replicas-ready": PROOF.S2_OBSERVATION,
                  "placement-explanations": PROOF.S2_OBSERVATION}
        receipt = fixture_receipt("S2", "passed", checks, {CONTROL: node_evidence, WORKER: node_evidence})
        members = {"scenario.json": PROOF.encoded(receipt), "transcript.txt": b"fixture transcript",
                   "screen.mov": b"fixture recording", PROOF.S2_OBSERVATION: PROOF.encoded(observation),
                   PROOF.S2_DEPLOYMENT_PREVIEW: PROOF.encoded(preview), PROOF.S2_DEPLOYMENT: PROOF.encoded(completed)}

        def collect(files):
            return PROOF.collect_scenario(CONFIG, "S2", set(files), lambda member: io.BytesIO(files[member.split("/")[1]]), ())

        self.assertEqual(collect(members)[0], "passed")
        without_preview = {key: value for key, value in members.items() if key != PROOF.S2_DEPLOYMENT_PREVIEW}
        with self.assertRaisesRegex(PROOF.Rejected, "deployment preview"):
            collect(without_preview)
        for key, value in (("assignmentGeneration", 2), ("placementID", WORKER),
                           ("observation", None), ("nodeUUID", CONTROL)):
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
        changed = copy.deepcopy(observation)
        changed["explanations"]["web"]["replicas"][1]["epoch"] = 2
        with self.assertRaisesRegex(PROOF.Rejected, "explanation disagrees"):
            collect({**members, PROOF.S2_OBSERVATION: PROOF.encoded(changed)})

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            scenario = root / "S2"
            scenario.mkdir()
            for filename in (PROOF.S2_DEPLOYMENT_PREVIEW, PROOF.S2_DEPLOYMENT):
                (scenario / filename).write_bytes(members[filename])
            manifest = root / "hostwright.yaml"
            manifest.write_text("version: 3\nproject: proof-fixture\n")
            replies = [VERSION.encode(), *(PROOF.encoded(page) for page in pages),
                       *(PROOF.encoded(explanations[service]) for service in sorted(explanations)), PROOF.encoded(pages[0])]
            with patch.object(PROOF, "command_output", side_effect=replies) as command, \
                 patch.object(PROOF.time, "time_ns", side_effect=[10_000_000_000, 11_000_000_000]):
                self.assertEqual(PROOF.observe_s2("hostwright", manifest, root, CONFIG), observation)
                self.assertEqual(command.call_count, 8)
                self.assertEqual(command.call_args_list[2].args[0][-3:], ["--from-replica", "4", "--json"])
            for key, value in (("operationUUID", WORKER), ("projectUUID", CONTROL), ("operationKind", "down")):
                replies[-1] = PROOF.encoded({**pages[0], key: value})
                with self.subTest(after_explanations=key), patch.object(PROOF, "command_output", side_effect=replies), \
                     patch.object(PROOF.time, "time_ns", side_effect=[10_000_000_000, 11_000_000_000]), \
                     self.assertRaisesRegex(PROOF.Rejected, "operation changed"):
                    PROOF.observe_s2("hostwright", manifest, root, CONFIG)
        for changed in (dict(completed, operationUUID=WORKER), dict(completed, clusterPlanSHA256="f" * 64),
                        dict(completed, nodes=completed["nodes"][:1]), dict(completed, disposition="incomplete")):
            with self.subTest(changed=changed), self.assertRaisesRegex(PROOF.Rejected, "exact preview"):
                collect({**members, PROOF.S2_DEPLOYMENT: PROOF.encoded(changed)})
        for service, index, wrong_node in (("db", 0, WORKER), ("queue", 0, CONTROL), ("web", 1, CONTROL)):
            changed = copy.deepcopy(preview)
            replica = next(item for item in changed["replicas"] if (item["service"], item["replicaIndex"]) == (service, index))
            replica["nodeUUID"] = wrong_node
            with self.subTest(service=service), self.assertRaisesRegex(PROOF.Rejected, "requires web replicas"):
                collect({**members, PROOF.S2_DEPLOYMENT_PREVIEW: PROOF.encoded(changed)})


class RestartEvidenceTests(unittest.TestCase):
    def restart_fixture(self):
        preview = plain_up_preview()
        preview["placement"]["replicas"].append({
            "serviceName": "db", "replicaIndex": 0, "nodeUUID": CONTROL, "epoch": 3,
        })
        preview["nodePlans"].append({
            "nodeUUID": CONTROL, "assignmentGeneration": 4, "nodePlanSHA256": "d" * 64,
        })
        plan = PROOF.placement_dry_run(preview, CONFIG)
        common = {"schemaVersion": 1, "kind": "hostwright-cluster-deployment", "receiptBinding": CONFIG,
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
            return {**PROOF.restart_observation_binding(plan, CONFIG, stage), "statusPages": [{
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
        return fixture_receipt("S11", "passed", checks, {CONTROL: evidence, WORKER: evidence}), docs

    def test_restart_capture_verifies_exact_stage_operation_and_running_replicas(self):
        receipt, docs = self.restart_fixture()
        members = {name: PROOF.encoded(value) for name, value in docs.items()}
        members["scenario.json"] = PROOF.encoded(receipt)
        for name in ("transcript.txt", "control-restart.txt", "worker-restart.txt", "screen.mov"):
            members[name] = b"operator evidence fixture"
        outcome, _ = PROOF.collect_scenario(CONFIG, "S11", set(members),
                                           lambda name: io.BytesIO(members[name.split("/")[1]]), ())
        self.assertEqual(outcome, "passed")

        edits = [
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
                    PROOF.validate_restart(receipt, changed, CONFIG)
        with self.assertRaisesRegex(PROOF.Rejected, "requires the preview"):
            PROOF.validate_restart(receipt, {key: value for key, value in docs.items() if key != PROOF.S11_BEFORE}, CONFIG)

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
                    PROOF.validate_restart(receipt, changed, CONFIG)
        duplicate = copy.deepcopy(docs)
        rows = duplicate[PROOF.S11_AFTER]["statusPages"][0]["replicas"]
        rows[1]["observation"]["runtimeInstanceUUID"] = rows[0]["observation"]["runtimeInstanceUUID"]
        with self.assertRaisesRegex(PROOF.Rejected, "duplicate native instance"):
            PROOF.validate_restart(receipt, duplicate, CONFIG)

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
                    VERSION.encode(), PROOF.encoded(row["statusPages"][0]),
                ]) as commands:
                    self.assertEqual(PROOF.observe_s11("hostwright", capture, CONFIG, stage), row)
                    self.assertEqual([call.args[0] for call in commands.call_args_list], [
                        ["hostwright", "--version"],
                        ["hostwright", "status", "--cluster", "--project", row["projectUUID"], "--from-replica", "0", "--json"],
                    ])

    def test_passing_s11_binds_control_and_restarted_worker(self):
        scenario = "S11"
        node_evidence = {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}
        checks = dict.fromkeys(PROOF.CHECKS[scenario], "transcript.txt")
        names = {"scenario.json", "transcript.txt", "screen.mov"}
        for node in (CONTROL, WORKER):
            with self.subTest(node=node):
                single_node = fixture_receipt(scenario, "passed", checks, {node: node_evidence})
                with self.assertRaisesRegex(PROOF.Rejected, "control node and at least one enrolled worker"):
                    PROOF.validate_scenario(scenario, single_node, names, CONFIG)
                self.assertEqual(
                    PROOF.validate_scenario(scenario, {**single_node, "outcome": "failed"}, names, CONFIG),
                    "failed",
                )

        second_worker = "01234567-abcd-1234-abcd-0123456789ef"
        config = {**CONFIG, "workerNodeUUIDs": [WORKER, second_worker]}
        both_nodes = fixture_receipt(scenario, "passed", checks, {CONTROL: node_evidence, WORKER: node_evidence})
        both_nodes["receiptBinding"] = {"scenarioID": scenario, **config}
        self.assertEqual(PROOF.validate_scenario(scenario, both_nodes, names, config), "passed")


class RollingUpdateEvidenceTests(unittest.TestCase):
    def fixture(self):
        raw = plain_up_preview()
        raw["placement"]["replicas"].append({"serviceName": "web", "replicaIndex": 1, "nodeUUID": CONTROL.upper(), "epoch": 1})
        raw["nodePlans"].append({"nodeUUID": CONTROL.upper(), "assignmentGeneration": 2, "nodePlanSHA256": "d" * 64})
        plan = PROOF.placement_dry_run(raw, CONFIG)
        ids = {key: plan[key] for key in ("projectUUID", "operationUUID", "clusterPlanSHA256")}
        binding = {"schemaVersion": 1, "kind": "hostwright-cluster-deployment", "receiptBinding": CONFIG, **ids}
        preview = {**binding, "disposition": "preview", "nodePlans": plan["nodePlans"],
                   "replicas": plan["replicas"]}
        completion = {**binding, "disposition": "completed",
                      "nodes": [{"nodeUUID": node, "status": "executed"} for node in sorted((CONTROL, WORKER))]}
        generations = {CONTROL: 2, WORKER: 1}
        originals = [PROOF.s2_placement_id(ids["projectUUID"], "web", index, node, 1)
                     for index, node in enumerate((WORKER, CONTROL))]
        replacements = ["1255fd52-d06b-4cf5-9687-dbc23d45f8fd", "d754c203-646b-4abc-8471-229e63fd8fe3"]
        desired = "a" * 64

        def status(resources, time, *, stopped=None, final=False):
            rows = []
            for index, node in enumerate((WORKER, CONTROL)):
                health = {"availability": "available", "state": "healthy"} if index != stopped else {"availability": "unavailable"}
                rows.append({"service": "web", "index": index, "nodeUUID": node.upper(), "placementID": originals[index].upper(),
                             "assignmentGeneration": generations[node], "assignmentOutcome": "executed",
                             "observationStatus": "observed",
                             "observation": {"resourceUUID": resources[index].upper(), "observedAtMilliseconds": time,
                                             "lifecycle": "stopped" if index == stopped else "running", "health": health}})
            page = {"kind": "status.cluster.project", "projectUUID": ids["projectUUID"].upper(),
                    "operationUUID": ids["operationUUID"].upper(), "replicas": rows}
            if final:
                page["appliedManifestSHA256"] = desired
            return page

        waves = []
        resources = originals[:]
        for index, node in enumerate((WORKER, CONTROL)):
            approve = ("f" if index == 0 else "b") * 64
            placement = {"serviceName": "web", "replicaIndex": index, "nodeUUID": node.upper(), "epoch": 1}
            time = 11 + 2 * index
            during = status(resources, time, stopped=index)
            wave_preview = {"kind": "cluster.update.wave-preview", "projectUUID": ids["projectUUID"].upper(),
                            "baseOperationUUID": ids["operationUUID"].upper(), "baseClusterPlanSHA256": ids["clusterPlanSHA256"],
                            "approvalSHA256": approve, "waveEvidenceSHA256": "e" * 64, "desiredManifestSHA256": desired,
                            "assignmentGenerations": generations, "wave": {"status": "planned", "workers": [
                                {"nodeUUID": node.upper(), "replicas": [{"placement": placement, "workerPlanSHA256": "c" * 64, "minimumAvailable": 1,
                                                                         "observedResourceUUID": originals[index].upper()}]},
                            ]}}
            confirmed = {"kind": "cluster.update.wave-confirmation", "projectUUID": ids["projectUUID"].upper(),
                         "baseOperationUUID": ids["operationUUID"].upper(), "approvalSHA256": approve,
                         "replicas": [{"placement": placement.copy(), "phase": "completed"}]}
            resources[index] = replacements[index]
            if index == 1:
                confirmed["committedManifestSHA256"] = desired
            waves.append({"preview": wave_preview, "confirmation": confirmed, "during": [during],
                          "after": status(resources, time + 1, final=index == 1)})
        evidence = {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}
        receipt = fixture_receipt("S8", "passed", dict.fromkeys(PROOF.CHECKS["S8"], PROOF.S8_ROLLOUT),
                                  {node: evidence for node in (CONTROL, WORKER)})
        report = {"schemaVersion": 1, "receiptBinding": CONFIG, "deploymentPreview": preview,
                  "deployment": completion, "before": status(originals, 10), "waves": waves}
        return receipt, report

    def test_rollout_verifies_the_availability_floor_in_the_wave_preview(self):
        receipt, report = self.fixture()

        def target(report, index):
            return report["waves"][index]["preview"]["wave"]["workers"][0]["replicas"][0]

        for invalid in (None, False, 0, 3):
            changed = copy.deepcopy(report)
            target(changed, 0)["minimumAvailable"] = invalid
            with self.subTest(floor=invalid), self.assertRaisesRegex(PROOF.Rejected, "same positive availability floor"):
                PROOF.validate_rolling_update(receipt, changed, CONFIG)

        changed = copy.deepcopy(report)
        target(changed, 1)["minimumAvailable"] = 2
        with self.assertRaisesRegex(PROOF.Rejected, "same positive availability floor"):
            PROOF.validate_rolling_update(receipt, changed, CONFIG)

        changed = copy.deepcopy(report)
        for index in range(2):
            target(changed, index)["minimumAvailable"] = 2
        with self.assertRaisesRegex(PROOF.Rejected, "observations cross"):
            PROOF.validate_rolling_update(receipt, changed, CONFIG)

    def test_passing_rollout_requires_typed_attachment_and_two_exact_completed_waves(self):
        receipt, report = self.fixture()
        members = {"scenario.json": PROOF.encoded(receipt), PROOF.S8_ROLLOUT: PROOF.encoded(report),
                   "screen.mov": b"recording fixture", "transcript.txt": b"transcript fixture"}

        def outcome():
            return PROOF.collect_scenario(CONFIG, "S8", set(members),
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

    def test_assemble_s8_cli_validates_captured_receipts_before_emitting_attachment(self):
        receipt, expected = self.fixture()
        with tempfile.TemporaryDirectory() as tmp:
            capture = Path(tmp)
            for name, document in {
                "scenario.json": receipt, "deployment-preview.json": expected["deploymentPreview"],
                "deployment-completed.json": expected["deployment"], "before.json": expected["before"],
            }.items():
                (capture / name).write_bytes(PROOF.encoded(document))
            for number, wave in enumerate(expected["waves"], start=1):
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

    def test_rejects_reused_approval_stale_peer_wrong_assignment_and_uncommitted_revision(self):
        receipt, report = self.fixture()
        changes = [
            ("unique approval", ("waves", 1, "preview", "approvalSHA256"), report["waves"][0]["preview"]["approvalSHA256"]),
            ("healthy observation", ("waves", 0, "during", 0, "replicas", 1, "observation", "observedAtMilliseconds"), 10),
            ("healthy observation", ("waves", 0, "during", 0, "replicas", 1, "observation", "health"), {"availability": "unavailable"}),
            ("assignment generation", ("waves", 0, "during", 0, "replicas", 1, "assignmentGeneration"), 1),
            ("predecessor stopped", ("waves", 0, "during", 0, "replicas", 0, "observation", "lifecycle"), "running"),
            ("exact preview", ("waves", 0, "confirmation", "replicas", 0, "phase"), "awaitingReadiness"),
            ("exact preview", ("waves", 1, "confirmation", "committedManifestSHA256"), None),
            ("applied revision", ("waves", 1, "after", "appliedManifestSHA256"), None),
        ]
        for error, path, value in changes:
            with self.subTest(path=path), self.assertRaisesRegex(PROOF.Rejected, error):
                changed = copy.deepcopy(report)
                parent = changed
                for key in path[:-1]:
                    parent = parent[key]
                parent[path[-1]] = value
                PROOF.validate_rolling_update(receipt, changed, CONFIG)


class LocalRehearsalTests(unittest.TestCase):
    def args(self, **overrides):
        return SimpleNamespace(**{
            "action": "rehearse", "tier": "T3", "control_node": None, "worker_node": None,
            "artifact": None, "artifact_sha256": None, "release_dir": None, "team_id": None,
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
        self.assertEqual(report["prerequisites"]["readiness"]["reason"], "verified-release-required")
        self.assertEqual(tuple(report["scenarios"]), tuple(PROOF.CHECKS))
        self.assertEqual(report["scenarios"]["S2"]["state"], "blocked")
        self.assertEqual(report["scenarios"]["S10"]["state"], "blocked")
        self.assertEqual(report["scenarios"]["S10"]["reason"], "verified-release-required")
        self.assertEqual(report["scenarios"]["S15"]["reason"], "two-node-topology")

    def test_partial_run_validates_each_capture_and_detects_credentials_without_exposing_them(self):
        with tempfile.TemporaryDirectory() as capture:
            capture = Path(capture)
            secret = b"hwjoin1.not-a-real-secret-just-a-test"
            for scenario in ("S3", "S4", "S5"):
                directory = capture / scenario
                directory.mkdir()
                (directory / "scenario.json").write_bytes(PROOF.encoded(fixture_receipt(
                    scenario, "passed", dict.fromkeys(PROOF.CHECKS[scenario], "transcript.txt"),
                    {CONTROL: {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}},
                )))
                (directory / "transcript.txt").write_bytes(secret if scenario == "S4" else b"operator capture fixture")
                (directory / "screen.mp4").write_bytes(b"recording fixture")
            args = self.args(capture=capture, control_node=CONTROL, worker_node=[WORKER], artifact=Path("artifact"),
                             artifact_sha256="a" * 64, release_dir=Path("release"), team_id="ABCDEFGHIJ")
            with patch.object(PROOF, "configuration", return_value=CONFIG):
                report = PROOF.rehearsal(args)
                self.assertEqual(PROOF.rehearsal(args, (b"disposable-test-canary",))["scenarios"]["S5"]["state"], "blocked")
            self.assertEqual(report["receiptBinding"], CONFIG)
            self.assertEqual(report["scenarios"]["S3"]["state"], "passed")
            self.assertIn("S3/transcript.txt", report["scenarios"]["S3"]["members"])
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
                         artifact=Path("artifact"), artifact_sha256="a" * 64, release_dir=Path("release"), team_id="ABCDEFGHIJ")
        with patch.object(PROOF, "configuration", return_value=CONFIG), \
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

    def test_s2_probe_invokes_plain_up_with_only_dry_run_and_json(self):
        with tempfile.TemporaryDirectory() as temporary:
            manifest = Path(temporary) / "hostwright.yaml"
            manifest.write_text("version: 3\nproject: proof-fixture\n")
            preview = plain_up_preview()
            with patch.object(PROOF, "command_output", return_value=PROOF.encoded(preview)) as output:
                observed = PROOF.observe_placement("hostwright", manifest, CONFIG)
            output.assert_called_once_with(
                ["hostwright", "up", str(manifest.resolve()), "--cluster", "--dry-run", "--json"],
                timeout=90, label="hostwright up --dry-run",
            )
            self.assertEqual(observed["clusterPlanSHA256"], preview["clusterPlanSHA256"])


class CommandCaptureTests(unittest.TestCase):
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
        self.command = ["hostwright", "down", str(self.manifest.resolve()), "--timeout", "30", "--parallelism", "1", "--json", "--cluster"]

    def run_operation(self, replies, *, confirmation=None, operation=None, exit_codes=None, action="teardown"):
        if exit_codes is None:
            exit_codes = [0] * len(replies)
        command_replies = [(code, PROOF.encoded(reply)) for code, reply in zip(exit_codes, replies, strict=True)]
        with (patch.object(PROOF, "command_output", return_value=VERSION.encode()),
              patch.object(PROOF, "command_result", side_effect=command_replies) as output):
            self.output = output
            return PROOF.workload_operation("hostwright", self.manifest, CONFIG, self.project, confirmation, operation, action)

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

        for confirmation, operation in (("f" * 64, self.operation), (self.plan, WORKER)):
            with self.subTest(confirmation=confirmation, operation=operation), self.assertRaisesRegex(PROOF.Rejected, "preview changed"):
                self.run_operation([self.preview], confirmation=confirmation, operation=operation)
            self.assertEqual(self.output.call_count, 1)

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


class IngressEvidenceTests(unittest.TestCase):
    def test_observes_real_http_and_websocket_responses_and_seals_only_exact_worker_evidence(self):
        challenge = "e" * 64
        routes = []
        faults = set()

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def do_GET(self):
                routes.append((self.headers["Host"], self.path))
                marker = b"f" * 64 if "wrong-body" in faults else challenge.encode("ascii")
                self.close_connection = True
                if self.path == "/proof-http":
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(marker)))
                    self.end_headers()
                    self.wfile.write(marker)
                elif self.path == "/proof-ws":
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
        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            port = server.server_address[1]
            serving = threading.Thread(target=server.serve_forever)
            serving.start()
            try:
                with patch.object(PROOF, "read_project_status", return_value=status) as read_status:
                    report = PROOF.observe_s4("hostwright", project, "proof.example", port, challenge, CONFIG)
                self.assertEqual(read_status.call_count, 2)
                self.assertEqual(routes, [("proof.example", "/proof-http"), ("proof.example", "/proof-ws")])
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
        with self.assertRaisesRegex(PROOF.Rejected, "ingress observation for both"):
            collect(report, check_attachment="transcript.txt")
        with self.assertRaisesRegex(PROOF.Rejected, "control node and the observed worker"):
            collect(report, node_ids=(CONTROL,))
        for change, message in (
            (("statusAfter", "replicas", 0, "nodeUUID", CONTROL), "exact running assignments"),
            (("statusAfter", "replicas", 0, "assignmentGeneration", 8), "placement changed"),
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


class SecretSurfaceEvidenceTests(unittest.TestCase):
    project = "11111111-2222-3333-4444-555555555551"
    canary = "disposable-surface-canary-value"

    def setUp(self):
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
        return PROOF.scan_secret_surfaces(self.root, node, self.project, CONFIG, self.patterns)

    def test_scans_real_state_and_exports_only_surface_digests(self):
        (self.root / PROOF.S5_SIDECARS["stateJournal"]).touch()
        report = self.scan()
        self.assertEqual(report["receiptBinding"], CONFIG)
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

    def test_s5_bundle_requires_both_scans_and_exact_node_evidence(self):
        checks = dict.fromkeys(PROOF.CHECKS["S5"], "transcript.txt")
        checks["redacted-surfaces"] = PROOF.S5_CONTROL_SCAN
        checks["delivered-after-grant"] = PROOF.S5_WORKER_EVENTS
        checks["removed-on-scale-down"] = PROOF.S5_SCALE_DOWN
        receipt = fixture_receipt("S5", "passed", checks, {
            node: {"auditHeadSHA256": "a" * 64, "eventCursor": 1, "stateSHA256": "b" * 64}
            for node in (CONTROL, WORKER)
        })
        documents = {
            "scenario.json": receipt, PROOF.S5_CONTROL_SCAN: self.scan(CONTROL), PROOF.S5_WORKER_SCAN: self.scan(),
            PROOF.S5_GRANT: {"kind": "cluster.policy.secrets", "allowed": True, "nodeUUID": WORKER, "projectUUID": self.project},
        }

        original, reduced = str(uuid.uuid4()), str(uuid.uuid4())
        replicas = [str(uuid.uuid4()), str(uuid.uuid4())]
        instances = [str(uuid.uuid4()), str(uuid.uuid4())]

        def status(operation, generation, count):
            return {"kind": "status.cluster.project", "projectUUID": self.project, "operationUUID": operation,
                    "replicas": [
                        {"service": "api", "index": i, "nodeUUID": WORKER, "placementID": replicas[i],
                         "assignmentGeneration": generation, "assignmentOutcome": "executed", "observationStatus": "observed",
                         "observation": {"lifecycle": "running", "resourceUUID": replicas[i],
                                         "runtimeInstanceUUID": instances[i], "observedAtMilliseconds": generation}}
                        for i in range(count)
                    ]}

        def event(kind, operation):
            return {"type": "cluster.secret." + kind, "clusterOperationUUID": operation, "cursor": kind,
                    "payloadJSONRedacted": PROOF.encoded({
                        "nodeUUID": WORKER, "clusterOperationUUID": operation, "name": "API_TEST_VALUE",
                    }).decode()}

        documents.update({
            PROOF.S5_BEFORE: status(original, 1, 2), PROOF.S5_AFTER: status(reduced, 2, 1),
            PROOF.S5_SCALE_DOWN: {"projectUUID": self.project, "operationUUID": reduced,
                                 "clusterPlanSHA256": "c" * 64, "nodes": [{"nodeUUID": WORKER, "outcome": {"status": "executed"}}]},
            PROOF.S5_WORKER_EVENTS: {"kind": "cluster.events", "schemaVersion": 1, "status": "ready",
                                    "mode": "cursor-page", "nextCursor": "revoked",
                                    "events": [event("delivered", original), event("revoked", reduced)]},
        })

        def collect():
            captures = {name: PROOF.encoded(document) for name, document in documents.items()}
            captures.update({"transcript.txt": b"reviewed S5 transcript", "screen.mov": b"reviewed capture"})
            return PROOF.collect_scenario(
                CONFIG, "S5", set(captures), lambda member: io.BytesIO(captures[member.split("/")[1]]), self.patterns,
            )

        result, _ = collect()
        self.assertEqual(result, "passed")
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
        with self.assertRaisesRegex(PROOF.Rejected, "matching delivery and scale-down revocation"):
            collect()
        documents[PROOF.S5_WORKER_EVENTS]["events"][-1] = event("revoked", reduced)
        self.assertEqual(collect()[0], "passed")
        del documents[PROOF.S5_WORKER_SCAN]["surfaces"]["state"]
        with self.assertRaisesRegex(PROOF.Rejected, "must cover logs"):
            collect()


class DrainEvidenceTests(unittest.TestCase):
    def captures(self):
        project, stateful, scheduled = ("11111111-2222-3333-4444-55555555555" + value for value in "123")
        before, drained, queue_op, preview_op = ("11111111-2222-3333-4444-55555555555" + value for value in "4567")
        confirmation = "a" * 64
        receipt = fixture_receipt("S9", "passed", {
            "stateless-moved": PROOF.S9_COMPLETION, "stateful-refusal": PROOF.S9_QUEUE_REFUSAL, "uncordon": PROOF.S9_UNCORDON,
        }, {node: {"stateSHA256": "b" * 64, "auditHeadSHA256": "c" * 64, "eventCursor": 1} for node in (CONTROL, WORKER)})
        drain = {"projectUUID": project.upper(), "sourceNodeUUID": WORKER.upper(),
                 "operationUUID": drained.upper(), "confirmationSHA256": confirmation}

        def status(proj, operation, service, node, epoch, moment):
            placement = PROOF.s2_placement_id(proj, service, 0, node, epoch)
            return {
                "kind": "status.cluster.project", "projectUUID": proj.upper(), "operationUUID": operation.upper(),
                "replicas": [{
                    "service": service, "index": 0, "nodeUUID": node.upper(), "placementID": placement.upper(),
                    "assignmentGeneration": 2, "assignmentOutcome": "executed", "observationStatus": "observed",
                    "observation": {
                        "lifecycle": "running", "resourceUUID": placement.upper(), "observedAtMilliseconds": moment,
                        "runtimeInstanceUUID": "11111111-2222-3333-4444-555555555558",
                    },
                }],
            }

        return {
            "scenario.json": receipt,
            PROOF.S9_BEFORE: status(project, before, "api", WORKER, 1, 100),
            PROOF.S9_PREVIEW: {"kind": "node.drain.project-preview", **drain, "moves": [
                {"serviceName": "api", "replicaIndex": 0, "nodeUUID": CONTROL.upper(), "epoch": 2},
            ]},
            PROOF.S9_COMPLETION: {"kind": "node.drain.project", **drain, "nodeOutcomes": {CONTROL: {"status": "executed"}}},
            PROOF.S9_AFTER: status(project, drained, "api", CONTROL, 2, 200),
            PROOF.S9_QUEUE_BEFORE: status(stateful, queue_op, "queue", WORKER, 1, 200),
            PROOF.S9_QUEUE_REFUSAL: {
                "kind": "error", "code": "HW-SECURITY-001", "exitCode": 71,
                "message": "Drain is held for stateful or secret-using service 'queue'.",
            },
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
            (PROOF.S9_COMPLETION, ("confirmationSHA256",), "d" * 64, "does not match the preview"),
            (PROOF.S9_COMPLETION, ("nodeOutcomes", CONTROL, "status"), "pending", "did not execute"),
            (PROOF.S9_PREVIEW, ("moves", 0, "epoch"), 3, "did not move"),
            (PROOF.S9_AFTER, ("operationUUID",), WORKER, "did not move"),
            (PROOF.S9_AFTER, ("replicas", 0, "observationStatus"), "last-known", "current executed assignment"),
            (PROOF.S9_QUEUE_AFTER, ("replicas", 0, "assignmentGeneration"), 3, "retain its original"),
            (PROOF.S9_QUEUE_AFTER, ("replicas", 0, "observation", "runtimeInstanceUUID"), WORKER, "retain its original"),
            (PROOF.S9_QUEUE_REFUSAL, ("message",), "Cordon the selected worker before draining the project.", "queue-specific"),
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

        self.assertEqual(collect(documents)[0], "passed")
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
        self.receipt = fixture_receipt("S12", "passed", checks, {
            node: {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}
            for node in (CONTROL, WORKER)
        })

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
        for file, field, replacement, error in (
            (PROOF.S12_REMOVAL, "condition", "Ready", "must record a revocation"),
            (PROOF.S12_REMOVAL, "clusterOperationUUID", "invalid", "operation UUID is invalid"),
            (PROOF.S12_REMOVAL, "nodeUUID", CONTROL, "must record a revocation"),
            (PROOF.S12_RESET_PREVIEW, "targets", True, "must identify the revoked worker"),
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
    def captures(self):
        project = "11111111-2222-3333-4444-555555555555"
        assignment = "11111111-2222-3333-4444-555555555556"
        placement = "11111111-2222-3333-4444-555555555557"
        request = "11111111-2222-3333-4444-555555555558"
        target = f"cluster.node.{WORKER}.placement.{placement}"
        control_head, worker_head = "c" * 64, "d" * 64

        def audit_export(head, phases):
            anchor = {"segmentDigest": f"sha256:{head}"}
            return {
                "schemaVersion": 1,
                "verification": {"health": "healthy", "databaseHead": anchor, "externalHead": anchor, "recordCount": 2},
                "records": [{"record": {
                    "action": "operation", "reasonCode": f"cluster.logs.{phase}", "outcome": phase,
                    "operationRef": assignment, "requestID": request, "target": target,
                    "payloadDigest": "sha256:" + "e" * 64, "planRef": "sha256:" + "f" * 64,
                }} for phase in phases],
            }

        receipt = fixture_receipt("S7", "passed", {
            "worker-logs": PROOF.S7_LOGS, "worker-events": PROOF.S7_EVENTS,
            "correlated-audit-chains": PROOF.S7_CONTROL_AUDIT, "worker-exec": "exec.txt",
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
            PROOF.S7_CONTROL_AUDIT: audit_export(control_head, ("issued", "succeeded")),
            PROOF.S7_WORKER_AUDIT: audit_export(worker_head, ("accepted", "succeeded")),
        }

    def collect(self, documents):
        captures = {name: PROOF.encoded(value) for name, value in documents.items()}
        captures.update({"transcript.txt": b"reviewed scenario", "exec.txt": b"reviewed remote exec", "screen.mov": b"reviewed capture"})
        return PROOF.collect_scenario(
            CONFIG, "S7", set(captures), lambda member: io.BytesIO(captures[member.split("/")[1]]), (),
        )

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


class StarRelayEvidenceTests(unittest.TestCase):
    destination = "01234567-abcd-1234-abcd-0123456789ef"
    config = {**CONFIG, "workerNodeUUIDs": [WORKER, destination]}
    response = b"challenge echoed by destination\n"

    def captures(self):
        binding = {"scenarioID": "S15", **self.config}
        operation = "11111111-2222-3333-4444-555555555556"
        request = "11111111-2222-3333-4444-555555555557"
        heads = {CONTROL: "c" * 64, WORKER: "d" * 64, self.destination: "e" * 64}
        receipt = fixture_receipt("S15", "passed", {"worker-to-worker-via-control": PROOF.S15_OBSERVATION}, {
            node: {"eventCursor": 1, "auditHeadSHA256": head, "stateSHA256": "a" * 64} for node, head in heads.items()
        })
        receipt["receiptBinding"] = binding

        def audit_export(node, side, subject, phases):
            anchor = {"segmentDigest": f"sha256:{heads[node]}"}
            return {
                "schemaVersion": 1,
                "verification": {"health": "healthy", "databaseHead": anchor, "externalHead": anchor, "recordCount": 2},
                "records": [{"record": {
                    "action": "operation", "reasonCode": f"cluster.service-open.{side}.{phase}", "outcome": phase,
                    "requestID": request, "operationRef": operation, "subjectID": subject,
                    "target": f"cluster.node.{self.destination}.service",
                    "payloadDigest": "sha256:" + "a" * 64, "planRef": "sha256:" + "b" * 64,
                }} for phase in phases],
            }

        return {
            "scenario.json": receipt,
            PROOF.S15_OBSERVATION: {
                "schemaVersion": 1, "kind": "hostwright-cluster-star-relay-observation", "receiptBinding": binding,
                "sourceWorkerUUID": WORKER, "destinationWorkerUUID": self.destination,
                "operationUUID": operation, "requestUUID": request,
                "responseSHA256": hashlib.sha256(self.response).hexdigest(),
            },
            PROOF.S15_CONTROL_AUDIT: audit_export(CONTROL, "control", WORKER, ("issued", "verified")),
            PROOF.S15_WORKER_AUDIT: audit_export(self.destination, "worker", CONTROL, ("accepted", "prepared")),
        }

    def collect(self, documents, response=None):
        captures = {name: PROOF.encoded(value) for name, value in documents.items()}
        captures.update({"transcript.txt": b"worker relay invocation", "screen.mov": b"reviewed capture",
                         PROOF.S15_RESPONSE: self.response if response is None else response})
        return PROOF.collect_scenario(
            self.config, "S15", set(captures), lambda member: io.BytesIO(captures[member.split("/")[1]]), (),
        )

    def test_s15_requires_the_exact_worker_to_worker_open(self):
        outcome, members = self.collect(self.captures())
        self.assertEqual(outcome, "passed")
        self.assertIn(f"S15/{PROOF.S15_RESPONSE}", members)

    def test_s15_refuses_changed_scope_or_phases(self):
        changes = [
            (PROOF.S15_OBSERVATION, ("destinationWorkerUUID",), WORKER, "distinct enrolled workers"),
            (PROOF.S15_OBSERVATION, ("sourceWorkerUUID",), CONTROL, "distinct enrolled workers"),
            (PROOF.S15_OBSERVATION, ("requestUUID",), self.destination, "audit phases"),
            (PROOF.S15_WORKER_AUDIT, ("records", 1, "record", "operationRef"), WORKER, "record differs"),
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

    def test_s15_refuses_swapped_response_or_missing_destination_audit(self):
        with self.assertRaisesRegex(PROOF.Rejected, "response digest differs"):
            self.collect(self.captures(), response=b"unrelated response")
        documents = self.captures()
        del documents[PROOF.S15_WORKER_AUDIT]
        with self.assertRaisesRegex(PROOF.Rejected, "both audit exports"):
            self.collect(documents)


class BundleTests(unittest.TestCase):
    def test_release_report_must_have_the_artifact_and_canonical_tag(self):
        release = CONFIG["verifiedRelease"]
        args = SimpleNamespace(team_id=release["signerTeamIdentifier"], dist_tool="unused-fixture", release_dir=Path("fixture"))
        report = {
            "schemaVersion": 1, "kind": "trustedReleaseVerification", "status": "passed",
            "signerTeamIdentifier": args.team_id, "sourceCommit": release["sourceCommit"],
            "releaseTag": release["releaseTag"], "packageVersion": release["packageVersion"],
            "archive": {"sha256": CONFIG["artifactSHA256"], "sizeBytes": 10},
            "package": {"sha256": "f" * 64, "sizeBytes": 25},
        }
        with patch.object(PROOF, "command_output", return_value=PROOF.encoded(report)):
            self.assertEqual(PROOF.verified_release(args, CONFIG["artifactSHA256"], 10), release)
            with self.assertRaisesRegex(PROOF.Rejected, "artifact is absent"):
                PROOF.verified_release(args, CONFIG["artifactSHA256"], 11)
        malformed = {**report, "releaseTag": "v0.0.2"}
        with patch.object(PROOF, "command_output", return_value=PROOF.encoded(malformed)):
            with self.assertRaisesRegex(PROOF.Rejected, "identity is invalid"):
                PROOF.verified_release(args, CONFIG["artifactSHA256"], 10)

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
                PROOF.verify(args, CONFIG, ())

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
            for forbidden in (canary, enrollment_token):
                transcript.write_bytes(b" " * (PROOF.CHUNK - 4) + forbidden)
                with self.assertRaisesRegex(PROOF.Rejected, "credential found"):
                    PROOF.seal(args, CONFIG, (canary,))
                self.assertFalse(args.bundle.exists())

            transcript.write_bytes(b"observed S1 failure fixture")
            expected = PROOF.seal(args, CONFIG, (canary,))
            self.assertEqual(expected["scenarios"]["S1"], "failed")
            self.assertEqual(expected["scenarios"]["S15"], "unproved-two-node-topology")
            self.assertEqual(stat.S_IMODE(args.bundle.stat().st_mode), 0o600)
            self.assertEqual(PROOF.verify(args, CONFIG, (canary,)), expected)
            with self.assertRaises(FileExistsError):
                PROOF.seal(args, CONFIG, (canary,))

            original_path = args.bundle
            for field in ("archive comment", "member comment", "trailing bytes"):
                with self.subTest(field=field):
                    args.bundle = root / (field + ".zip")
                    with zipfile.ZipFile(original_path) as original, zipfile.ZipFile(args.bundle, "x") as archive:
                        if field == "archive comment":
                            archive.comment = enrollment_token
                        for member in original.namelist():
                            info = zipfile.ZipInfo(member)
                            if field == "member comment" and member == "S1/transcript.txt":
                                info.comment = enrollment_token
                            archive.writestr(info, original.read(member))
                    if field == "trailing bytes":
                        with args.bundle.open("ab") as output:
                            output.write(enrollment_token)
                    with self.assertRaisesRegex(PROOF.Rejected, "credential found"):
                        PROOF.verify(args, CONFIG, (canary,))

            for replacement, error in ((b"changed", "member digest"), (enrollment_token, "credential found")):
                args.bundle = root / ("changed-" + error.replace(" ", "-") + ".zip")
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
