#!/usr/bin/env python3
"""Exercise cluster proof validation without producing qualification evidence."""
import copy
import importlib.util
import io
from pathlib import Path
import stat
import tempfile
from types import SimpleNamespace
import unittest
import zipfile
from unittest.mock import patch


SPEC = importlib.util.spec_from_file_location("cluster_proof_evidence", Path(__file__).with_name("cluster-proof-evidence.py"))
PROOF = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PROOF)

CONTROL = "01234567-abcd-1234-abcd-0123456789ab"
WORKER = "01234567-abcd-1234-abcd-0123456789cd"
VERSION = "0.0.3-dev.1"
CONFIG = {
    "tier": "T3",
    "artifactSHA256": "a" * 64,
    "controlNodeUUID": CONTROL,
    "workerNodeUUIDs": [WORKER],
    "verifiedRelease": {"sourceCommit": "b" * 40, "packageVersion": VERSION},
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
            members[f"{scenario}/scenario.json"] = PROOF.encoded({
                "outcome": "failed", "durationMilliseconds": 1,
                "checks": dict.fromkeys(PROOF.CHECKS[scenario], "transcript.txt"),
                "nodeEvidence": {CONTROL: node_evidence},
            })
        receipt = {
            "outcome": "passed", "durationMilliseconds": 1, "checks": checks,
            "nodeEvidence": {CONTROL: node_evidence, WORKER: node_evidence},
        }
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
        self.assertEqual(report["scenarios"]["S15"]["reason"], "two-node-topology")

    def test_partial_run_validates_each_capture_and_detects_credentials_without_exposing_them(self):
        with tempfile.TemporaryDirectory() as capture:
            capture = Path(capture)
            secret = b"hwjoin1.not-a-real-secret-just-a-test"
            for scenario in ("S3", "S4", "S5"):
                directory = capture / scenario
                directory.mkdir()
                (directory / "scenario.json").write_bytes(PROOF.encoded({
                    "outcome": "passed", "durationMilliseconds": 1,
                    "checks": dict.fromkeys(PROOF.CHECKS[scenario], "transcript.txt"),
                    "nodeEvidence": {CONTROL: {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}},
                }))
                (directory / "transcript.txt").write_bytes(secret if scenario == "S4" else b"operator capture fixture")
                (directory / "screen.mp4").write_bytes(b"recording fixture")
            args = self.args(capture=capture, control_node=CONTROL, worker_node=[WORKER], artifact=Path("artifact"),
                             artifact_sha256="a" * 64, release_dir=Path("release"), team_id="ABCDEFGHIJ")
            with patch.object(PROOF, "configuration", return_value=CONFIG):
                report = PROOF.rehearsal(args)
                self.assertEqual(PROOF.rehearsal(args, (b"disposable-test-canary",))["scenarios"]["S5"]["state"], "passed")
            self.assertEqual(report["scenarios"]["S3"]["state"], "passed")
            self.assertIn("S3/transcript.txt", report["scenarios"]["S3"]["members"])
            self.assertEqual(report["scenarios"]["S4"]["reason"], "capture-invalid")
            self.assertEqual(report["scenarios"]["S5"]["reason"], "secret-canary-scan-required")
            self.assertEqual(report["scenarios"]["S6"]["state"], "unproved")
            self.assertNotIn(secret, PROOF.encoded(report))

    def test_dry_run_report_binds_exact_topology_and_does_not_pass_the_scenario(self):
        preview = {
            "kind": "cluster.lifecycle.preview", "operationUUID": CONTROL.upper(),
            "placement": {"projectUUID": WORKER.upper(), "replicas": [
                {"serviceName": "web", "replicaIndex": 0, "nodeUUID": WORKER.upper(), "epoch": 1,
                 "internalOutput": "example.invalid:1234"},
            ]},
            "commitment": {"clusterPlanSHA256": "e" * 64},
        }
        observation = PROOF.placement_dry_run(preview, CONFIG)
        self.assertEqual(observation["replicas"][0]["nodeUUID"], WORKER)
        self.assertEqual(observation["artifactSHA256"], CONFIG["artifactSHA256"])
        self.assertNotIn(b"example.invalid", PROOF.encoded(observation))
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


class BundleTests(unittest.TestCase):
    def test_seal_checks_every_capture_and_verify_rechecks_digests(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            capture = root / "capture"
            capture.mkdir()
            args = SimpleNamespace(capture=capture, bundle=root / "proof.zip")
            canary = b"disposable-bundle-canary"
            for scenario, checks in PROOF.CHECKS.items():
                if scenario == "S15":
                    continue
                directory = capture / scenario
                directory.mkdir()
                (directory / "transcript.txt").write_bytes(b"observed failure fixture")
                (directory / "scenario.json").write_bytes(PROOF.encoded({
                    "outcome": "failed",
                    "durationMilliseconds": 1,
                    "checks": dict.fromkeys(checks, "transcript.txt"),
                    "nodeEvidence": {CONTROL: {"stateSHA256": "c" * 64, "auditHeadSHA256": "d" * 64, "eventCursor": 1}},
                }))

            transcript = capture / "S1" / "transcript.txt"
            transcript.write_bytes(b" " * (PROOF.CHUNK - 4) + canary)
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

            changed = root / "changed.zip"
            with zipfile.ZipFile(args.bundle) as original, zipfile.ZipFile(changed, "x") as archive:
                for member in original.namelist():
                    content = b"changed" if member == "S1/transcript.txt" else original.read(member)
                    archive.writestr(member, content)
            args.bundle = changed
            with self.assertRaisesRegex(PROOF.Rejected, "member digest"):
                PROOF.verify(args, CONFIG, (canary,))


if __name__ == "__main__":
    unittest.main()
