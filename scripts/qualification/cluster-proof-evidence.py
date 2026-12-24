#!/usr/bin/env python3
"""Inspect local rehearsal readiness, record observations, and verify cluster proof evidence."""

import argparse
import base64
import binascii
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import getpass
import hashlib
import http.client
import io
import ipaddress
import json
import math
import os
from pathlib import Path
import platform
import re
import selectors
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import uuid
import warnings
import zipfile


# Allow the full 300-second unary deadline plus authentication and CLI startup.
# Killing the CLI sooner can interrupt a partially applied operation.
CONFIRMATION_TIMEOUT_SECONDS = 315

CHECKS = {
    "S1": ("clean-installs", "nodes-ready", "same-release"),
    "S2": ("confirmed-plan", "all-replicas-ready", "placement-explanations"),
    "S3": ("service-dns", "server-first", "worker-service-through-nat", "port-conflict-refused"),
    "S4": ("worker-http", "worker-websocket"),
    "S5": ("deny-before-grant", "delivered-after-grant", "removed-on-scale-down", "redacted-surfaces"),
    "S6": ("signed-worker-image", "control-only-trust", "unsigned-refused"),
    "S7": ("worker-logs", "worker-exec", "worker-events", "correlated-audit-chains"),
    "S8": ("updated-across-nodes", "disruption-budget-observed"),
    "S9": ("stateless-moved", "stateful-refusal", "uncordon"),
    "S10": ("worker-serving", "not-ready-then-unknown", "stateless-replaced", "superseded-stopped", "stateful-singleton"),
    "S11": ("worker-restarted", "control-restarted", "exact-operation-resumed", "no-duplicates"),
    "S12": ("active-stream-closed", "credentials-revoked", "reconnect-refused", "owned-only-reset"),
    "S13": ("wrong-ca-refused", "revoked-cert-refused", "replayed-token-refused", "unlisted-ip-refused"),
    "S14": ("direct-and-relayed-measurements",),
    "S15": ("worker-to-worker-via-control",),
}
SCENARIOS = {
    "S1": "Clean installation and enrollment",
    "S2": "Confirmed four-service deployment",
    "S3": "Service DNS and traffic in both directions through NAT",
    "S4": "HTTP and WebSocket ingress to a worker",
    "S5": "Secret policy, delivery, removal and redaction",
    "S6": "Delegated image trust and unsigned image refusal",
    "S7": "Remote logs, exec, events and audit",
    "S8": "Rolling update within the disruption budget",
    "S9": "Fenced drain and uncordon",
    "S10": "Partition, stateless replacement and fenced reconnect",
    "S11": "Control and worker restart recovery",
    "S12": "Node removal with an open stream and owned-resource reset",
    "S13": "Negative enrollment and peer authorization checks",
    "S14": "Direct and relayed network measurements",
    "S15": "Worker-to-worker traffic through the control Mac",
}
RELEASE_ARGUMENTS = ("control_node", "worker_node", "artifact", "artifact_sha256", "release_dir", "team_id", "source_commit")
S1_READINESS = "node-readiness.json"
S1_INSTALLATIONS = "clean-installations.json"
S2_DEPLOYMENT_PREVIEW = "deployment-preview.json"
S2_DEPLOYMENT = "deployment.json"
S2_OBSERVATION = "deployment-observation.json"
S2_RECEIPTS = {S2_DEPLOYMENT_PREVIEW, S2_DEPLOYMENT, S2_OBSERVATION}
S2_TEARDOWN = "teardown.json"
S2_REMOVAL = "removal.json"
S2_REPLICAS = {("api", 0), ("db", 0), ("queue", 0), ("web", 0), ("web", 1)}
S3_SERVER_FIRST = "server-first.json"
S3_PORT_CONFLICT = "port-conflict.json"
S3_WORKER_TO_API = "worker-to-api.json"
S3_CONTROL_TO_QUEUE = "control-to-queue.json"
S3_CONTROL_AUDIT = "control-audit.json"
S3_WEB_AUDIT = "web-worker-audit.json"
S3_QUEUE_AUDIT = "queue-worker-audit.json"
S3_NAT_STAGES = ("baseline", "before-probes", "after-probes")
S3_NAT_RECEIPTS = {stage: f"nat-{stage}.json" for stage in S3_NAT_STAGES}
S3_RECEIPTS = S2_RECEIPTS | {S3_SERVER_FIRST, S3_PORT_CONFLICT, S3_WORKER_TO_API, S3_CONTROL_TO_QUEUE} | set(S3_NAT_RECEIPTS.values())
S4_INGRESS = "ingress-observation.json"
S4_PREVIEW = "deployment-preview.json"
S4_DEPLOYMENT = "deployment.json"
S4_CONTROL_AUDIT = "control-audit.json"
S4_WORKER_AUDIT = "worker-audit.json"
S5_CONTROL_SCAN = "control-redaction.json"
S5_WORKER_SCAN = "worker-redaction.json"
S5_GRANT = "secret-grant.json"
S5_DENIAL = "secret-denial.json"
S5_BEFORE = "secret-status-before.json"
S5_AFTER = "secret-status-after.json"
S5_SCALE_DOWN = "secret-scale-down.json"
S5_WORKER_EVENTS = "secret-worker-events.json"
S5_RECEIPTS = {S5_CONTROL_SCAN, S5_WORKER_SCAN, S5_GRANT, S5_DENIAL, S5_BEFORE, S5_AFTER, S5_SCALE_DOWN, S5_WORKER_EVENTS}
S5_POLICY_REFUSAL = {"kind": "error", "code": "HW-SECRET-005", "exitCode": 71,
                     "message": "No eligible enrolled worker is authorized to receive this project's secrets."}
S5_SURFACES = {"logs": "logs.txt", "events": "events.jsonl", "state": "state.sqlite3", "diagnostics": "diagnostics.txt"}
S5_SIDECARS = {"stateWAL": "state.sqlite3-wal", "stateJournal": "state.sqlite3-journal"}
S5_SURFACE_LIMIT = 256 * 1024 * 1024
S6_SIGNED_TRUST = "signed-trust.json"
S6_UNSIGNED_TRUST = "unsigned-trust.json"
S6_STATUS = "signed-worker-status.json"
S6_IMAGE = "worker-image.json"
S6_DENIAL = "unsigned-denial.json"
S6_RECEIPTS = {S6_SIGNED_TRUST, S6_UNSIGNED_TRUST, S6_STATUS, S6_IMAGE, S6_DENIAL}
S7_LOGS = "replica-logs.json"
S7_EVENTS = "worker-events.json"
S7_EXEC = "worker-exec.json"
S7_EXEC_OUTPUT = "worker-exec-result.json"
S7_CONTROL_AUDIT = "control-audit.json"
S7_WORKER_AUDIT = "worker-audit.json"
S7_RECEIPTS = {S7_LOGS, S7_EVENTS, S7_EXEC, S7_CONTROL_AUDIT, S7_WORKER_AUDIT}
S14_MEASUREMENT = "measurement.json"
S14_PREVIEW = "deployment-preview.json"
S14_DEPLOYMENT = "deployment.json"
S14_CONTROL_AUDIT = "control-audit.json"
S14_WORKER_AUDIT = "worker-audit.json"
S14_PROBE_EXIT = "probe-exit.json"
TIMED_WORKLOAD_DEPLOYMENTS = {"S4": S4_DEPLOYMENT, "S14": S14_DEPLOYMENT}
S15_OBSERVATION = "relay-observation.json"
S15_RESPONSE = "relay-response.txt"
S15_SOURCE_AUDIT = "source-audit.json"
S15_CONTROL_AUDIT = "control-audit.json"
S15_WORKER_AUDIT = "worker-audit.json"
S15_RECEIPTS = {S15_OBSERVATION, S15_SOURCE_AUDIT, S15_CONTROL_AUDIT, S15_WORKER_AUDIT}
SIGNED_AUDIT_EXPORTS = {
    "S3": {S3_CONTROL_AUDIT, S3_WEB_AUDIT, S3_QUEUE_AUDIT},
    "S4": {S4_CONTROL_AUDIT, S4_WORKER_AUDIT},
    "S7": {S7_CONTROL_AUDIT, S7_WORKER_AUDIT},
    "S14": {S14_CONTROL_AUDIT, S14_WORKER_AUDIT},
    "S15": {S15_SOURCE_AUDIT, S15_CONTROL_AUDIT, S15_WORKER_AUDIT},
}
S8_ROLLOUT = "rollout-observation.json"
S9_BEFORE = "drain-before.json"
S9_PREVIEW = "drain-preview.json"
S9_COMPLETION = "drain-completed.json"
S9_AFTER = "drain-after.json"
S9_QUEUE_BEFORE = "queue-before.json"
S9_QUEUE_REFUSAL = "queue-refusal.json"
S9_QUEUE_AFTER = "queue-after.json"
S9_UNCORDON = "uncordon.json"
S9_SCHEDULING = "uncordoned-up-preview.json"
S9_RECEIPTS = {S9_BEFORE, S9_PREVIEW, S9_COMPLETION, S9_AFTER, S9_QUEUE_BEFORE, S9_QUEUE_REFUSAL,
               S9_QUEUE_AFTER, S9_UNCORDON, S9_SCHEDULING}
S10_STAGES = {"before": "Ready", "not-ready": "NotReady", "unknown": "Unknown", "recovered": "Ready"}
S10_TRAFFIC = "source-traffic.json"
S10_RECOVERED = "partition-recovered.json"
WORKER_CLOCK_TOLERANCE_MS = 1_000
INSTALLATION_TIMESTAMP_RESOLUTION_MS = 1_000
S10_RECEIPTS = {f"partition-{stage}.json" for stage in S10_STAGES} | {S10_TRAFFIC}
S11_PREVIEW = "restart-preview.json"
S11_INTERRUPTED = "restart-interrupted.json"
S11_RECOVERED = "restart-recovered.json"
S11_BEFORE = "restart-before.json"
S11_AFTER = "restart-after.json"
S11_RECEIPTS = {S11_PREVIEW, S11_INTERRUPTED, S11_RECOVERED, S11_BEFORE, S11_AFTER}
WORKLOAD_CLEANUP_RECEIPTS = {S2_TEARDOWN, S2_REMOVAL}
S4_WORKLOAD_RECEIPTS = {S4_PREVIEW, S4_DEPLOYMENT} | WORKLOAD_CLEANUP_RECEIPTS
S14_WORKLOAD_RECEIPTS = {S14_PREVIEW, S14_DEPLOYMENT} | WORKLOAD_CLEANUP_RECEIPTS
S12_REMOVAL = "node-remove.json"
S12_RESET_PREVIEW = "node-reset-preview.json"
S12_RESET_COMPLETION = "node-reset-completion.json"
S12_RECEIPTS = {S12_REMOVAL, S12_RESET_PREVIEW, S12_RESET_COMPLETION}
S12_INVENTORY = {"before": "reset-inventory-before.json", "after": "reset-inventory-after.json"}
S13_REFUSALS = {check: f"{check}.txt" for check in CHECKS["S13"]}
S13_ROSTERS = {"roster-before.json", "roster-after.json"}
TIER_MODES = {"T2b": "rehearsal", "T3": "rehearsal", "T4": "live"}
HEX = re.compile(r"[0-9a-f]{64}")
ATTACHMENT = re.compile(r"[a-z][a-z0-9-]{0,60}\.(?:jsonl?|txt)")
SCREEN = re.compile(r"screen\.(?:mp4|mov)")
TOKEN = re.compile(rb"hwjoin1\.[A-Za-z0-9_-]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----")
ASCII_ESCAPE = re.compile(rb"\\u00([0-7][0-9A-Fa-f])|%([0-7][0-9A-Fa-f])")
UTF16_JOIN_TOKENS = (
    re.compile(re.escape("hwjoin1.".encode("utf-16-le")) + rb"(?:[A-Za-z0-9_-]\x00){16}"),
    re.compile(re.escape("hwjoin1.".encode("utf-16-be")) + rb"(?:\x00[A-Za-z0-9_-]){16}"),
)
TEXT_LIMIT = 4 * 1024 * 1024
AUDIT_LIMIT = 32 * 1024 * 1024
VIDEO_LIMIT = 2 * 1024 ** 3
MAX_ATTACHMENTS = 32
CHUNK = 256 * 1024
ZIP_METADATA_LIMIT = 2 * 1024 * 1024


class Rejected(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise Rejected(message)


def unique_fields(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs), "duplicate JSON field")
    return result


def reject_constant(_):
    raise Rejected("nonfinite JSON number")


def decode(data):
    value = json.loads(data, object_pairs_hook=unique_fields, parse_constant=reject_constant)
    require(isinstance(value, dict), "expected a JSON object")
    return value


def encoded(value):
    return (json.dumps(value, sort_keys=True, indent=2, allow_nan=False) + "\n").encode()


def digest(value):
    return isinstance(value, str) and HEX.fullmatch(value) is not None


def node_id(value):
    require(isinstance(value, str), "expected a node UUID")
    canonical = str(uuid.UUID(value))
    require(value == canonical and canonical != str(uuid.UUID(int=0)), "expected a canonical nonzero node UUID")
    return canonical


def topology(args):
    control = node_id(args.control_node)
    workers = sorted(node_id(worker) for worker in args.worker_node)
    require(1 <= len(workers) <= 2 and len({control, *workers}) == len(workers) + 1, "expected one control and one or two distinct workers")
    require(args.tier != "T2b" or len(workers) == 1, "T2b uses one control and one worker GUI session")
    return {"controlNodeUUID": control, "workerNodeUUIDs": workers}


def configuration(args):
    require(digest(args.artifact_sha256), "expected a lowercase artifact SHA-256")
    pin = args.proof_manifest_sha256
    require((pin is None and args.tier != "T4") or digest(pin), "expected an approved proof manifest SHA-256")
    restart_pin = args.restart_manifest_sha256
    require(restart_pin is None or (digest(restart_pin) and restart_pin != pin),
            "expected a distinct approved S11 manifest SHA-256")
    rollout_pin = args.rollout_base_manifest_sha256
    require(rollout_pin is None or (digest(rollout_pin) and rollout_pin not in (pin, restart_pin)),
            "expected a distinct approved S8 deployment manifest SHA-256")
    network_pin = getattr(args, "network_manifest_sha256", None)
    require(network_pin is None or (digest(network_pin) and network_pin not in (pin, restart_pin, rollout_pin)),
            "expected a distinct approved S14 manifest SHA-256")
    ingress_pin = getattr(args, "ingress_manifest_sha256", None)
    require(ingress_pin is None or (digest(ingress_pin) and ingress_pin not in (pin, restart_pin, rollout_pin, network_pin)),
            "expected a distinct approved S4 manifest SHA-256")
    secret_pin = getattr(args, "secret_manifest_sha256", None)
    reduced_pin = getattr(args, "secret_scale_down_manifest_sha256", None)
    approved = (pin, restart_pin, rollout_pin, network_pin, ingress_pin)
    require((secret_pin, reduced_pin) == (None, None)
            or (digest(secret_pin) and digest(reduced_pin) and secret_pin != reduced_pin
                and secret_pin not in approved and reduced_pin not in approved),
            "expected distinct approved S5 deployment and scale-down manifest digests")
    nodes = topology(args)
    checksum = hashlib.sha256()
    size = 0
    with open_regular(args.artifact) as artifact:
        for chunk in iter(lambda: artifact.read(CHUNK), b""):
            checksum.update(chunk)
            size += len(chunk)
    measured = checksum.hexdigest()
    require(measured == args.artifact_sha256, "signed artifact SHA-256 mismatch")
    release = verified_release(args, measured, size)
    recording_pin = getattr(args, "recording_worker_sha256", None)
    require(recording_pin is None or (args.tier == "T3" and digest(recording_pin)
                                       and recording_pin != release["daemonSHA256"]),
            "the T3 recording worker digest must differ from the signed production daemon")
    workload = {"proofManifestSHA256": pin} if pin is not None else {}
    if restart_pin is not None:
        workload["restartManifestSHA256"] = restart_pin
    if rollout_pin is not None:
        workload["rolloutBaseManifestSHA256"] = rollout_pin
    if network_pin is not None:
        workload["networkManifestSHA256"] = network_pin
    if ingress_pin is not None:
        workload["ingressManifestSHA256"] = ingress_pin
    if secret_pin is not None:
        workload.update(secretManifestSHA256=secret_pin, secretScaleDownManifestSHA256=reduced_pin)
    return {"mode": TIER_MODES[args.tier], "tier": args.tier, "artifactSHA256": measured,
            **nodes, **workload, "verifiedRelease": release,
            **({"recordingWorkerDaemonSHA256": recording_pin} if recording_pin is not None else {})}


def command_output(arguments, *, timeout, label, exit_codes=(0,)):
    return command_result(arguments, timeout=timeout, label=label, exit_codes=exit_codes)[1]


# Never include raw CLI diagnostics in a recording. Messages may contain private paths or secret references.
DIAGNOSTIC_LIMIT = 8192
COMMAND_FAILURES = {
    "HW-STORAGE-003": "storage conflict",
    "HW-DAEMON-102": "daemon unavailable",
    "HW-DAEMON-103": "daemon conflict",
    "HW-DAEMON-106": "partial effect",
    "HW-SECRET-005": "secret denied",
}


def command_failure(label, status, diagnostic):
    summary = f"{label} did not pass (exit {status})"
    if not diagnostic or len(diagnostic) > DIAGNOSTIC_LIMIT:
        return summary
    try:
        error = decode(diagnostic)
    except (ValueError, RecursionError):
        return summary
    code = error.get("code")
    if (error.get("kind") == "error" and type(error.get("exitCode")) is int and error["exitCode"] == status
            and isinstance(code, str) and code in COMMAND_FAILURES):
        return f"{summary}: {code} ({COMMAND_FAILURES[code]})"
    return summary


def command_result(arguments, *, timeout, label, exit_codes, standard_error=False, stdin=subprocess.DEVNULL, output_limit=None):
    if output_limit is None:
        output_limit = TEXT_LIMIT
    deadline = time.monotonic() + timeout
    data = bytearray()
    diagnostic = bytearray()
    try:
        with subprocess.Popen(
            arguments, stdin=stdin, start_new_session=True,
            stdout=subprocess.DEVNULL if standard_error else subprocess.PIPE, stderr=subprocess.PIPE,
        ) as process:
            try:
                with selectors.DefaultSelector() as selector:
                    if not standard_error:
                        selector.register(process.stdout, selectors.EVENT_READ, data)
                    selector.register(process.stderr, selectors.EVENT_READ, data if standard_error else diagnostic)
                    while selector.get_map():
                        remaining = deadline - time.monotonic()
                        ready = selector.select(remaining) if remaining > 0 else []
                        if not ready:
                            raise subprocess.TimeoutExpired(arguments, timeout)
                        for key, _ in ready:
                            size = min(CHUNK, output_limit + 1 - len(data)) if key.data is data else CHUNK
                            chunk = os.read(key.fd, size)
                            if not chunk:
                                selector.unregister(key.fd)
                            elif key.data is data:
                                data.extend(chunk)
                                require(len(data) <= output_limit, f"{label} output has an invalid size")
                            else:
                                # Drain even after the limit so a noisy child cannot block stdout.
                                diagnostic.extend(chunk[:DIAGNOSTIC_LIMIT + 1 - len(diagnostic)])
                status = process.wait(timeout=max(0, deadline - time.monotonic()))
            except BaseException:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                raise
    except (OSError, subprocess.TimeoutExpired) as error:
        raise Rejected(f"could not run {label}") from error
    if status not in exit_codes or (status and not data):
        raise Rejected(command_failure(label, status, diagnostic))
    require(data, f"{label} output has an invalid size")
    return status, bytes(data)


def verified_release(args, artifact_sha256, artifact_size):
    require(re.fullmatch(r"[A-Z0-9]{10}", args.team_id), "expected a ten-character Developer ID team")
    require(re.fullmatch(r"[0-9a-f]{40}", args.source_commit), "expected the full lowercase source commit")
    report = decode(command_output(
        [args.dist_tool, "verify-release", "--release-dir", str(args.release_dir),
         "--team-id", args.team_id, "--format", "json"],
        timeout=600, label="hostwright-dist verify-release",
    ))
    require(report.get("schemaVersion") == 1 and report.get("kind") == "trustedReleaseVerification"
            and report.get("status") == "passed" and report.get("signerTeamIdentifier") == args.team_id,
            "release verification output does not match the required team")
    matches = []
    for kind in ("archive", "package"):
        descriptor = report.get(kind)
        require(isinstance(descriptor, dict), "release verification is missing an artifact descriptor")
        if descriptor.get("sha256") == artifact_sha256 and descriptor.get("sizeBytes") == artifact_size:
            matches.append(kind)
    require(len(matches) == 1, "artifact is absent from the verified release")
    commit, tag, version = report.get("sourceCommit"), report.get("releaseTag"), report.get("packageVersion")
    require(isinstance(commit, str) and re.fullmatch(r"[0-9a-f]{40}", commit)
            and isinstance(version, str) and len(version) <= 128
            and re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?", version)
            and tag == f"v{version}", "verified release identity is invalid")
    require(commit == args.source_commit, "verified release source commit differs from --source-commit")
    cli_sha256 = report.get("controlCLISHA256")
    require(digest(cli_sha256), "verified release is missing its signed control CLI digest")
    daemon_sha256 = report.get("daemonSHA256")
    require(digest(daemon_sha256), "verified release is missing its signed daemon digest")
    network_helper_sha256 = report.get("networkHelperSHA256")
    require(digest(network_helper_sha256), "verified release is missing its signed network helper digest")
    release = {"artifactKind": matches[0], "sourceCommit": commit, "releaseTag": tag, "packageVersion": version,
               "signerTeamIdentifier": args.team_id, "controlCLISHA256": cli_sha256, "daemonSHA256": daemon_sha256,
               "networkHelperSHA256": network_helper_sha256}
    if matches[0] == "package":
        receipt_version = report.get("packageReceiptVersion")
        require(isinstance(receipt_version, str) and re.fullmatch(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2,}", receipt_version),
                "verified package receipt version is missing or invalid")
        release["packageReceiptVersion"] = receipt_version
    return release


def verified_control_cli(executable, config):
    expected = config.get("verifiedRelease", {}).get("controlCLISHA256")
    require(digest(expected), "verified release is missing its signed control CLI digest")
    found = shutil.which(executable)
    require(found is not None, "could not resolve the control CLI")
    path = Path(found).resolve(strict=True)
    checksum = hashlib.sha256()
    with open_regular(path) as source:
        for chunk in iter(lambda: source.read(CHUNK), b""):
            checksum.update(chunk)
    require(checksum.hexdigest() == expected, "control CLI bytes differ from the verified release")
    return str(path)


def capture_control_observation(executable, config, observe):
    hostwright = verified_control_cli(executable, config)
    report = observe(hostwright)
    verified_control_cli(hostwright, config)
    return report


def readiness_binding(config):
    release = config["verifiedRelease"]
    return {
        "schemaVersion": 1,
        "kind": "hostwright-cluster-readiness-observation",
        "tier": config["tier"],
        "artifactSHA256": config["artifactSHA256"],
        "sourceCommit": release["sourceCommit"],
        "productVersion": release["packageVersion"],
    }


def installation_binding(config):
    return {**readiness_binding(config), "kind": "hostwright-cluster-clean-installations",
            "artifactKind": config["verifiedRelease"]["artifactKind"],
            "controlCLISHA256": config["verifiedRelease"]["controlCLISHA256"],
            "daemonSHA256": config["verifiedRelease"]["daemonSHA256"],
            "networkHelperSHA256": config["verifiedRelease"]["networkHelperSHA256"],
            **({"packageReceiptVersion": config["verifiedRelease"]["packageReceiptVersion"]}
               if config["verifiedRelease"]["artifactKind"] == "package" else {})}


def validate_installations(report, config):
    binding = installation_binding(config)
    require(isinstance(report, dict) and report.keys() == binding.keys() | {"nodes"}
            and all(report[key] == value for key, value in binding.items()),
            "S1 clean installations are not bound to the verified release and tier")
    expected = {config["controlNodeUUID"], *config["workerNodeUUIDs"]}
    nodes = report["nodes"]
    require(isinstance(nodes, list) and len(nodes) == len(expected), "S1 needs installation evidence for each node")
    identities = set()
    for row in nodes:
        require(isinstance(row, dict) and row.keys() == {"nodeUUID", "installationIdentitySHA256", "beforeSHA256",
                                                        "afterSHA256", "installedAtMilliseconds"}
                and isinstance(row["nodeUUID"], str) and row["nodeUUID"] in expected,
                "S1 installation evidence repeats a node or names a foreign node")
        expected.remove(row["nodeUUID"])
        identity = row["installationIdentitySHA256"]
        require(digest(identity) and identity not in identities and digest(row["beforeSHA256"])
                and digest(row["afterSHA256"]) and row["beforeSHA256"] != row["afterSHA256"],
                "S1 installation evidence needs distinct installation identities and valid snapshots")
        installed = row["installedAtMilliseconds"]
        require(type(installed) is int and 0 < installed < 2**64 and installed % INSTALLATION_TIMESTAMP_RESOLUTION_MS == 0,
                "S1 needs the persisted first-generation installation timestamp")
        identities.add(identity)
    return sorted(identities)


def utc_timestamp_milliseconds(value, label):
    require(isinstance(value, str) and re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z", value),
            f"{label} needs its UTC timestamp")
    try:
        date = datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except ValueError as error:
        raise Rejected(f"{label} has an invalid UTC timestamp") from error
    return int(date.timestamp()) * 1_000


def observe_s1_installations(capture, config):
    binding = installation_binding(config)
    artifact = f"hostwright-{binding['productVersion']}-macos-arm64-{binding['sourceCommit'][:12]}"
    rows = []
    for node in sorted((config["controlNodeUUID"], *config["workerNodeUUIDs"])):
        snapshots = []
        for phase in ("before", "after"):
            with open_regular(capture / f"{node}.{phase}.json") as source:
                proof, data = inspect_stream(source, TEXT_LIMIT, (), read=True)
            value = decode(data)
            require(type(value.get("schemaVersion")) is int and value["schemaVersion"] == 1
                    and value.get("kind") == "distributionLifecycleInspection" and value.get("pendingOperation") is None,
                    "S1 requires distribution status snapshots with no pending operation")
            snapshots.append((value, proof["sha256"]))
        (before, before_digest), (after, after_digest) = snapshots
        require(before.get("readiness") == "not-installed" and before.get("status") is None,
                "S1 pre-install status must report no installation")
        status = after.get("status")
        require(after.get("readiness") == "ready" and isinstance(status, dict)
                and status.get("schemaVersion") == 1 and status.get("kind") == "distributionInstallationStatus"
                and type(status.get("generation")) is int and status["generation"] == 1
                and status.get("rollbackOperationID") is None
                and (status.get("pendingReceiptCleanup") is None or status["pendingReceiptCleanup"] is False),
                "S1 post-install status must report a ready first generation")
        require(after.get("payloadVerified") is True, "S1 post-install status needs verified payload bytes")
        manifest = status.get("installedManifest")
        require(isinstance(manifest, dict) and manifest.get("artifactID") == artifact
                and manifest.get("sourceCommit") == binding["sourceCommit"] and manifest.get("packageVersion") == binding["productVersion"],
                "S1 installed manifest differs from the verified candidate")
        files = manifest.get("files")
        require(isinstance(files, list), "S1 installed manifest is missing its payload files")
        for executable, key in (("bin/hostwright", "controlCLISHA256"), ("bin/hostwrightd", "daemonSHA256"),
                                ("bin/hostwright-network-helper", "networkHelperSHA256")):
            expected = binding[key]
            matches = [record for record in files if isinstance(record, dict) and record.get("path") == executable]
            require(len(matches) == 1 and matches[0].get("sha256") == expected,
                    f"S1 installed {executable} differs from the signed release")
        if binding["artifactKind"] == "package":
            require(status.get("installationSource") == "package" and status.get("packageIdentifier") == "dev.hostwright.cli"
                    and status.get("packageVersion") == binding["packageReceiptVersion"]
                    and status.get("mostRecentPackageReceiptVersion") == binding["packageReceiptVersion"],
                    "S1 package receipt differs from the verified candidate")
        else:
            require(status.get("installationSource") is None, "S1 archive evidence reports a package-owned installation")
        identity = node_id(status.get("installationID"))
        rows.append({"nodeUUID": node, "installationIdentitySHA256": hashlib.sha256(identity.encode()).hexdigest(),
                     "beforeSHA256": before_digest, "afterSHA256": after_digest,
                     "installedAtMilliseconds": utc_timestamp_milliseconds(status.get("updatedAt"), "S1 installation status")})
    report = {**binding, "nodes": rows}
    validate_installations(report, config)
    return report


def validate_readiness(report, config):
    binding = readiness_binding(config)
    require(report.keys() == binding.keys() | {"nodes"}
            and all(report[key] == value for key, value in binding.items()),
            "S1 readiness observation is not bound to this release and tier")
    expected = {config["controlNodeUUID"]: "control",
                **dict.fromkeys(config["workerNodeUUIDs"], "worker")}
    nodes = report["nodes"]
    require(isinstance(nodes, list) and len(nodes) == len(expected), "S1 node count differs from the topology")
    observed = set()
    for node in nodes:
        require(isinstance(node, dict) and node.keys() == {"nodeUUID", "role", "condition", "productVersion"},
                "S1 node observation has invalid fields")
        uuid = node_id(node["nodeUUID"])
        require(uuid not in observed and uuid in expected and node["role"] == expected[uuid],
                "S1 node identities or roles differ from the topology")
        require(node["condition"] == "Ready", f"S1 node {uuid} is not Ready")
        require(node["productVersion"] == binding["productVersion"], f"S1 node {uuid} reports a different release")
        observed.add(uuid)


def readiness_report(roster, cli_version, config):
    binding = readiness_binding(config)
    require(cli_version == binding["productVersion"], "S1 control CLI differs from the verified release")
    require(isinstance(roster, dict) and roster.get("kind") == "node.list"
            and roster.get("nextName") is None and isinstance(roster.get("nodes"), list),
            "S1 requires a complete cluster roster")
    nodes = []
    for node in roster["nodes"]:
        require(isinstance(node, dict) and isinstance(node.get("nodeUUID"), str)
                and isinstance(node.get("productVersion"), str), "S1 node status has invalid fields")
        uuid = node_id(node["nodeUUID"].lower())
        require(node.get("requiresReauthorization") is False and node.get("revokedAtMilliseconds") is None,
                f"S1 node {uuid} is not authorized")
        require(node.get("capacityStatus") == "current", f"S1 node {uuid} does not have current capacity")
        nodes.append({
            "nodeUUID": uuid, "role": node.get("role"), "condition": node.get("condition"),
            "productVersion": node["productVersion"],
        })
    report = {**binding, "nodes": sorted(nodes, key=lambda node: node["nodeUUID"])}
    validate_readiness(report, config)
    return report


def observe_s1(hostwright, config):
    version = command_output([hostwright, "--version"], timeout=15, label="hostwright --version")
    return readiness_report(read_roster(hostwright), version.decode().strip(), config)


def read_roster(hostwright):
    return decode(command_output(
        [hostwright, "status", "--cluster", "--json"], timeout=30, label="hostwright status --cluster",
    ))


def placement_dry_run(preview, config, command="up"):
    label = "S2 dry run" if command == "up" else "Teardown dry run"
    required = {"operationUUID", "clusterPlanSHA256", "placement", "nodePlans"}
    control_fields = ({"nodeUUID", "status", "nodeOutcomes", "retryCommand", "projectUUID", "replannedFrom"}
                      if command == "up" else set())
    require(isinstance(preview, dict) and required <= preview.keys() <= required | control_fields,
            f"{label} did not return a cluster {command} preview")
    plan_digest = preview["clusterPlanSHA256"]
    require(digest(plan_digest), f"{label} did not return a plan digest")
    placement = preview["placement"]
    fields = {"projectUUID", "replicas"}
    require(isinstance(placement, dict) and fields <= placement.keys() <= fields | {"nodeMetadata"},
            f"{label} did not return a placement map")
    operation_id, project_id = preview["operationUUID"], placement["projectUUID"]
    require(preview.get("projectUUID", project_id) == project_id, f"{label} reports conflicting project UUIDs")
    require(isinstance(operation_id, str) and isinstance(project_id, str), f"{label} lacks the operation and project UUIDs")
    replicas = placement["replicas"]
    require(isinstance(replicas, list) and 1 <= len(replicas) <= 10_000, f"{label} returned an invalid replica count")
    nodes = {config["controlNodeUUID"], *config["workerNodeUUIDs"]}
    placements = {}
    for replica in replicas:
        require(isinstance(replica, dict) and set(replica) == {"serviceName", "replicaIndex", "epoch", "nodeUUID"},
                f"{label} returned a malformed placement")
        service, index, epoch, node = (replica[key] for key in ("serviceName", "replicaIndex", "epoch", "nodeUUID"))
        require(isinstance(service, str) and re.fullmatch(r"[a-z0-9][a-z0-9-]{0,62}", service)
                and type(index) is int and 0 <= index < 10_000 and type(epoch) is int and 0 < epoch < 2**63
                and isinstance(node, str) and node.lower() in nodes, f"{label} returned an invalid replica placement")
        require((service, index) not in placements, f"{label} contains a duplicate replica placement")
        placements[service, index] = {"service": service, "replicaIndex": index, "nodeUUID": node.lower(), "epoch": epoch}

    node_plans = scoped_node_plans(preview["nodePlans"], nodes, label)
    require(set(node_plans) == {replica["nodeUUID"] for replica in placements.values()},
            f"{label} node plans do not match the replica placements")
    if "nodeMetadata" in placement:
        metadata = placement["nodeMetadata"]
        require(isinstance(metadata, list) and len(metadata) == len(node_plans), f"{label} has invalid placement metadata")
        metadata_nodes = set()
        for record in metadata:
            require(isinstance(record, dict) and record.keys() == {"nodeUUID", "labels", "taints"}
                    and isinstance(record["labels"], dict) and isinstance(record["taints"], list),
                    f"{label} has invalid placement metadata")
            metadata_nodes.add(reported_uuid(record["nodeUUID"]))
        require(metadata_nodes == set(node_plans), f"{label} placement metadata names different nodes")
    if "replannedFrom" in preview:
        refusal = preview["replannedFrom"]
        require(isinstance(refusal, dict) and set(refusal) == {"nodeUUID", "reason"},
                f"{label} includes an invalid worker refusal")
        refused = reported_uuid(refusal["nodeUUID"])
        require(refused in config["workerNodeUUIDs"] and refused not in node_plans
                and refusal["reason"] in ("insufficient-capacity", "provider-unavailable", "image-unavailable"),
                f"{label} includes an invalid worker refusal")
    return {**readiness_binding(config), "kind": "hostwright-cluster-placement-dry-run",
            "operationUUID": node_id(operation_id.lower()), "projectUUID": node_id(project_id.lower()),
            "clusterPlanSHA256": plan_digest, "nodePlans": [node_plans[node] for node in sorted(node_plans)],
            "replicas": [placements[key] for key in sorted(placements)]}


def scoped_node_plans(plans, nodes, label):
    require(isinstance(plans, list) and 1 <= len(plans) <= len(nodes),
            f"{label} returned an invalid node plan count")
    node_plans = {}
    for plan in plans:
        require(isinstance(plan, dict) and set(plan) == {"nodeUUID", "assignmentGeneration", "nodePlanSHA256"},
                f"{label} returned a malformed node plan")
        node, generation, node_digest = (plan[key] for key in ("nodeUUID", "assignmentGeneration", "nodePlanSHA256"))
        require(isinstance(node, str) and node.lower() in nodes and type(generation) is int
                and 0 < generation < 2**63 and digest(node_digest), f"{label} returned an invalid node plan")
        node = node.lower()
        require(node not in node_plans, f"{label} contains a duplicate node plan")
        node_plans[node] = {"nodeUUID": node, "assignmentGeneration": generation, "nodePlanSHA256": node_digest}
    return node_plans


def observe_placement(hostwright, manifest, config):
    pin = manifest_digest(manifest, "S2", config.get("proofManifestSHA256"))
    preview = decode(command_output(
        [hostwright, "up", str(manifest.resolve()), "--cluster", "--dry-run", "--json", "--manifest-sha256", pin],
        timeout=90, label="hostwright up --dry-run",
    ))
    manifest_digest(manifest, "S2", pin)
    return placement_dry_run(preview, config)


def workload_receipt(reply, project, config, action):
    required = {"operationUUID", "projectUUID", "clusterPlanSHA256", "nodes"}
    allowed = required | {"retryArguments"}
    if action == "deploy":
        allowed |= {"nodeUUID", "status", "nodeOutcomes", "retryCommand"}
    require(isinstance(reply, dict) and required <= reply.keys() <= allowed, f"{action} did not return cluster outcomes")
    require(isinstance(reply["projectUUID"], str) and node_id(reply["projectUUID"].lower()) == project
            and isinstance(reply["operationUUID"], str) and digest(reply["clusterPlanSHA256"]),
            f"{action} outcome differs from the expected project or lacks its plan")
    nodes = {config["controlNodeUUID"], *config["workerNodeUUIDs"]}
    require(isinstance(reply["nodes"], list) and 1 <= len(reply["nodes"]) <= len(nodes),
            f"{action} returned an invalid node count")
    outcomes = {}
    for entry in reply["nodes"]:
        require(isinstance(entry, dict) and set(entry) == {"nodeUUID", "outcome"}
                and isinstance(entry["nodeUUID"], str) and isinstance(entry["outcome"], dict),
                f"{action} returned a malformed node outcome")
        node = node_id(entry["nodeUUID"].lower())
        status = entry["outcome"].get("status")
        require(node in nodes and node not in outcomes
                and status in ("pending", "executed", "refused", "failed", "unreachable", "held"),
                f"{action} returned an unexpected node or status")
        outcomes[node] = status
    return {
        "projectUUID": project, "operationUUID": node_id(reply["operationUUID"].lower()),
        "clusterPlanSHA256": reply["clusterPlanSHA256"],
        "nodes": [{"nodeUUID": node, "status": status} for node, status in sorted(outcomes.items())],
        "disposition": "completed" if all(status == "executed" for status in outcomes.values()) else "incomplete",
    }


def workload_manifest_pin(config, restart=False, rollout=False, network=False, ingress=False, secret=False):
    require(sum((restart, rollout, network, ingress, secret)) <= 1, "select exactly one separate scenario workload")
    if restart:
        expected = config.get("restartManifestSHA256")
        require(digest(expected) and expected != config.get("proofManifestSHA256"),
                "S11 requires a distinct approved restart manifest")
        return expected
    if rollout:
        expected = config.get("rolloutBaseManifestSHA256")
        require(digest(expected) and expected not in (config.get("proofManifestSHA256"), config.get("restartManifestSHA256")),
                "S8 requires a distinct approved deployment manifest")
        return expected
    if network:
        expected = config.get("networkManifestSHA256")
        require(digest(expected) and expected not in (config.get("proofManifestSHA256"), config.get("restartManifestSHA256"),
                                                       config.get("rolloutBaseManifestSHA256")),
                "S14 requires a distinct approved probe manifest")
        return expected
    if ingress:
        expected = config.get("ingressManifestSHA256")
        require(digest(expected) and expected not in (config.get("proofManifestSHA256"), config.get("restartManifestSHA256"),
                                                       config.get("rolloutBaseManifestSHA256"), config.get("networkManifestSHA256")),
                "S4 requires a distinct approved ingress manifest")
        return expected
    if secret:
        expected = config.get("secretScaleDownManifestSHA256")
        require(digest(expected) and digest(config.get("secretManifestSHA256"))
                and expected != config["secretManifestSHA256"], "S5 cleanup requires its approved reduced manifest")
        return expected
    return config.get("proofManifestSHA256")


def workload_operation(hostwright, manifest, config, project, confirmation, operation, action, *,
                       restart=False, rollout=False, network=False, ingress=False, secret=False, capture=None):
    verb, kind = {"deploy": ("up", "deployment"), "teardown": ("down", "teardown")}[action]
    expected_pin = workload_manifest_pin(config, restart, rollout, network, ingress, secret)
    if project is None:
        require(action == "deploy" and confirmation is None and digest(expected_pin),
                "project discovery requires a deployment preview and an approved manifest digest")
    else:
        project = node_id(project)
    pin = manifest_digest(manifest, action, expected_pin)
    deployment = None
    require(not ingress or action != "teardown" or capture is not None,
            "S4 teardown requires the saved ingress deployment receipts")
    require(not secret or (action == "teardown" and capture is not None),
            "S5 teardown requires the saved scale-down receipts")
    if capture is not None:
        require(action == "teardown" and digest(expected_pin), "proof teardown requires its approved manifest digest")
        deployment, _ = captured_workload_for_cleanup(capture, config, restart=restart, rollout=rollout, network=network,
                                                      ingress=ingress, secret=secret)
        require(project == deployment["projectUUID"], "teardown project differs from the captured proof deployment")
    if confirmation is not None:
        require(digest(confirmation), f"{action} requires an exact plan SHA-256")
        operation = node_id(operation)
    version = command_output([hostwright, "--version"], timeout=15, label="hostwright --version")
    require(version.decode().strip() == config["verifiedRelease"]["packageVersion"],
            f"{action} control CLI differs from the verified release")
    command = [hostwright, verb, str(manifest.resolve()), "--timeout", "30", "--parallelism", "1", "--json", "--cluster",
               "--manifest-sha256", pin]
    if action == "deploy" and ((restart and config["tier"] == "T4") or (rollout and config["tier"] in ("T3", "T4"))):
        command += ["--runtime-provider", "containerization"]
    accepted_exits = (0, 1, 72) if action == "deploy" else (0, 72)
    verified_control_cli(hostwright, config)
    manifest_digest(manifest, action, pin)
    preview_exit, preview_body = command_result(
        command + ["--dry-run"], timeout=120, label=f"hostwright {verb} --dry-run", exit_codes=accepted_exits
    )
    manifest_digest(manifest, action, pin)
    preview = decode(preview_body)
    if isinstance(preview, dict) and "placement" in preview:
        plan = placement_dry_run(preview, config, command=verb)
        require(project is None or plan["projectUUID"] == project, f"{action} preview differs from the expected project")
        if rollout and action == "deploy":
            require_s8_placement(plan)
        if network and action == "deploy":
            require_s14_placement(plan, config)
        if ingress and action == "deploy":
            require_s4_placement(plan, config)
        observed = {key: plan[key] for key in ("operationUUID", "projectUUID", "clusterPlanSHA256")}
        observed.update(disposition="preview", nodePlans=plan["nodePlans"])
        if action == "deploy":
            observed["replicas"] = plan["replicas"]
            if not (restart or rollout or network or ingress) and confirmation is None and {(row["service"], row["replicaIndex"]) for row in plan["replicas"]} == S2_REPLICAS:
                observed["explanations"] = capture_s2_explanations(hostwright, manifest, plan)
                manifest_digest(manifest, action, pin)
        expected_workers = {entry["nodeUUID"] for entry in plan["nodePlans"]}
    else:
        require(project is not None, "deployment project discovery requires a fresh placement preview")
        observed = workload_receipt(preview, project, config, action)
        expected_workers = {entry["nodeUUID"] for entry in observed["nodes"]}
    if deployment is not None:
        require(observed["operationUUID"] not in (deployment["operationUUID"], deployment.get("originalOperationUUID"))
                and expected_workers == {row["nodeUUID"] for row in deployment["nodePlans"]},
                "Down preview differs from the original proof deployment's operation scope or nodes")
    preview_partial = 1 if action == "deploy" and "nodeOutcomes" in preview else 72
    require(preview_exit == (preview_partial if observed["disposition"] == "incomplete" else 0),
            f"{action} preview exit status disagrees with its outcomes")
    if confirmation is not None:
        require((operation, confirmation) == (observed["operationUUID"], observed["clusterPlanSHA256"]),
                f"{action} preview changed. Review the current operation and plan before confirming")
        verified_nodes = {entry["nodeUUID"] for entry in observed.get("nodes", ()) if entry["status"] == "executed"}
        verified_control_cli(hostwright, config)
        manifest_digest(manifest, action, pin)
        if network or ingress:
            started = time.time_ns() // 1_000_000
        confirmed_exit, confirmed_body = command_result(
            command + ["--confirm-plan", confirmation], timeout=CONFIRMATION_TIMEOUT_SECONDS,
            label=f"hostwright {verb} --confirm-plan", exit_codes=accepted_exits
        )
        if network or ingress:
            operation_window = {"startedAtMilliseconds": started, "finishedAtMilliseconds": time.time_ns() // 1_000_000}
        manifest_digest(manifest, action, pin)
        confirmed = decode(confirmed_body)
        observed = workload_receipt(confirmed, project, config, action)
        confirmed_partial = 1 if action == "deploy" and "nodeOutcomes" in confirmed else 72
        require(confirmed_exit == (confirmed_partial if observed["disposition"] == "incomplete" else 0),
                f"confirmed {action} exit status disagrees with its outcomes")
        require((operation, confirmation) == (observed["operationUUID"], observed["clusterPlanSHA256"])
                and {entry["nodeUUID"] for entry in observed["nodes"]} == expected_workers,
                f"confirmed {action} returned a different operation, plan, or node set")
        require(verified_nodes <= {entry["nodeUUID"] for entry in observed["nodes"] if entry["status"] == "executed"},
                f"confirmed {action} lost a verified node outcome")
    verified_control_cli(hostwright, config)
    return {"schemaVersion": 1, "kind": f"hostwright-cluster-{kind}", "receiptBinding": config, **observed,
            **({"manifestSHA256": pin} if restart or rollout or network or ingress or secret else {}),
            **({"operationWindow": operation_window} if (network or ingress) and confirmation is not None else {})}


def workload_operation_window(receipt, scenario="S14"):
    window = receipt.get("operationWindow")
    require(isinstance(window, dict) and window.keys() == {"startedAtMilliseconds", "finishedAtMilliseconds"},
            f"{scenario} confirmation requires an operation window")
    started, finished = window["startedAtMilliseconds"], window["finishedAtMilliseconds"]
    require(type(started) is int and type(finished) is int and 0 < started <= finished < 2**64,
            f"{scenario} confirmation has an invalid operation window")
    return started, finished


def proof_down_nodes(down, deployment, config, manifest_sha256=None):
    keys = {"schemaVersion", "kind", "receiptBinding", "projectUUID", "operationUUID", "clusterPlanSHA256", "disposition", "nodes"}
    if manifest_sha256 is not None:
        keys.add("manifestSHA256")
    network = manifest_sha256 is not None and manifest_sha256 == config.get("networkManifestSHA256")
    ingress = manifest_sha256 is not None and manifest_sha256 == config.get("ingressManifestSHA256")
    if network or ingress:
        keys.add("operationWindow")
    require(isinstance(down, dict) and down.keys() == keys and down.get("manifestSHA256") == manifest_sha256
            and down["schemaVersion"] == 1 and down["kind"] == "hostwright-cluster-teardown"
            and down["receiptBinding"] == config and down["disposition"] == "completed"
            and down["projectUUID"] == deployment["projectUUID"]
            and node_id(down["operationUUID"]) not in (deployment["operationUUID"], deployment.get("originalOperationUUID"))
            and digest(down["clusterPlanSHA256"]),
            "removal requires a verified Down receipt for the proof deployment")
    if network or ingress:
        workload_operation_window(down, "S4" if ingress else "S14")
    roster = {config["controlNodeUUID"], *config["workerNodeUUIDs"]}
    require(isinstance(down["nodes"], list) and 1 <= len(down["nodes"]) <= len(roster), "invalid proof Down node count")
    stopped = set()
    for row in down["nodes"]:
        require(isinstance(row, dict) and row.keys() == {"nodeUUID", "status"} and row["status"] == "executed",
                "proof Down must be verified on every assigned node")
        node = node_id(row["nodeUUID"])
        require(node in roster and node not in stopped, "proof Down returned an unknown or duplicate node")
        stopped.add(node)
    require(stopped == {entry["nodeUUID"] for entry in deployment["nodePlans"]},
            "verified Down nodes differ from the original proof deployment")
    return stopped


def normalize_removal(report, down, stopped):
    required = {"projectUUID", "operationUUID", "clusterPlanSHA256", "downOperationUUID", "downPlanSHA256", "nodePlans", "completedNodes"}
    require(isinstance(report, dict) and required <= report.keys() <= required | {"retryArguments"}
            and reported_uuid(report["projectUUID"]) == down["projectUUID"]
            and reported_uuid(report["downOperationUUID"]) == down["operationUUID"]
            and report["downPlanSHA256"] == down["clusterPlanSHA256"] and digest(report["clusterPlanSHA256"]),
            "removal reply does not match the verified Down operation and plan")
    operation = reported_uuid(report["operationUUID"])
    require(operation is not None and operation != down["operationUUID"], "expected a distinct removal operation")
    plans = scoped_node_plans(report["nodePlans"], stopped, "proof removal")
    require(set(plans) == stopped and isinstance(report["completedNodes"], list),
            "removal nodes differ from verified Down nodes")
    completed = [reported_uuid(value) for value in report["completedNodes"]]
    require(len(completed) == len(set(completed)) and set(completed) <= stopped,
            "unknown or duplicate node in completed removal")
    return {**{key: report[key] for key in ("clusterPlanSHA256", "downPlanSHA256")},
            "projectUUID": down["projectUUID"], "operationUUID": operation, "downOperationUUID": down["operationUUID"],
            "nodePlans": [plans[node] for node in sorted(plans)], "completedNodes": sorted(completed)}


def captured_workload_for_cleanup(capture, config, *, restart=False, rollout=False, network=False, ingress=False, secret=False):
    scenario = "S11" if restart else "S8" if rollout else "S14" if network else "S4" if ingress else "S5" if secret else "S2"
    cleanup_capture = capture if rollout else capture / scenario
    if restart:
        deployment = parse_deployment_preview(read_s11_receipt(capture, S11_PREVIEW), config, scenario)
        try:
            latest = read_s11_receipt(capture, S11_RECOVERED)
        except FileNotFoundError:
            latest = read_s11_receipt(capture, S11_INTERRUPTED)
        require_deployment_outcomes(latest, deployment, config, scenario)
    elif rollout:
        deployment = parse_deployment_preview(decode(read_s8_capture(capture, "deployment-preview.json")), config, scenario)
        completed = decode(read_s8_capture(capture, "deployment-completed.json"))
        require_deployment_outcomes(completed, deployment, config, scenario)
        require_s8_placement(deployment)
    elif network:
        deployment = s14_deployment(
            read_proof_receipt(cleanup_capture / S14_PREVIEW), read_proof_receipt(cleanup_capture / S14_DEPLOYMENT),
            config, for_cleanup=True,
        )
    elif ingress:
        deployment = s4_deployment(
            read_proof_receipt(cleanup_capture / S4_PREVIEW), read_proof_receipt(cleanup_capture / S4_DEPLOYMENT),
            config, for_cleanup=True,
        )
    elif secret:
        require(cleanup_capture.is_dir() and not cleanup_capture.is_symlink(), "S5 needs a real cleanup capture directory")
        receipts = (S5_GRANT, S5_BEFORE, S5_AFTER, S5_SCALE_DOWN)
        documents = {name: read_proof_receipt(cleanup_capture / name) for name in receipts}
        deployment, _, _ = confirmed_secret_scale_down(documents, config)
    else:
        deployment = captured_s2_plan(capture, config, for_cleanup=True)
    return deployment, cleanup_capture


def remove_proof_workload(hostwright, manifest, capture, config, project, confirmation, operation, *, restart=False, rollout=False, network=False, ingress=False, secret=False):
    expected = workload_manifest_pin(config, restart, rollout, network, ingress, secret)
    pin = manifest_digest(manifest, "proof removal", expected)
    separate_pin = expected if restart or rollout or network or ingress or secret else None
    deployment, cleanup_capture = captured_workload_for_cleanup(capture, config, restart=restart, rollout=rollout,
                                                                network=network, ingress=ingress, secret=secret)
    require(node_id(project) == deployment["projectUUID"], "removal project differs from the captured proof deployment")
    down = read_proof_receipt(cleanup_capture / S2_TEARDOWN)
    stopped = proof_down_nodes(down, deployment, config, separate_pin)
    if confirmation is not None:
        require(digest(confirmation), "removal requires an exact plan SHA-256")
        operation = node_id(operation)
    version = command_output([hostwright, "--version"], timeout=15, label="hostwright --version")
    require(version.decode().strip() == config["verifiedRelease"]["packageVersion"],
            "removal control CLI differs from the verified release")
    command = [hostwright, "rm", str(manifest.resolve()), "--timeout", "30", "--parallelism", "1", "--json", "--cluster",
               "--manifest-sha256", pin]
    verified_control_cli(hostwright, config)
    manifest_digest(manifest, "proof removal", pin)
    preview = normalize_removal(decode(command_output(
        command + ["--dry-run"], timeout=120, label="hostwright rm --dry-run"
    )), down, stopped)
    manifest_digest(manifest, "proof removal", pin)
    require(preview["operationUUID"] not in (deployment["operationUUID"], deployment.get("originalOperationUUID")),
            "removal requires an operation distinct from Up")
    disposition = "preview"
    result = preview
    if confirmation is not None:
        require((operation, confirmation) == (preview["operationUUID"], preview["clusterPlanSHA256"]),
                "removal preview changed. Review the current operation and plan before confirming")
        verified_control_cli(hostwright, config)
        manifest_digest(manifest, "proof removal", pin)
        status, body = command_result(command + ["--confirm-plan", confirmation], timeout=CONFIRMATION_TIMEOUT_SECONDS,
                                      label="hostwright rm --confirm-plan", exit_codes=(0, 72))
        manifest_digest(manifest, "proof removal", pin)
        result = normalize_removal(decode(body), down, stopped)
        completed = set(result["completedNodes"])
        require(all(result[key] == value for key, value in preview.items() if key != "completedNodes")
                and set(preview["completedNodes"]) <= completed, "confirmed removal changed its plan or lost a verified node")
        disposition = "completed" if completed == stopped else "incomplete"
        require(status == (0 if disposition == "completed" else 72), "removal exit status disagrees with verified nodes")
    verified_control_cli(hostwright, config)
    return {"schemaVersion": 1, "kind": "hostwright-cluster-removal", "receiptBinding": config,
            "disposition": disposition, **result, **({"manifestSHA256": separate_pin} if separate_pin is not None else {})}


def validate_proof_removal(removal, down, deployment, config, manifest_sha256=None):
    stopped = proof_down_nodes(down, deployment, config, manifest_sha256)
    common = {"schemaVersion": 1, "kind": "hostwright-cluster-removal", "receiptBinding": config, "disposition": "completed"}
    if manifest_sha256 is not None:
        common["manifestSHA256"] = manifest_sha256
    require(isinstance(removal, dict) and all(removal.get(key) == value for key, value in common.items()),
            "proof removal must record completion on the declared release")
    result = normalize_removal({key: value for key, value in removal.items() if key not in common}, down, stopped)
    require(result["operationUUID"] not in (deployment["operationUUID"], deployment.get("originalOperationUUID")),
            "removal requires an operation distinct from Up")
    require(set(result["completedNodes"]) == stopped and removal == {**common, **result},
            "proof removal has missing nodes or noncanonical evidence")


def validate_separate_workload_cleanup(documents, deployment, config, scenario, manifest_sha256):
    if config["mode"] == "live" or WORKLOAD_CLEANUP_RECEIPTS & documents.keys():
        require(WORKLOAD_CLEANUP_RECEIPTS <= documents.keys(), f"{scenario} proof requires completed Down and removal receipts")
        require(digest(manifest_sha256), f"{scenario} cleanup needs its separately approved workload manifest")
        validate_proof_removal(documents[S2_REMOVAL], documents[S2_TEARDOWN], deployment, config, manifest_sha256)


def workload_cleanup_identity(deployment, down, removal):
    return {
        "projectUUID": deployment["projectUUID"], "deploymentOperationUUID": deployment["operationUUID"],
        "downOperationUUID": down["operationUUID"], "removalOperationUUID": removal["operationUUID"],
    }


def require_distinct_cleanup_identities(workloads):
    projects = set()
    operations = set()
    for scenario, workload in workloads:
        project = workload["projectUUID"]
        operation_ids = {workload[key] for key in ("deploymentOperationUUID", "downOperationUUID", "removalOperationUUID")}
        require(project not in projects and len(operation_ids) == 3 and operations.isdisjoint(operation_ids),
                f"{scenario} cleanup reuses a project or operation from another receipt")
        projects.add(project)
        operations.update(operation_ids)


def check_local_cleanup_inventory(workloads):
    """Only the local Apple container context is observable. Never return its raw configuration."""
    projects = {reported_uuid(item["projectUUID"]): scenario for scenario, item in workloads.items()}
    require(projects and None not in projects and len(projects) == len(workloads), "cleanup needs distinct project UUIDs")
    started = time.time_ns() // 1_000_000
    for kind, command in (("container", ["container", "list", "--all"]),
                          ("network", ["container", "network", "list"])):
        data = command_output([*command, "--format", "json"], timeout=15, label=f"Apple {kind} inventory")
        try:
            rows = json.loads(data, object_pairs_hook=unique_fields, parse_constant=reject_constant)
        except (ValueError, RecursionError) as error:
            raise Rejected(f"invalid Apple {kind} inventory") from error
        require(isinstance(rows, list), f"invalid Apple {kind} inventory")
        seen = set()
        for row in rows:
            identifier = row.get("id") if isinstance(row, dict) else None
            configuration = row.get("configuration") if isinstance(row, dict) else None
            labels = configuration.get("labels") if isinstance(configuration, dict) else None
            require(isinstance(identifier, str) and identifier and identifier not in seen and isinstance(labels, dict)
                    and configuration.get("id" if kind == "container" else "name") == identifier,
                    f"missing or ambiguous Apple {kind} identity")
            seen.add(identifier)
            if not any(key.startswith("dev.hostwright.") for key in labels):
                # An exact generated ID without labels blocks proof but never authorizes deletion.
                # Mirror RuntimeManagedResourceIdentity.isCurrentIdentifier and RuntimeNetworkIdentity.
                segment = r"[a-z0-9](?:[a-z0-9-]{0,5}[a-z0-9])?"
                pattern = (rf"hostwright-v2-{segment}-{segment}-[a-f0-9]{{32}}"
                           if kind == "container" else r"hw-[a-f0-9]{32}")
                require(not re.fullmatch(pattern, identifier), f"unattributed Hostwright {kind} in local inventory")
                continue
            try:
                project = reported_uuid(labels.get("dev.hostwright.project-uuid"))
            except ValueError as error:
                raise Rejected(f"invalid Hostwright {kind} project UUID") from error
            require(project, f"unattributed Hostwright {kind} in local inventory")
            if project in projects:
                raise Rejected(f"{projects[project]} still owns a local Apple {kind} after removal")
    return {"scope": "local-apple-container", "startedAtMilliseconds": started,
            "finishedAtMilliseconds": time.time_ns() // 1_000_000, "matchingContainers": 0, "matchingNetworks": 0}


def verify_cleanup(capture, rollout_capture, config, *, check_local_inventory=False):
    require(capture.is_dir() and not capture.is_symlink(), "cleanup capture must be a real directory")
    require(rollout_capture.is_dir() and not rollout_capture.is_symlink(), "S8 needs its real raw deployment directory")
    scopes = {
        "S2": {},
        "S4": {"ingress": True},
        "S8": {"rollout": True},
        "S11": {"restart": True},
        "S14": {"network": True},
    }
    if "secretScaleDownManifestSHA256" in config:
        scopes["S5"] = {"secret": True}
    workloads = {}
    for scenario, selector in scopes.items():
        directory = capture / scenario
        require(directory.is_dir() and not directory.is_symlink(), f"{scenario} needs a real cleanup capture directory")
        pin = workload_manifest_pin(config, **selector)
        require(digest(pin), f"{scenario} cleanup requires its approved workload manifest")
        try:
            deployment, _ = captured_workload_for_cleanup(rollout_capture if scenario == "S8" else capture, config, **selector)
            down = read_proof_receipt(directory / S2_TEARDOWN)
            removal = read_proof_receipt(directory / S2_REMOVAL)
        except FileNotFoundError as error:
            raise Rejected(f"{scenario} is missing a deployment, Down or removal receipt") from error
        validate_proof_removal(removal, down, deployment, config, pin if selector else None)
        workloads[scenario] = {**workload_cleanup_identity(deployment, down, removal), "manifestSHA256": pin,
                               "completedNodes": removal["completedNodes"]}
    require_distinct_cleanup_identities(workloads.items())
    report = {"schemaVersion": 1, "kind": "hostwright-cluster-cleanup-verification", "receiptBinding": config, "workloads": workloads}
    if check_local_inventory:
        report["localInventory"] = check_local_cleanup_inventory(workloads)
    return report


def open_regular(path, *, buffering=-1):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        require(stat.S_ISREG(os.fstat(fd).st_mode), "evidence inputs must be regular files")
        return os.fdopen(fd, "rb", buffering=buffering)
    except BaseException:
        os.close(fd)
        raise


def manifest_digest(path, label, expected=None):
    with open_regular(path) as source:
        data = source.read(1024 * 1024 + 1)
    require(0 < len(data) <= 1024 * 1024, f"{label} manifest must be a bounded regular file")
    measured = hashlib.sha256(data).hexdigest()
    require(expected is None or measured == expected, f"{label} manifest does not match the expected digest")
    return measured


def canary_values(prompt):
    if not prompt:
        return ()
    with warnings.catch_warnings():
        warnings.simplefilter("error", getpass.GetPassWarning)
        value = getpass.getpass("S5 disposable secret canary: ").encode()
    require(re.fullmatch(rb"[A-Za-z0-9_-]{16,1024}", value), "use a disposable canary of 16 through 1024 URL-safe characters")
    return (value, base64.b64encode(value), base64.urlsafe_b64encode(value).rstrip(b"="),
            value.decode("ascii").encode("utf-16-le"), value.decode("ascii").encode("utf-16-be"))


# In a base64-encoded diagnostic the token may start at any byte in a
# three-byte group. Search only complete groups inside its fixed prefix.
JOIN_ANCHORS = tuple(base64.b64encode(b"hwjoin1."[skip:skip + 6]) for skip in range(3))


def contains_encoded_join_token(data):
    for skip, anchor in enumerate(JOIN_ANCHORS):
        at = data.find(anchor)
        while at >= 0:
            # Decode just the prefix and 16 body characters, even for unpadded
            # URL-safe input. A marker alone can be a redacted help example.
            offset = (3 - skip) % 3
            start = at - (4 if offset else 0)
            length = ((offset + 24) * 8 + 5) // 6
            if start >= 0 and start + length <= len(data):
                try:
                    raw = base64.b64decode(data[start:start + length] + b"=" * (-length % 4),
                                           altchars=b"-_", validate=True)
                except binascii.Error:
                    pass
                else:
                    if TOKEN.match(raw, offset):
                        return True
            at = data.find(anchor, at + 1)
    return False


def inspect_stream(stream, limit, canaries, *, destination=None, read=False):
    length = 0
    sha = hashlib.sha256()
    suffix = b""
    captured = bytearray()
    # A JSON escape can occupy six bytes for each byte in a credential.
    overlap = 6 * max([128, *(len(secret) for secret in canaries)])
    while chunk := stream.read(CHUNK):
        length += len(chunk)
        require(length <= limit, "an evidence member is too large")
        sample = suffix + chunk
        unescaped = ASCII_ESCAPE.sub(lambda match: bytes([int(match[1] or match[2], 16)]), sample)
        for rendered in (sample,) if unescaped == sample else (sample, unescaped):
            require(not TOKEN.search(rendered) and not contains_encoded_join_token(rendered)
                    and not any(pattern.search(rendered) for pattern in UTF16_JOIN_TOKENS)
                    and not any(secret in rendered for secret in canaries), "credential found in evidence")
        suffix = sample[-overlap:]
        sha.update(chunk)
        if destination is not None:
            destination.write(chunk)
        if read:
            captured.extend(chunk)
    require(length > 0, "empty evidence member")
    return {"bytes": length, "sha256": sha.hexdigest()}, bytes(captured)


def scan_secret_surfaces(directory, raw_node, raw_project, config, canaries):
    node = node_id(raw_node)
    project = node_id(raw_project)
    require(node in {config["controlNodeUUID"], *config["workerNodeUUIDs"]}, "S5 scan must identify an enrolled node")
    require(canaries and directory.is_dir() and not directory.is_symlink(),
            "S5 needs a local snapshot directory and the disposable canary")
    started = time.time_ns() // 1_000_000
    selected = {**S5_SURFACES, **{key: name for key, name in S5_SIDECARS.items() if os.path.lexists(directory / name)}}
    scanned = {}
    seen = set()
    for surface, filename in selected.items():
        with open_regular(directory / filename) as stream:
            initial = os.fstat(stream.fileno())
            identity = initial.st_dev, initial.st_ino
            require(identity not in seen, "S5 surfaces must be distinct files")
            seen.add(identity)
            if surface == "state":
                require(stream.read(16) == b"SQLite format 3\x00", "S5 state input must be a SQLite snapshot")
                stream.seek(0)
            if surface in S5_SIDECARS and initial.st_size == 0:
                require(stream.read(1) == b"", "S5 snapshot changed during the scan")
                proof = {"bytes": 0, "sha256": hashlib.sha256(b"").hexdigest()}
            else:
                proof, _ = inspect_stream(stream, S5_SURFACE_LIMIT, canaries)
            final = os.fstat(stream.fileno())
            require(proof["bytes"] == initial.st_size == final.st_size
                    and initial.st_mtime_ns == final.st_mtime_ns and initial.st_ctime_ns == final.st_ctime_ns,
                    "S5 snapshot changed during the scan")
            scanned[surface] = proof
    return {"schemaVersion": 1, "kind": "hostwright-cluster-secret-surface-scan",
            "receiptBinding": config, "nodeUUID": node, "projectUUID": project, "surfaces": scanned,
            "captureWindow": {"startedAtMilliseconds": started, "finishedAtMilliseconds": time.time_ns() // 1_000_000}}


def validate_secret_surface_scans(receipt, documents, config):
    require({S5_CONTROL_SCAN, S5_WORKER_SCAN, S5_GRANT} <= documents.keys()
            and receipt["checks"]["redacted-surfaces"] == S5_CONTROL_SCAN,
            "S5 redaction requires both local surface scans and the exact project grant")
    grant = documents[S5_GRANT]
    require(isinstance(grant, dict) and grant.keys() == {"kind", "allowed", "nodeUUID", "projectUUID"}
            and grant["kind"] == "cluster.policy.secrets" and grant["allowed"] is True
            and reported_uuid(grant["nodeUUID"]) in config["workerNodeUUIDs"] and reported_uuid(grant["projectUUID"]),
            "S5 needs a project-scoped grant for an enrolled worker")
    project, worker = reported_uuid(grant["projectUUID"]), reported_uuid(grant["nodeUUID"])
    validate_secret_denial(receipt, documents.get(S5_DENIAL), config, project)
    scan_windows = {}
    for filename, expected_node in ((S5_CONTROL_SCAN, config["controlNodeUUID"]), (S5_WORKER_SCAN, worker)):
        report = documents[filename]
        require(isinstance(report, dict) and report.keys() == {
            "schemaVersion", "kind", "receiptBinding", "nodeUUID", "projectUUID", "surfaces", "captureWindow",
        }
                and report["schemaVersion"] == 1 and report["kind"] == "hostwright-cluster-secret-surface-scan"
                and report["receiptBinding"] == config, "S5 surface scan does not match the release and topology")
        require(report["nodeUUID"] == expected_node and expected_node in receipt["nodeEvidence"]
                and report["projectUUID"] == project,
                "S5 needs surface scans from the control and granted worker for the exact project")
        surfaces = report["surfaces"]
        require(isinstance(surfaces, dict) and S5_SURFACES.keys() <= surfaces.keys() <= (S5_SURFACES | S5_SIDECARS).keys(),
                "S5 surface scan must cover logs, events, state, and diagnostics")
        for surface, value in surfaces.items():
            require(isinstance(value, dict) and value.keys() == {"bytes", "sha256"} and digest(value["sha256"])
                    and type(value["bytes"]) is int and (0 if surface in S5_SIDECARS else 1) <= value["bytes"] <= S5_SURFACE_LIMIT,
                    "S5 malformed surface scan digest or length")

        window = report["captureWindow"]
        require(isinstance(window, dict) and window.keys() == {"startedAtMilliseconds", "finishedAtMilliseconds"},
                "S5 needs an exact surface scan window")
        started, finished = window["startedAtMilliseconds"], window["finishedAtMilliseconds"]
        require(type(started) is int and type(finished) is int and 0 < started <= finished < 2**63,
                "S5 has an invalid surface scan window")
        scan_windows[expected_node] = started, finished

    deployment, observed, revoked = validate_secret_scale_down(receipt, documents, config, worker)
    for node, (started, finished) in scan_windows.items():
        skew = 0 if node == worker else WORKER_CLOCK_TOLERANCE_MS
        require(observed + skew <= started and finished + skew <= revoked,
                "S5 surface scans must run while the bindings are active")
    return deployment


def validate_secret_denial(receipt, report, config, project):
    binding = {"schemaVersion": 1, "kind": "hostwright-cluster-secret-policy-refusal",
               "receiptBinding": config, "projectUUID": project, "diagnostic": S5_POLICY_REFUSAL}
    require(receipt["checks"]["deny-before-grant"] == S5_DENIAL
            and isinstance(report, dict) and report.keys() == binding.keys() | {"manifestSHA256"}
            and all(report[key] == value for key, value in binding.items())
            and type(report["schemaVersion"]) is int and type(report["diagnostic"]["exitCode"]) is int
            and digest(report["manifestSHA256"]) and report["manifestSHA256"] == config.get("secretManifestSHA256"),
            "S5 needs the pre-grant policy refusal for the exact project and approved manifest")


def observe_s5_denial(hostwright, manifest, approved_digest, config):
    require(digest(approved_digest), "S5 needs the approved secret-workload manifest SHA-256")
    manifest_digest(manifest, "S5", approved_digest)
    require(approved_digest == config.get("secretManifestSHA256"), "S5 refusal requires the approved deployment manifest")
    hostwright = verified_control_cli(hostwright, config)
    version = command_output([hostwright, "--version"], timeout=15, label="hostwright --version")
    require(version.decode().strip() == config["verifiedRelease"]["packageVersion"],
            "installed Hostwright version does not match the verified release")
    path = str(manifest.resolve())
    plan = decode(command_output([hostwright, "plan", path, "--output", "json"], timeout=45, label="S5 manifest plan"))
    name = plan.get("project") if isinstance(plan, dict) and plan.get("kind") == "plan" else None
    require(isinstance(name, str) and re.fullmatch(r"[a-z0-9][a-z0-9-]{0,62}", name),
            "S5 plan did not identify its project")
    # Match HostwrightResourceUUID.legacy for the cluster Up project ID.
    legacy = bytearray(hashlib.sha256(f"hostwright:resource:v1:project:project-{name}".encode()).digest()[:16])
    legacy[6] = (legacy[6] & 0x0f) | 0x80
    legacy[8] = (legacy[8] & 0x3f) | 0x80
    project = str(uuid.UUID(bytes=bytes(legacy)))
    manifest_digest(manifest, "S5", approved_digest)
    verified_control_cli(hostwright, config)
    preview = [hostwright, "up", path, "--cluster", "--dry-run", "--json", "--manifest-sha256", approved_digest]
    if config["tier"] == "T4":
        preview += ["--runtime-provider", "containerization"]
    _, raw = command_result(
        preview,
        timeout=90, label="S5 ungranted Up preview", exit_codes=(71,), standard_error=True,
    )
    diagnostic = decode(raw)
    require(diagnostic == S5_POLICY_REFUSAL and type(diagnostic["exitCode"]) is int,
            "S5 Up preview must return the pre-grant policy refusal")
    manifest_digest(manifest, "S5", approved_digest)
    verified_control_cli(hostwright, config)
    return {"schemaVersion": 1, "kind": "hostwright-cluster-secret-policy-refusal", "receiptBinding": config,
            "projectUUID": project, "manifestSHA256": approved_digest, "diagnostic": diagnostic}


def apple_instant(value, scenario="S4"):
    # Preserve nanoseconds for comparisons even when the native clock includes a fraction.
    match = re.fullmatch(r"([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:[.]([0-9]{1,9}))?Z",
                         value) if isinstance(value, str) else None
    require(match, f"{scenario} needs a UTC Apple container timestamp")
    return utc_timestamp_milliseconds(match[1] + "Z", f"{scenario} lifetime") * 1_000_000 + int((match[2] or "").ljust(9, "0"))


def rehearsal_control(config):
    if config.get("tier") == "T3" and config.get("mode") == "rehearsal":
        return config["controlNodeUUID"]
    return None


def replica_instance(sample, scenario, *, node=None, recording_control=None):
    # Apple CLI reports a managed name that survives restarts. Require the full
    # lifetime whenever a scenario explicitly allows this observation.
    if scenario in ("S10", "S11") and "appleInstance" in sample:
        require(recording_control and node == recording_control,
                f"{scenario} accepts Apple CLI lifetimes only on the T3 control node")
        return apple_instance(sample, scenario)
    if scenario != "S4" or "appleInstance" not in sample:
        return reported_uuid(sample.get("runtimeInstanceUUID"))
    return apple_instance(sample, scenario)


def apple_instance(sample, scenario):
    apple = sample["appleInstance"]
    require("runtimeInstanceUUID" not in sample and isinstance(apple, dict)
            and apple.keys() == {"identifier", "timestamps"}, f"{scenario} needs one unambiguous native identity")
    identifier, times = apple["identifier"], apple["timestamps"]
    segment = r"[a-z0-9](?:[a-z0-9-]{0,5}[a-z0-9])?"
    require(isinstance(identifier, str) and len(identifier) <= 63
            and re.fullmatch(rf"hostwright-v2-{segment}-{segment}-[a-f0-9]{{32}}", identifier)
            and isinstance(times, dict) and times.keys() == {"createdAt", "startedAt"},
            f"{scenario} needs a managed Apple container name and both lifetime timestamps")
    created, started = times["createdAt"], times["startedAt"]
    observed = sample.get("observedAtMilliseconds")
    require(type(observed) is int and 0 < apple_instant(created, scenario) <= apple_instant(started, scenario) < (observed + 1) * 1_000_000,
            f"{scenario} Apple container lifetime must precede observation")
    return identifier, created, started


def exact_running_status(page, project, nodes, scenario, *, recording_control=None):
    require(isinstance(page, dict) and page.get("kind") == "status.cluster.project"
            and reported_uuid(page.get("projectUUID")) == project and reported_uuid(page.get("operationUUID"))
            and page.get("nextReplicaOffset") is None
            and isinstance(page.get("replicas"), list) and 1 <= len(page["replicas"]) <= 4,
            f"{scenario} needs a complete project status page")
    replicas = {}
    for row in page["replicas"]:
        require(isinstance(row, dict) and isinstance(row.get("service"), str)
                and re.fullmatch(r"[a-z0-9][a-z0-9-]{0,62}", row["service"])
                and type(row.get("index")) is int and row["index"] >= 0,
                f"{scenario} status contains a malformed replica")
        key = row["service"], row["index"]
        node, placement = reported_uuid(row.get("nodeUUID")), reported_uuid(row.get("placementID"))
        generation, observation = row.get("assignmentGeneration"), row.get("observation")
        require(key not in replicas and node in nodes and placement is not None
                and type(generation) is int and generation > 0 and row.get("assignmentOutcome") == "executed"
                and row.get("observationStatus") == "observed" and isinstance(observation, dict)
                and observation.get("lifecycle") == "running"
                and reported_uuid(observation.get("resourceUUID")) == placement,
                f"{scenario} needs exact running assignments")
        instance = replica_instance(observation, scenario, node=node, recording_control=recording_control)
        observed_at = observation.get("observedAtMilliseconds")
        require(instance is not None and instance != placement and type(observed_at) is int and observed_at > 0,
                f"{scenario} needs a time and native instance for every observation")
        replicas[key] = {"node": node, "placement": placement, "instance": instance,
                         "generation": generation, "observedAt": observed_at}
    require(len({row["placement"] for row in replicas.values()}) == len(replicas)
            and len({row["instance"] for row in replicas.values()}) == len(replicas),
            f"{scenario} needs distinct replicas and native instances")
    return reported_uuid(page["operationUUID"]), replicas


def ingress_target(host, port):
    require(isinstance(host, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.-]{0,252}", host)
            and type(port) is int and 1 <= port <= 65535, "S4 needs an ingress host and loopback port")


def ingress_probe(host, port, challenge, websocket):
    initial = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        request_nonce = os.urandom(16).hex()
        headers = {"Host": host, "Cache-Control": "no-store"}
        if websocket:
            nonce = base64.b64encode(os.urandom(16)).decode("ascii")
            headers.update({"Connection": "Upgrade", "Upgrade": "websocket", "Sec-WebSocket-Key": nonce,
                            "Sec-WebSocket-Version": "13"})
        path = "/proof-ws" if websocket else "/proof-http"
        initial.request("GET", f"{path}?nonce={request_nonce}", headers=headers)
        with initial.getresponse() as response:
            expected = f"{challenge}\n{request_nonce}".encode("ascii")
            if websocket:
                accept = base64.b64encode(hashlib.sha1(
                    (nonce + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode("ascii")
                ).digest()).decode("ascii")
                connection = (response.getheader("Connection") or "").lower().split(",")
                require(response.status == 101 and (response.getheader("Upgrade") or "").lower() == "websocket"
                        and "upgrade" in {token.strip() for token in connection}
                        and response.getheader("Sec-WebSocket-Accept") == accept and response.fp is not None,
                        "S4 WebSocket upgrade was not verified")
                require(response.fp.read(2) == bytes((0x81, len(expected))),
                        "S4 needs one short unmasked WebSocket challenge frame")
                observed = response.fp.read(len(expected))
            else:
                require(response.status == 200, "S4 HTTP request did not succeed")
                observed = response.read(len(expected) + 1)
            require(observed == expected, "S4 response did not match the worker challenge")
            return {"status": response.status, "nonce": request_nonce, "responseSHA256": hashlib.sha256(observed).hexdigest()}
    finally:
        initial.close()


def observe_s4(hostwright, project, host, port, challenge, config):
    project = reported_uuid(project)
    require(project is not None and digest(challenge), "S4 needs a project UUID and a 64-digit hex challenge")
    ingress_target(host, port)
    started = time.time_ns() // 1_000_000
    before = read_project_status(hostwright, project, 0)
    s4_running_status(before, project, config)
    probes_started = time.time_ns() // 1_000_000
    http = ingress_probe(host, port, challenge, websocket=False)
    http_finished = time.time_ns() // 1_000_000
    websocket = ingress_probe(host, port, challenge, websocket=True)
    probes_finished = time.time_ns() // 1_000_000
    after = read_project_status(hostwright, project, 0)
    report = {
        "receiptBinding": {"scenarioID": "S4", **config},
        "projectUUID": project, "ingressHost": host, "loopbackPort": port, "challenge": challenge,
        "statusBefore": before, "http": http, "websocket": websocket, "statusAfter": after,
        "startedAtMilliseconds": started, "probesStartedAtMilliseconds": probes_started, "httpFinishedAtMilliseconds": http_finished,
        "probesFinishedAtMilliseconds": probes_finished, "finishedAtMilliseconds": time.time_ns() // 1_000_000,
    }
    validate_ingress_observation(report, config)
    return report


def require_s4_placement(plan, config):
    placements = {(row["service"], row["replicaIndex"]): row["nodeUUID"] for row in plan["replicas"]}
    require(len(plan["replicas"]) == 2 and placements.get(("control-anchor", 0)) == config["controlNodeUUID"]
            and placements.get(("web", 0)) in config["workerNodeUUIDs"],
            "S4 needs one control anchor and one enrolled worker web replica")


def s4_deployment(preview, completed, config, *, for_cleanup=False):
    plan = parse_deployment_preview(preview, config, "S4")
    require_s4_placement(plan, config)
    require_deployment_outcomes(completed, plan, config, "S4")
    require(for_cleanup or completed["disposition"] == "completed", "S4 requires a completed ingress deployment")
    return plan


def validate_s4_workload(documents, report, config):
    require(S4_WORKLOAD_RECEIPTS <= documents.keys(), "S4 proof needs the exact ingress deployment and cleanup receipts")
    completed, teardown = documents[S4_DEPLOYMENT], documents[S2_TEARDOWN]
    plan = s4_deployment(documents[S4_PREVIEW], completed, config)
    outcomes = {row["nodeUUID"]: row["status"] for row in completed["nodes"]}
    require(reported_uuid(report["projectUUID"]) == plan["projectUUID"], "S4 capture differs from the deployed ingress project")
    for name in ("statusBefore", "statusAfter"):
        validate_replica_status_pages([report[name]], plan, outcomes, "S4", require_native_instance=True)
    validate_proof_removal(documents[S2_REMOVAL], teardown, plan, config, config["ingressManifestSHA256"])
    _, deployed_at = workload_operation_window(completed, "S4")
    teardown_started, _ = workload_operation_window(teardown, "S4")
    require(deployed_at <= report["startedAtMilliseconds"] <= report["finishedAtMilliseconds"] <= teardown_started,
            "S4 probes must be captured between deployment and teardown")
    return plan


def s4_running_status(page, project, config):
    control = config["controlNodeUUID"]
    operation, replicas = exact_running_status(page, project, {control, *config["workerNodeUUIDs"]}, "S4")
    anchor = ("control-anchor", 0)
    workers = [key for key, replica in replicas.items() if replica["node"] != control]
    require(len(replicas) == 2 and replicas.get(anchor, {}).get("node") == control
            and len(workers) == 1 and workers[0][0] != "control-anchor" and workers[0][1] == 0,
            "S4 needs one running control anchor and one running worker replica")
    if config["tier"] == "T3":
        require(isinstance(replicas[workers[0]]["instance"], str), "S4 recording worker needs a native UUID")
    return operation, replicas, workers[0]


def validate_ingress_observation(report, config):
    require(isinstance(report, dict)
            and report.get("receiptBinding") == {"scenarioID": "S4", **config},
            "S4 needs an ingress observation bound to this release and topology")
    project, challenge = reported_uuid(report.get("projectUUID")), report.get("challenge")
    require(project is not None and digest(challenge), "S4 needs a project UUID and a 64-digit hex challenge")
    ingress_target(report.get("ingressHost"), report.get("loopbackPort"))
    before_operation, before, worker = s4_running_status(report.get("statusBefore"), project, config)
    after_operation, after, final_worker = s4_running_status(report.get("statusAfter"), project, config)
    require(before_operation == after_operation and worker == final_worker and before.keys() == after.keys(),
            "S4 needs the same deployment and replicas throughout both probes")
    for replica, original in before.items():
        final = after[replica]
        require(final["observedAt"] >= original["observedAt"]
                and all(final[key] == original[key] for key in ("node", "placement", "instance", "generation")),
                f"S4 {replica[0]} placement changed during the probes")
    times = [report.get(key) for key in ("startedAtMilliseconds", "probesStartedAtMilliseconds",
                                        "probesFinishedAtMilliseconds", "finishedAtMilliseconds")]
    require(all(type(value) is int and value > 0 for value in times) and times == sorted(times)
            and times[-1] - times[0] <= 120_000, "S4 needs a bounded ingress capture window")
    started, probes_started, probes_finished, finished = times
    if config["mode"] == "live" or "httpFinishedAtMilliseconds" in report:
        http_finished = report.get("httpFinishedAtMilliseconds")
        require(type(http_finished) is int and probes_started <= http_finished <= probes_finished,
                "S4 needs ordered HTTP and WebSocket capture windows")
    for replica, original in before.items():
        skew = WORKER_CLOCK_TOLERANCE_MS if replica == worker else 0
        require(started - skew <= original["observedAt"] <= probes_started + skew
                and probes_finished - skew <= after[replica]["observedAt"] <= finished + skew,
                "S4 status observations must bracket the ingress probes")
    nonces = set()
    for protocol, status in (("http", 200), ("websocket", 101)):
        response = report.get(protocol)
        nonce = response.get("nonce") if isinstance(response, dict) else None
        require(isinstance(nonce, str) and re.fullmatch(r"[a-f0-9]{32}", nonce) and nonce not in nonces,
                f"S4 {protocol} needs a distinct request nonce")
        expected_digest = hashlib.sha256(f"{challenge}\n{nonce}".encode("ascii")).hexdigest()
        require(response == {"status": status, "nonce": nonce, "responseSHA256": expected_digest},
                f"S4 {protocol} response does not prove the worker challenge")
        nonces.add(nonce)
    return before[worker]["node"]


def paired_service_opens(receipt, documents, scenario, source, destination, operation, *, relay=False):
    sender, source_audit = source
    receiver, destination_audit = destination
    require({source_audit, destination_audit} <= documents.keys(),
            f"{scenario} requires signed control and worker audit exports")
    target = f"cluster.node.{receiver}"
    prefix = f"cluster.{('relay' if relay else 'link')}.service-open"
    heads = receipt["nodeEvidence"]
    source_head = heads[sender]["auditHeadSHA256"]
    destination_head = heads[receiver]["auditHeadSHA256"]
    require(source_head != destination_head, f"{scenario} needs distinct control and worker audit heads")

    def collect_opens(filename, head, beginning):
        records = audit_export_records(documents[filename], head, scenario)
        requests = {}
        for record in records:
            if (record.get("reasonCode") not in {f"{prefix}.{beginning}", f"{prefix}.opened"}
                    or record.get("target") != target or reported_uuid(record.get("operationRef")) != operation):
                continue
            request = reported_uuid(record.get("requestID"))
            timestamp = record.get("timestamp")
            require(request and request != operation and record.get("action") == "operation"
                    and reported_uuid(record.get("subjectID")) == sender
                    and record.get("reasonCode") == f"{prefix}.{record.get('outcome')}"
                    and type(timestamp) in (int, float) and math.isfinite(timestamp) and abs(timestamp) < 10**10,
                    f"{scenario} service-open audit record differs from the active assignment")
            payload, plan = record.get("payloadDigest"), record.get("planRef")
            require(isinstance(payload, str) and payload.startswith("sha256:") and digest(payload[7:])
                    and ((relay and plan is None)
                         or (not relay and isinstance(plan, str) and plan.startswith("sha256:") and digest(plan[7:]))),
                    f"{scenario} service-open audit needs the exact payload and plan binding")
            # Swift's AuditRecord encodes Date as seconds since 2001-01-01.
            milliseconds = int((timestamp + 978_307_200) * 1_000)
            requests.setdefault(request, []).append((record["outcome"], (payload, plan), milliseconds))
        return {request: phases for request, phases in requests.items()
                if [item[0] for item in phases] == [beginning, "opened"] and phases[0][1] == phases[1][1]
                and phases[0][2] <= phases[1][2]}

    issued = collect_opens(source_audit, source_head, "issued")
    accepted = collect_opens(destination_audit, destination_head, "accepted")
    return {request: (issued[request], accepted[request]) for request in issued.keys() & accepted.keys()
            if issued[request][0][1] == accepted[request][0][1]}


def validate_ingress_audits(receipt, documents, report, worker, config, deployment):
    opens = paired_service_opens(receipt, documents, "S4", (config["controlNodeUUID"], S4_CONTROL_AUDIT),
                                (worker, S4_WORKER_AUDIT), reported_uuid(report["statusBefore"]["operationUUID"]))
    expected_plan = None
    if deployment is not None:
        expected_plan = "sha256:" + next(row["nodePlanSHA256"] for row in deployment["nodePlans"] if row["nodeUUID"] == worker)
    midpoint = report["httpFinishedAtMilliseconds"]
    windows = ((report["probesStartedAtMilliseconds"], midpoint), (midpoint, report["probesFinishedAtMilliseconds"]))
    by_probe = [{}, {}]
    for request, (issued, accepted) in opens.items():
        _, binding, control_begin = issued[0]
        if expected_plan is not None and binding[1] != expected_plan:
            continue
        control_end = issued[1][2]
        _, _, worker_begin = accepted[0]
        worker_end = accepted[1][2]
        for (start, end), matches in zip(windows, by_probe):
            if (start - 1 <= control_begin <= control_end <= end + 1
                    and start - WORKER_CLOCK_TOLERANCE_MS <= worker_begin <= worker_end <= end + WORKER_CLOCK_TOLERANCE_MS):
                matches.setdefault(binding[1], set()).add(request)
    http, websocket = by_probe
    require(any(len(http[plan] | websocket[plan]) > 1 for plan in http.keys() & websocket.keys()),
            "live S4 needs distinct matching worker service opens during both probes on one assignment plan")


def require_partition_roster(roster, source, condition, config):
    expected = {config["controlNodeUUID"]: "control", **dict.fromkeys(config["workerNodeUUIDs"], "worker")}
    require(isinstance(roster, dict) and roster.get("kind") == "node.list" and roster.get("nextName") is None
            and isinstance(roster.get("nodes"), list) and len(roster["nodes"]) == len(expected),
            "S10 needs the complete enrolled roster")
    observed = set()
    for row in roster["nodes"]:
        require(isinstance(row, dict), "S10 roster entry is malformed")
        node = reported_uuid(row.get("nodeUUID"))
        require(node in expected and node not in observed and row.get("role") == expected[node]
                and row.get("requiresReauthorization") is False and row.get("revokedAtMilliseconds") is None
                and row.get("productVersion") == config["verifiedRelease"]["packageVersion"]
                and row.get("condition") == (condition if node == source else "Ready"),
                f"S10 needs the source worker {condition} with all other nodes Ready")
        observed.add(node)


def observe_s10(hostwright, project, source, stage, config):
    project, source = reported_uuid(project), reported_uuid(source)
    require(project and source in config["workerNodeUUIDs"], "S10 needs a project and an enrolled source worker")
    condition = S10_STAGES[stage]
    started = time.time_ns() // 1_000_000
    first = read_roster(hostwright)
    require_partition_roster(first, source, condition, config)
    status = None if stage == "not-ready" else read_project_status(hostwright, project, 0)
    source_stop = None
    if stage == "recovered":
        source_stop = decode(command_output(
            [hostwright, "node", "drain", source, "--project", project, "--replacement-plan", "--json"],
            timeout=45, label="hostwright node drain --replacement-plan",
        ))
        require(isinstance(source_stop, dict) and source_stop.get("kind") == "node.replacement.status"
                and source_stop.get("status") == "completed" and source_stop.get("sourceStopStatus") == "verified",
                "S10 recovered capture needs the verified source stop receipt")
    last = read_roster(hostwright)
    require_partition_roster(last, source, condition, config)
    return {"receiptBinding": {"scenarioID": "S10", **config}, "stage": stage, "projectUUID": project,
            "sourceWorkerUUID": source, "startedAtMilliseconds": started, "finishedAtMilliseconds": time.time_ns() // 1_000_000,
            "rosterBefore": first, "status": status, "sourceStop": source_stop, "rosterAfter": last}


def partition_traffic_target(address, port):
    local_networks = ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8")
    require(isinstance(address, str), "S10 needs a private or loopback source address")
    try:
        target = ipaddress.IPv4Address(address)
    except (ValueError, TypeError) as error:
        raise Rejected("S10 needs a private or loopback source address") from error
    require(type(port) is int and 1 <= port <= 65535
            and any(target in ipaddress.IPv4Network(network) for network in local_networks),
            "S10 needs a private or loopback source address and a valid port")
    return str(target)


def observe_s10_traffic(project, source, instance, address, port, challenge, config):
    project, source, instance = map(reported_uuid, (project, source, instance))
    require(project and source in config["workerNodeUUIDs"] and instance and digest(challenge),
            "S10 traffic needs the source worker, original native instance and a nonsecret fixture challenge")
    target = partition_traffic_target(address, port)
    nonce = os.urandom(32).hex()
    expected = f"{challenge}\n{nonce}".encode("ascii")
    started = time.time_ns() // 1_000_000
    connection = http.client.HTTPConnection(target, port, timeout=5)
    try:
        connection.request("GET", f"/proof-http?nonce={nonce}", headers={"Cache-Control": "no-store", "Connection": "close"})
        response = connection.getresponse()
        require(response.status == 200 and response.read(len(expected) + 1) == expected,
                "S10 local web response must echo the fixture challenge and fresh nonce")
    finally:
        connection.close()
    return {
        "kind": "hostwright-s10-source-traffic", "receiptBinding": {"scenarioID": "S10", **config},
        "projectUUID": project, "sourceWorkerUUID": source, "runtimeInstanceUUID": instance,
        "address": target, "port": port, "challenge": challenge, "nonce": nonce, "status": 200,
        "responseSHA256": hashlib.sha256(expected).hexdigest(),
        "startedAtMilliseconds": started, "finishedAtMilliseconds": time.time_ns() // 1_000_000,
    }


def validate_s10_traffic(report, config, project, source, instance, isolated_at, recovered_at):
    require(isinstance(report, dict) and report.get("kind") == "hostwright-s10-source-traffic"
            and report.get("receiptBinding") == {"scenarioID": "S10", **config}
            and reported_uuid(report.get("projectUUID")) == project and reported_uuid(report.get("sourceWorkerUUID")) == source
            and reported_uuid(report.get("runtimeInstanceUUID")) == instance,
            "S10 local traffic must reference the original source instance and release binding")
    partition_traffic_target(report.get("address"), report.get("port"))
    start, end = report.get("startedAtMilliseconds"), report.get("finishedAtMilliseconds")
    require(type(start) is int and type(end) is int and isolated_at < start <= end < recovered_at,
            "S10 local traffic must be captured after the Unknown observation and before recovery")
    challenge, nonce = report.get("challenge"), report.get("nonce")
    require(digest(challenge) and digest(nonce) and report.get("status") == 200
            and report.get("responseSHA256") == hashlib.sha256(f"{challenge}\n{nonce}".encode("ascii")).hexdigest(),
            "S10 local traffic must prove the exact challenge and nonce response")


def validate_partition(receipt, documents, config):
    require(S10_RECEIPTS <= documents.keys(), "S10 needs all four partition observations")
    checks = receipt["checks"]
    require(checks["not-ready-then-unknown"] == checks["stateless-replaced"] == "partition-unknown.json",
            "S10 replacement needs the observation captured while the source was Unknown")
    require(checks["superseded-stopped"] == S10_RECOVERED,
            "S10 superseded stop needs the receipt captured after the source reconnects")
    require(checks["worker-serving"] == S10_TRAFFIC and checks["stateful-singleton"] not in S10_RECEIPTS,
            "S10 needs the local traffic observation and separate stateful singleton evidence")
    first = documents["partition-before.json"]
    project, source = reported_uuid(first.get("projectUUID")), reported_uuid(first.get("sourceWorkerUUID"))
    require(project and source in config["workerNodeUUIDs"], "S10 needs a project and an enrolled source worker")
    prior_end = 0
    for stage, condition in S10_STAGES.items():
        phase = documents[f"partition-{stage}.json"]
        start, end = phase.get("startedAtMilliseconds"), phase.get("finishedAtMilliseconds")
        require(phase.get("receiptBinding") == {"scenarioID": "S10", **config} and phase.get("stage") == stage
                and reported_uuid(phase.get("projectUUID")) == project and reported_uuid(phase.get("sourceWorkerUUID")) == source
                and type(start) is int and type(end) is int and prior_end < start <= end,
                "S10 phases must be ordered and bound to the same release, project and source")
        prior_end = end
        for key in ("rosterBefore", "rosterAfter"):
            require_partition_roster(phase.get(key), source, condition, config)

    web, queue = ("web", 0), ("queue", 0)
    nodes = {config["controlNodeUUID"], *config["workerNodeUUIDs"]}
    before_operation, before = exact_running_status(first.get("status"), project, {source}, "S10")
    require(before.keys() == {web, queue} and before[web]["generation"] == before[queue]["generation"],
            "S10 needs exactly one web and one queue in the same source assignment before isolation")
    recovered = documents[S10_RECOVERED]
    after_operation, after = exact_running_status(recovered.get("status"), project, nodes, "S10", recording_control=rehearsal_control(config))
    require(after.keys() == before.keys(), "S10 recovered project must contain the same two logical replicas")
    isolated = documents["partition-unknown.json"]
    during = isolated.get("status")
    require(isinstance(during, dict) and isinstance(during.get("replicas"), list) and len(during["replicas"]) == 2
            and all(isinstance(row, dict) for row in during["replicas"]),
            "S10 needs the full two-replica project status while partitioned")
    queue_rows = [row for row in during["replicas"] if row.get("service") == queue[0]
                  and type(row.get("index")) is int and row["index"] == queue[1]]
    require(len(queue_rows) == 1 and reported_uuid(queue_rows[0].get("nodeUUID")) == source
            and reported_uuid(queue_rows[0].get("placementID")) == before[queue]["placement"]
            and type(queue_rows[0].get("assignmentGeneration")) is int
            and queue_rows[0]["assignmentGeneration"] == before[queue]["generation"]
            and queue_rows[0].get("assignmentOutcome") == "unreachable"
            and queue_rows[0].get("observationStatus") == "unavailable" and queue_rows[0].get("observation") is None,
            "S10 queue must retain its sole source placement and previous generation without a live observation during isolation")
    available_rows = [row for row in during["replicas"] if row is not queue_rows[0]]
    during_operation, replacement = exact_running_status({**during, "replicas": available_rows}, project, nodes - {source}, "S10",
                                                           recording_control=rehearsal_control(config))
    require(replacement.keys() == {web} and before_operation != during_operation == after_operation
            and replacement[web]["placement"] != before[web]["placement"]
            and replacement[web]["instance"] != before[web]["instance"],
            "S10 needs a new web placement and instance running before the source reconnects")
    for key in ("node", "placement", "instance"):
        require(after[web][key] == replacement[web][key] and after[queue][key] == before[queue][key],
                "S10 recovery must retain the replacement and the original queue instance")
    require(after[web]["generation"] == replacement[web]["generation"]
            and after[queue]["generation"] == before[queue]["generation"] + 1
            and after[web]["observedAt"] > replacement[web]["observedAt"]
            and after[queue]["observedAt"] > before[queue]["observedAt"],
            "S10 recovery needs a fresh observation of the same destination generation and the next source generation")
    for phase, replicas in ((first, before), (isolated, replacement), (recovered, after)):
        for replica in replicas.values():
            tolerance = 0 if replica["node"] == config["controlNodeUUID"] else WORKER_CLOCK_TOLERANCE_MS
            require(phase["startedAtMilliseconds"] - tolerance <= replica["observedAt"]
                    <= phase["finishedAtMilliseconds"] + tolerance,
                    f"S10 {phase['stage']} replica observation is outside the capture window")
    validate_s10_traffic(documents[S10_TRAFFIC], config, project, source, before[web]["instance"],
                         isolated["finishedAtMilliseconds"], recovered["startedAtMilliseconds"])
    stop = recovered.get("sourceStop")
    require(isinstance(stop, dict) and stop.get("kind") == "node.replacement.status"
            and reported_uuid(stop.get("projectUUID")) == project
            and reported_uuid(stop.get("sourceNodeUUID")) == source
            and reported_uuid(stop.get("baseOperationUUID")) == before_operation
            and reported_uuid(stop.get("operationUUID")) == after_operation
            and stop.get("status") == "completed" and stop.get("sourceStopStatus") == "verified"
            and stop.get("nodeOutcomes") == {replacement[web]["node"]: "executed"},
            "S10 needs the verified source stop receipt for the exact replacement operation")
    source_fence = stop.get("isolatedSourceStop")
    require(isinstance(source_fence, dict)
            and type(source_fence.get("previousGeneration")) is int
            and source_fence["previousGeneration"] == before[queue]["generation"]
            and type(source_fence.get("fenceGeneration")) is int
            and source_fence["fenceGeneration"] == after[queue]["generation"]
            and digest(source_fence.get("planSHA256")),
            "S10 verified source stop must bind the exact former generation, successor fence and stop plan")
    require({config["controlNodeUUID"], source, replacement[web]["node"]} <= receipt["nodeEvidence"].keys(),
            "S10 needs evidence from the control, source and replacement nodes")
    return {"startedAtMilliseconds": first["startedAtMilliseconds"],
            "finishedAtMilliseconds": recovered["finishedAtMilliseconds"]}


def confirmed_secret_scale_down(documents, config):
    grant = documents.get(S5_GRANT)
    project = reported_uuid(grant.get("projectUUID")) if isinstance(grant, dict) else None
    worker = reported_uuid(grant.get("nodeUUID")) if isinstance(grant, dict) else None
    require(project and worker in config["workerNodeUUIDs"] and grant.get("kind") == "cluster.policy.secrets"
            and grant.get("allowed") is True, "S5 needs the exact project grant for cleanup")
    nodes = {config["controlNodeUUID"], *config["workerNodeUUIDs"]}
    before_operation, before = exact_running_status(documents[S5_BEFORE], project, nodes, "S5")
    after_operation, after = exact_running_status(documents[S5_AFTER], project, nodes, "S5")
    removed = before.keys() - after.keys()
    require(after.keys() < before.keys() and before_operation != after_operation
            and any(before[key]["node"] == worker for key in removed)
            and any(row["node"] == worker for row in after.values()),
            "S5 must remove a granted worker replica on scale-down and retain a running peer")
    for key, retained in after.items():
        original = before[key]
        require(all(retained[field] == original[field] for field in ("node", "placement", "instance"))
                and retained["observedAt"] > original["observedAt"]
                and retained["generation"] >= original["generation"] + int(retained["node"] == worker),
                "S5 scale-down must keep the exact retained replicas and advance the worker assignment")

    confirmation = documents[S5_SCALE_DOWN]
    pinned = config.get("secretScaleDownManifestSHA256")
    require(isinstance(confirmation, dict) and digest(pinned) and confirmation.get("manifestSHA256") == pinned,
            "S5 confirmation differs from the approved scale-down manifest")
    outcomes = confirmation.get("nodes") if isinstance(confirmation, dict) else None
    expected = {row["node"] for row in before.values()}
    require(isinstance(outcomes, list) and len(outcomes) == len(expected)
            and reported_uuid(confirmation.get("operationUUID")) == after_operation
            and reported_uuid(confirmation.get("projectUUID")) == project and digest(confirmation.get("clusterPlanSHA256"))
            and confirmation.get("retryArguments") is None
            and all(isinstance(outcome, dict) and isinstance(outcome.get("outcome"), dict)
                    and outcome["outcome"].get("status") == "executed" for outcome in outcomes)
            and {reported_uuid(outcome.get("nodeUUID")) for outcome in outcomes} == expected,
            "S5 scale-down confirmation must complete the exact new operation on all bound nodes")

    return {"projectUUID": project, "operationUUID": after_operation, "originalOperationUUID": before_operation,
            "nodePlans": [{"nodeUUID": node} for node in sorted({row["node"] for row in after.values()})]}, before_operation, before


def validate_secret_scale_down(receipt, documents, config, worker):
    checks = receipt["checks"]
    require({S5_BEFORE, S5_AFTER, S5_SCALE_DOWN, S5_WORKER_EVENTS} <= documents.keys()
            and checks["delivered-after-grant"] == S5_WORKER_EVENTS and checks["removed-on-scale-down"] == S5_SCALE_DOWN,
            "S5 needs the worker event page, both status pages, and the confirmed scale-down receipt")
    deployment, before_operation, before = confirmed_secret_scale_down(documents, config)
    after_operation = deployment["operationUUID"]
    page = documents[S5_WORKER_EVENTS]
    entries = page.get("events") if isinstance(page, dict) else None
    require(isinstance(entries, list) and 1 <= len(entries) <= 1000 and all(isinstance(entry, dict) for entry in entries)
            and page.get("kind") == "cluster.events" and page.get("schemaVersion") == 1
            and page.get("cursorSchemaVersion") == 1 and page.get("nodeUUID") is None
            and page.get("mode") == "cursor-page" and page.get("status") == "ready"
            and isinstance(page.get("nextCursor"), str) and entries[-1].get("cursor") == page["nextCursor"],
            "S5 requires a bounded local worker event page")
    delivered = []
    revoked = []
    event_ids = set()
    original_count = sum(row["node"] == worker for row in before.values())
    remaining_count = sum(reported_uuid(row["nodeUUID"]) == worker for row in documents[S5_AFTER]["replicas"])
    previous_position = 0
    cursors = set()
    for entry in entries:
        position, cursor = entry.get("position"), entry.get("cursor")
        require(type(position) is int and previous_position < position < 2**64,
                "S5 requires strictly forward worker event positions")
        require(isinstance(cursor, str) and 0 < len(cursor) <= 1024 and cursor not in cursors,
                "S5 requires distinct worker event cursors")
        previous_position = position
        cursors.add(cursor)
        kind, operation = entry.get("type"), reported_uuid(entry.get("clusterOperationUUID"))
        if (kind, operation) not in {("cluster.secret.delivered", before_operation), ("cluster.secret.revoked", after_operation)}:
            continue
        event_id = reported_uuid(entry.get("id"))
        require(event_id is not None and event_id not in event_ids, "S5 needs distinct secret event IDs")
        event_ids.add(event_id)
        raw = entry.get("payloadJSONRedacted")
        require(isinstance(raw, str) and len(raw.encode()) <= 2048, "S5 needs the redacted event payload")
        event = decode(raw.encode())
        require(entry.get("source") == "cluster" and isinstance(event, dict) and reported_uuid(event.get("nodeUUID")) == worker
                and reported_uuid(event.get("clusterOperationUUID")) == operation
                and isinstance(event.get("name"), str) and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]{0,127}", event["name"]),
                "S5 secret event does not identify the exact worker, operation, and secret name")
        if kind == "cluster.secret.delivered":
            delivered.append((position, event["name"]))
        else:
            revoked.append((position, event["name"], utc_timestamp_milliseconds(entry.get("timestamp"), "S5 worker revocation")))
    names = {name for _, name in delivered}
    require(delivered and revoked and delivered[-1][0] < revoked[0][0]
            and all(name in names for _, name, _ in revoked),
            "S5 needs matching delivery before scale-down revocation")
    require(len(delivered) == original_count and len(names) == 1 and len(revoked) == original_count - remaining_count,
            "S5 needs one canary delivery per worker replica and one revocation per retired replica")
    observed = max(row["observedAt"] for row in before.values() if row["node"] == worker)
    return deployment, observed, min(timestamp for _, _, timestamp in revoked)


def validate_scenario(scenario, receipt, names, config):
    fields = {"receiptBinding", "outcome", "durationMilliseconds", "checks", "nodeEvidence"}
    require(receipt.keys() == fields, f"{scenario} receipt fields differ from the evidence format")
    require(receipt["receiptBinding"] == {"scenarioID": scenario, **config},
            f"{scenario} receipt does not match the verified release, tier, and topology")
    outcome = receipt["outcome"]
    require(outcome in ("passed", "failed"), f"{scenario} needs an observed outcome")
    duration = receipt["durationMilliseconds"]
    require(type(duration) is int and 0 <= duration <= 86_400_000, f"{scenario} duration out of range")
    checks = receipt["checks"]
    require(isinstance(checks, dict) and checks.keys() == set(CHECKS[scenario]), f"{scenario} check set is incomplete")
    for evidence_name in checks.values():
        require(isinstance(evidence_name, str) and evidence_name in names and ATTACHMENT.fullmatch(evidence_name)
                and evidence_name != "scenario.json", f"{scenario} check requires an evidence attachment")
    nodes = receipt["nodeEvidence"]
    known = {config["controlNodeUUID"], *config["workerNodeUUIDs"]}
    require(isinstance(nodes, dict) and nodes and nodes.keys() <= known, f"{scenario} needs evidence from named nodes")
    if outcome == "passed" and scenario in {"S1", "S2", "S15"}:
        require(nodes.keys() == known, f"{scenario} needs evidence from every node")
    if outcome == "passed" and scenario == "S11":
        require(config["controlNodeUUID"] in nodes and not nodes.keys().isdisjoint(config["workerNodeUUIDs"]),
                "S11 needs evidence from the control node and at least one enrolled worker")
    for evidence in nodes.values():
        require(isinstance(evidence, dict) and evidence.keys() == {"stateSHA256", "auditHeadSHA256", "eventCursor"}
                and digest(evidence["stateSHA256"]) and digest(evidence["auditHeadSHA256"])
                and type(evidence["eventCursor"]) is int and evidence["eventCursor"] >= 0,
                f"{scenario} needs a state digest, signed audit head, and event cursor")
    if outcome == "passed":
        require(sum(bool(SCREEN.fullmatch(name)) for name in names) == 1, f"{scenario} needs one reviewed screen recording")
    return outcome


def observe_s6_denial(hostwright, manifest, pin, config):
    require(digest(pin), "S6 needs the approved unsigned manifest SHA-256")
    manifest_digest(manifest, "S6 unsigned", pin)
    command = [hostwright, "up", str(manifest.resolve()), "--cluster", "--dry-run", "--json", "--manifest-sha256", pin]
    if config["tier"] == "T4":
        command += ["--runtime-provider", "containerization"]
    _, raw = command_result(
        command,
        timeout=90, label="S6 unsigned Up preview", exit_codes=(71,), standard_error=True,
    )
    diagnostic = decode(raw)
    require(diagnostic.keys() == {"kind", "code", "exitCode", "message"} and diagnostic["kind"] == "error"
            and diagnostic["code"] == "HW-IMAGE-004" and diagnostic["exitCode"] == 71
            and isinstance(diagnostic["message"], str) and diagnostic["message"].startswith("No current image trust for project "),
            "S6 Up preview must return the delegated image-trust refusal")
    manifest_digest(manifest, "S6 unsigned", pin)
    return {"schemaVersion": 1, "kind": "hostwright-cluster-image-trust-refusal", "receiptBinding": config,
            "manifestSHA256": pin, "diagnostic": diagnostic}


def validate_worker_image_trust(receipt, documents, config):
    checks = receipt["checks"]
    require(S6_RECEIPTS <= documents.keys()
            and checks["signed-worker-image"] == S6_IMAGE
            and checks["unsigned-refused"] == S6_DENIAL and checks["control-only-trust"] not in S6_RECEIPTS,
            "S6 needs worker image, live status, both trust receipts, and reviewed trust-file and refusal evidence")
    signed, unsigned = (documents[name] for name in (S6_SIGNED_TRUST, S6_UNSIGNED_TRUST))
    require(signed.get("apiVersion") == unsigned.get("apiVersion") == "hostwright.dev/image-trust/v1"
            and signed.get("operation") == "verify" and signed.get("status") == "passed"
            and unsigned.get("operation") == "status" and unsigned.get("status") in ("unverified", "threshold-not-met"),
            "S6 requires a passed signature verification and an untrusted image status")
    verification = signed.get("details")
    require(isinstance(verification, dict) and digest(verification.get("evidenceGraphSHA256"))
            and reported_uuid(verification.get("discoveryID")) is not None
            and reported_uuid(verification.get("operationGroupID")) is not None,
            "S6 passed verification must identify its cached evidence graph and operation")
    threshold = verification.get("threshold")
    authorities = verification.get("matchedAuthorityIDs")
    require(type(threshold) is int and isinstance(authorities, list) and 1 <= threshold <= len(authorities) <= 8
            and all(isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9._-]{0,62}[A-Za-z0-9])?", value)
                    for value in authorities) and len(set(authorities)) == len(authorities),
            "S6 passed verification must meet its threshold with distinct matched authorities")
    require(all(signed.get(key) == unsigned.get(key) for key in ("projectID", "serviceName", "policySHA256"))
            and digest(signed.get("policySHA256")), "S6 trust receipts need the same project, service, and policy")
    signed_digest, unsigned_digest = signed.get("descriptorDigest"), unsigned.get("descriptorDigest")
    require(all(isinstance(value, str) and re.fullmatch(r"sha256:[a-f0-9]{64}", value)
                for value in (signed_digest, unsigned_digest)) and signed_digest != unsigned_digest,
            "S6 needs two distinct pinned image digests")
    details = unsigned.get("details")
    require(isinstance(details, dict) and "activeException" in details and details["activeException"] is None,
            "S6 unsigned image must have no active trust exception")
    latest = details.get("latestVerification")
    require("latestVerification" in details and (latest is None if unsigned["status"] == "unverified"
            else isinstance(latest, dict) and latest.get("outcome") == "threshold-not-met"),
            "S6 unsigned image status differs from its verification record")

    image, status = (documents[name] for name in (S6_IMAGE, S6_STATUS))
    container = image.get("container")
    recorded = image.get("providerID") == "hostwright-test-recording-v1"
    if recorded:
        require(config.get("mode") == "rehearsal" and config.get("tier") == "T3",
                "S6 recording inventory is only evidence for a T3 rehearsal")
    require(type(image.get("schemaVersion")) is int and image["schemaVersion"] == 1
            and (recorded or image.get("providerID") in ("apple-container-cli", "apple-containerization"))
            and all(digest(image.get(key)) for key in ("capabilitySHA256", "inventorySHA256"))
            and isinstance(container, dict) and container.get("lifecycle") == "running"
            and container.get("imageID") == signed_digest, "S6 worker inspect must show the exact verified digest running")
    ownership = container.get("ownership")
    require(isinstance(ownership, dict) and ownership.get("providerID") == ("apple-container-cli" if recorded else image["providerID"]),
            "S6 worker inspect must name a Hostwright-owned container")
    project = reported_uuid(ownership.get("projectUUID"))
    name = status.get("projectName")
    require(project is not None and isinstance(name, str) and signed.get("projectID") == f"project-{name}"
            and isinstance(signed.get("serviceName"), str), "S6 trust receipt differs from the running project")
    _, replicas = exact_running_status(status, project, {config["controlNodeUUID"], *config["workerNodeUUIDs"]}, "S6")
    placement = reported_uuid(ownership.get("resourceUUID"))
    instance = reported_uuid(container.get("runtimeID"))
    worker = next((row["node"] for (service, _), row in replicas.items() if service == signed["serviceName"]
                   and row["node"] in config["workerNodeUUIDs"] and row["placement"] == placement and row["instance"] == instance), None)
    require(worker is not None,
            "S6 worker image observation differs from the running replica identity")
    require({config["controlNodeUUID"], worker} <= receipt["nodeEvidence"].keys(),
            "S6 needs evidence from the controller and the worker running the signed image")
    denial = documents[S6_DENIAL]
    message = (f"No current image trust for project {signed['projectID']}, service {signed['serviceName']}, "
               f"digest {unsigned_digest}, policy {signed['policySHA256']}, workers {worker}.")
    require(denial.keys() == {"schemaVersion", "kind", "receiptBinding", "manifestSHA256", "diagnostic"}
            and type(denial["schemaVersion"]) is int and denial["schemaVersion"] == 1
            and denial["kind"] == "hostwright-cluster-image-trust-refusal" and denial["receiptBinding"] == config
            and digest(denial["manifestSHA256"])
            and denial["diagnostic"] == {"kind": "error", "code": "HW-IMAGE-004", "exitCode": 71, "message": message},
            "S6 refusal must name the exact unsigned digest, policy, project, service and worker")


def validate_deployment(receipt, documents, config):
    if config["mode"] == "live":
        require({S2_TEARDOWN, S2_REMOVAL} <= documents.keys(),
                "live S2 proof requires completed Down and removal receipts")
    checks = receipt["checks"]
    require(S2_RECEIPTS <= documents.keys() and checks["confirmed-plan"] == S2_DEPLOYMENT,
            "S2 requires the deployment preview, completed receipt, and readiness observation")
    require(checks["all-replicas-ready"] == S2_OBSERVATION and checks["placement-explanations"] == S2_DEPLOYMENT_PREVIEW,
            "S2 readiness and placement checks must reference their observation and preview")
    plan = deployment_plan(documents[S2_DEPLOYMENT_PREVIEW], documents[S2_DEPLOYMENT], config)
    validate_s2_observation(documents[S2_OBSERVATION], plan, config)
    if S2_TEARDOWN in documents:
        proof_down_nodes(documents[S2_TEARDOWN], plan, config)
    if S2_REMOVAL in documents:
        validate_proof_removal(documents[S2_REMOVAL], documents.get(S2_TEARDOWN), plan, config)
    return plan


def parse_deployment_preview(preview, config, scenario):
    common = {"schemaVersion": 1, "kind": "hostwright-cluster-deployment", "receiptBinding": config}
    if scenario == "S11":
        pin = config.get("restartManifestSHA256")
        require(digest(pin) and pin != config.get("proofManifestSHA256"),
                "S11 requires a distinct approved restart manifest")
        common["manifestSHA256"] = pin
    if scenario == "S8" and "rolloutBaseManifestSHA256" in config:
        pin = config["rolloutBaseManifestSHA256"]
        require(digest(pin) and pin not in (config.get("proofManifestSHA256"), config.get("restartManifestSHA256")),
                "S8 requires a distinct approved deployment manifest")
        common["manifestSHA256"] = pin
    if scenario in ("S4", "S14"):
        common["manifestSHA256"] = workload_manifest_pin(config, False, False, scenario == "S14", scenario == "S4")
    identity = {"operationUUID", "projectUUID", "clusterPlanSHA256"}
    required = common.keys() | identity | {"disposition", "nodePlans", "replicas"}
    require(required <= preview.keys() <= (required | ({"explanations"} if scenario == "S2" else set()))
            and all(preview[key] == value for key, value in common.items()) and preview["disposition"] == "preview",
            f"{scenario} deployment preview differs from the evidence format or release binding")
    require(isinstance(preview["replicas"], list) and 1 <= len(preview["replicas"]) <= 10_000,
            f"{scenario} requires a bounded replica set")
    replicas = []
    for replica in preview["replicas"]:
        require(isinstance(replica, dict) and replica.keys() == {"service", "replicaIndex", "nodeUUID", "epoch"},
                f"{scenario} deployment preview contains a malformed replica")
        replicas.append({"serviceName": replica["service"], "replicaIndex": replica["replicaIndex"],
                         "nodeUUID": replica["nodeUUID"], "epoch": replica["epoch"]})
    return placement_dry_run({
        "operationUUID": preview["operationUUID"], "clusterPlanSHA256": preview["clusterPlanSHA256"],
        "placement": {"projectUUID": preview["projectUUID"], "replicas": replicas}, "nodePlans": preview["nodePlans"],
    }, config)


def require_deployment_outcomes(receipt, plan, config, scenario):
    common = {"schemaVersion": 1, "kind": "hostwright-cluster-deployment", "receiptBinding": config,
              **{key: plan[key] for key in ("operationUUID", "projectUUID", "clusterPlanSHA256")}}
    if scenario == "S11":
        common["manifestSHA256"] = config["restartManifestSHA256"]
    if scenario == "S8" and "rolloutBaseManifestSHA256" in config:
        common["manifestSHA256"] = config["rolloutBaseManifestSHA256"]
    if scenario in ("S4", "S14"):
        common["manifestSHA256"] = workload_manifest_pin(config, False, False, scenario == "S14", scenario == "S4")
        workload_operation_window(receipt, scenario)
    keys = common.keys() | {"disposition", "nodes"}
    if scenario in ("S4", "S14"):
        keys.add("operationWindow")
    require(receipt.keys() == keys and all(receipt[key] == value for key, value in common.items()),
            f"{scenario} completion must match the exact preview operation, plan, and executed nodes")
    nodes = receipt["nodes"]
    expected = [item["nodeUUID"] for item in plan["nodePlans"]]
    require(isinstance(nodes, list) and len(nodes) == len(expected), f"{scenario} outcomes are missing")
    outcomes = {}
    for node, row in zip(expected, nodes):
        require(isinstance(row, dict) and row.keys() == {"nodeUUID", "status"} and row["nodeUUID"] == node
                and row["status"] in ("pending", "executed", "unreachable", "held"), f"{scenario} outcome does not match the plan")
        outcomes[node] = row["status"]
    complete = all(status == "executed" for status in outcomes.values())
    require(receipt["disposition"] == ("completed" if complete else "incomplete"), f"{scenario} disposition disagrees with node outcomes")
    return outcomes


def deployment_plan(preview, completed, config, *, for_cleanup=False):
    plan = parse_deployment_preview(preview, config, "S2")
    placements = {(replica["service"], replica["replicaIndex"]): replica["nodeUUID"] for replica in plan["replicas"]}
    require(placements.keys() == S2_REPLICAS
            and placements["db", 0] == config["controlNodeUUID"]
            and placements["queue", 0] in config["workerNodeUUIDs"]
            and placements["web", 0] != placements["web", 1],
            "S2 requires web replicas on different nodes, db on the control Mac, and queue on a worker")
    validate_s2_explanations(preview.get("explanations"), plan)
    require_deployment_outcomes(completed, plan, config, "S2")
    require(for_cleanup or completed["disposition"] == "completed",
            "S2 completion must match the exact preview operation, plan, and executed nodes")
    return plan


def s2_observation_binding(plan, config):
    return {"schemaVersion": 1, "kind": "hostwright-cluster-deployment-observation", "receiptBinding": config,
            **{key: plan[key] for key in ("projectUUID", "operationUUID", "clusterPlanSHA256")}}


def reported_uuid(value):
    return node_id(value.lower()) if isinstance(value, str) else None


def s2_placement_id(project, service, index, node, epoch):
    name = f"hostwright:resource:v1:cluster-placement:{project}:{service}:{index}:{node}:{epoch}"
    value = bytearray(hashlib.sha256(name.encode()).digest()[:16])
    value[6] = (value[6] & 0x0f) | 0x80
    value[8] = (value[8] & 0x3f) | 0x80
    return str(uuid.UUID(bytes=bytes(value)))


def has_replica_readiness(sample):
    health = sample.get("health")
    readiness = sample.get("readiness")
    if readiness == "native-health":
        return health == {"availability": "available", "state": "healthy"}
    no_native_health = health in ({"availability": "not-configured"}, {"availability": "unsupported"})
    if readiness == "configured-probe":
        return (sample.get("lifecycle") == "running"
                and reported_uuid(sample.get("runtimeInstanceUUID")) is not None
                and (no_native_health or health == {"availability": "available", "state": "healthy"}))
    return readiness == "running-without-health-checks" and no_native_health


def matches_deployment_status(page, plan):
    return (isinstance(page, dict) and page.get("kind") == "status.cluster.project"
            and page.get("operationKind") == "up"
            and reported_uuid(page.get("projectUUID")) == plan["projectUUID"]
            and reported_uuid(page.get("operationUUID")) == plan["operationUUID"])


def validate_replica_status_pages(pages, plan, outcomes, scenario, *, require_readiness=False,
                                  require_native_instance=False, recording_control=None):
    replicas = {(row["service"], row["replicaIndex"]): row for row in plan["replicas"]}
    generations = {entry["nodeUUID"]: entry["assignmentGeneration"] for entry in plan["nodePlans"]}
    require(isinstance(pages, list) and 1 <= len(pages) <= len(replicas), f"{scenario} status pages are missing")
    observed = {}
    for index, page in enumerate(pages):
        require(matches_deployment_status(page, plan)
                and isinstance(page.get("replicas"), list) and page["replicas"],
                f"{scenario} status page does not identify the confirmed operation")
        for row in page["replicas"]:
            require(isinstance(row, dict) and isinstance(row.get("service"), str) and type(row.get("index")) is int,
                    f"{scenario} contains a malformed replica observation")
            key = (row["service"], row["index"])
            require(key in replicas and key not in observed, f"{scenario} contains an unexpected or duplicate replica observation")
            expected = replicas[key]
            node = expected["nodeUUID"]
            placement_id = s2_placement_id(plan["projectUUID"], *key, node, expected["epoch"])
            sample = row.get("observation")
            require(reported_uuid(row.get("nodeUUID")) == node and reported_uuid(row.get("placementID")) == placement_id
                    and type(row.get("assignmentGeneration")) is int and row["assignmentGeneration"] == generations[node]
                    and row.get("assignmentOutcome") == outcomes[node],
                    f"{scenario} replica status differs from the exact assignment")
            if outcomes[node] == "executed":
                require(row.get("observationStatus") == "observed" and isinstance(sample, dict) and sample.get("lifecycle") == "running"
                        and reported_uuid(sample.get("resourceUUID")) == placement_id
                        and type(sample.get("observedAtMilliseconds")) is int and 0 < sample["observedAtMilliseconds"] < 2**64
                        and (not require_readiness or has_replica_readiness(sample)),
                        f"{scenario} requires a running observation{' with readiness evidence' if require_readiness else ''} for each confirmed replica")
                instance = replica_instance(sample, scenario, node=node, recording_control=recording_control)
                if require_native_instance:
                    require(instance is not None and instance != placement_id,
                            f"{scenario} requires a verified native instance for each running replica")
                observed[key] = (sample["observedAtMilliseconds"], instance)
            else:
                require(sample is None and row.get("observationStatus") == "unavailable",
                        f"{scenario} recorded a running observation for an incomplete assignment")
                observed[key] = None
        next_offset = page.get("nextReplicaOffset")
        require((type(next_offset) is int and next_offset == len(observed)) if index + 1 < len(pages) else next_offset is None,
                f"{scenario} status pagination does not match the captured replicas")
    require(observed.keys() == replicas.keys(), f"{scenario} readiness is incomplete")
    if require_native_instance:
        instances = [sample[1] for sample in observed.values() if sample is not None]
        require(len(instances) == len(set(instances)), f"{scenario} has duplicate native instance IDs")
    return observed


def validate_s2_observation(report, plan, config):
    binding = s2_observation_binding(plan, config)
    require(isinstance(report, dict) and report.keys() == binding.keys() | {
                "statusPages", "startedAtMilliseconds", "finishedAtMilliseconds"}
            and all(report[key] == value for key, value in binding.items()),
            "S2 observation does not match the exact deployment")
    start, end = report["startedAtMilliseconds"], report["finishedAtMilliseconds"]
    require(type(start) is int and type(end) is int and 0 < start <= end < 2**64,
            "S2 needs an ordered status capture window")
    replicas = {(row["service"], row["replicaIndex"]): row for row in plan["replicas"]}
    outcomes = dict.fromkeys((node["nodeUUID"] for node in plan["nodePlans"]), "executed")
    observed = validate_replica_status_pages(report["statusPages"], plan, outcomes, "S2", require_readiness=True)
    for key, (sampled_at, _) in observed.items():
        tolerance = 0 if replicas[key]["nodeUUID"] == config["controlNodeUUID"] else WORKER_CLOCK_TOLERANCE_MS
        require(start - tolerance <= sampled_at <= end + tolerance,
                "S2 replica observation is outside the status capture window")

def validate_s2_explanations(explanations, plan):
    replicas = {(row["service"], row["replicaIndex"]): row["nodeUUID"] for row in plan["replicas"]}
    require(isinstance(explanations, dict) and explanations.keys() == {service for service, _ in replicas},
            "S2 needs a scheduler placement explanation per service before deployment")
    for service, page in explanations.items():
        expected = {index: node for (name, index), node in replicas.items() if name == service}
        require(isinstance(page, dict) and page.get("kind") == "placement.explain" and page.get("service") == service
                and reported_uuid(page.get("decisionID")) is not None and digest(page.get("inputDigest"))
                and page.get("nextReplica") is None and isinstance(page.get("replicas"), list)
                and len(page["replicas"]) == len(expected), "S2 scheduler explanation is incomplete")
        seen = set()
        for row in page["replicas"]:
            index = row.get("index") if isinstance(row, dict) else None
            decision = row.get("decision") if isinstance(row, dict) else None
            require(type(index) is int and index in expected and index not in seen and isinstance(decision, dict)
                    and decision.get("outcome") == "placed"
                    and reported_uuid(decision.get("chosenNodeID")) == expected[index]
                    and isinstance(decision.get("scoreComponents"), dict)
                    and isinstance(decision.get("feasibleAlternatives"), list)
                    and isinstance(decision.get("filterFailures"), list),
                    "S2 scheduler explanation disagrees with the deployment preview")
            seen.add(index)


def capture_s2_explanations(hostwright, manifest, plan):
    explanations = {}
    for service in sorted({service for service, _ in S2_REPLICAS}):
        explanations[service] = decode(command_output(
            [hostwright, "explain", "placement", service, "--config", str(manifest.resolve()), "--json"],
            timeout=30, label=f"hostwright explain placement {service}",
        ))
    validate_s2_explanations(explanations, plan)
    return explanations


def validate_s3_evidence(receipt, documents, config):
    checks = receipt["checks"]
    require(checks["server-first"] == S3_SERVER_FIRST and S2_RECEIPTS | {S3_SERVER_FIRST} <= documents.keys(),
            "S3 requires the server-first probe and its confirmed deployment evidence")
    require(checks["port-conflict-refused"] == S3_PORT_CONFLICT and S3_PORT_CONFLICT in documents,
            "S3 requires the gateway port refusal observation")
    require(checks["service-dns"] == S3_WORKER_TO_API and {S3_WORKER_TO_API, S3_CONTROL_TO_QUEUE} <= documents.keys(),
            "S3 requires by-name HTTP probes in both directions")
    require(checks["worker-service-through-nat"] == S3_NAT_RECEIPTS["after-probes"]
            and set(S3_NAT_RECEIPTS.values()) <= documents.keys(),
            "S3 needs separate NAT evidence before blocking and around the service probes")
    plan = deployment_plan(documents[S2_DEPLOYMENT_PREVIEW], documents[S2_DEPLOYMENT], config)
    observation = documents[S2_OBSERVATION]
    validate_s2_observation(observation, plan, config)
    worker_web = {row["nodeUUID"] for row in plan["replicas"] if row["service"] == "web"
                  and row["nodeUUID"] in config["workerNodeUUIDs"]}
    queue = next(row["nodeUUID"] for row in plan["replicas"] if row["service"] == "queue")
    require(len(worker_web) == 1 and {config["controlNodeUUID"], queue, *worker_web} <= receipt["nodeEvidence"].keys(),
            "S3 requires evidence from the control Mac and the workers running web and queue")
    probe = documents[S3_SERVER_FIRST]
    captured = observation["finishedAtMilliseconds"]
    nonces = {
        s3_probe_nonce(probe, "db", captured, "greetingBeforeWrite", True),
        s3_probe_nonce(documents[S3_WORKER_TO_API], "api", captured, "status", 200),
        s3_probe_nonce(documents[S3_CONTROL_TO_QUEUE], "queue", captured, "status", 200),
    }
    require(len(nonces) == 3, "S3 by-name probes must each use a fresh nonce")
    probes = [documents[name] for name in (S3_SERVER_FIRST, S3_WORKER_TO_API, S3_CONTROL_TO_QUEUE)]
    validate_s3_nat(documents, probes, plan, config, worker_web, captured)
    conflict = documents[S3_PORT_CONFLICT]
    binding = s3_refusal_binding(plan, config)
    require(isinstance(conflict, dict) and conflict.keys() == binding.keys() | {"manifestSHA256", "diagnostic"}
            and all(conflict[key] == value for key, value in binding.items()) and digest(conflict["manifestSHA256"])
            and conflict["manifestSHA256"] != config.get("proofManifestSHA256"),
            "S3 gateway port refusal does not match the confirmed deployment")
    worker, port = s3_refused_gateway(conflict["diagnostic"], plan, config)
    require(worker in worker_web and port == probe["port"],
            "S3 gateway port refusal must name the web worker and the probed db port")
    if config["mode"] == "live" or SIGNED_AUDIT_EXPORTS["S3"] & documents.keys():
        validate_s3_audits(receipt, documents, plan, config["controlNodeUUID"], worker, queue)
    traffic_captures = [*probes, *(documents[name] for name in S3_NAT_RECEIPTS.values())]
    return {"startedAtMilliseconds": min(capture["startedAtMilliseconds"] for capture in traffic_captures),
            "finishedAtMilliseconds": max(capture["finishedAtMilliseconds"] for capture in traffic_captures)}


def validate_s3_audits(receipt, documents, plan, control, web, queue):
    nodes = {control, web, queue}
    require(len({receipt["nodeEvidence"][node]["auditHeadSHA256"] for node in nodes}) == len(nodes),
            "S3 needs distinct audit heads for its participating nodes")
    operation = plan["operationUUID"]
    upstream = paired_service_opens(receipt, documents, "S3", (web, S3_WEB_AUDIT),
                                    (control, S3_CONTROL_AUDIT), operation, relay=True)
    queue_audit = S3_WEB_AUDIT if queue == web else S3_QUEUE_AUDIT
    downstream = paired_service_opens(receipt, documents, "S3", (control, S3_CONTROL_AUDIT),
                                      (queue, queue_audit), operation)
    queue_plan = next(row["nodePlanSHA256"] for row in plan["nodePlans"] if row["nodeUUID"] == queue)

    def opens_in_window(attachment, opens, expected_plan):
        probe = documents[attachment]
        earliest = probe["startedAtMilliseconds"] - WORKER_CLOCK_TOLERANCE_MS
        latest = probe["finishedAtMilliseconds"] + WORKER_CLOCK_TOLERANCE_MS
        return {request for request, (issued, accepted) in opens.items()
                if issued[0][1][1] == expected_plan
                and earliest <= issued[0][2] <= issued[1][2] <= latest
                and earliest <= accepted[0][2] <= accepted[1][2] <= latest}

    server_first = opens_in_window(S3_SERVER_FIRST, upstream, None)
    worker_to_api = opens_in_window(S3_WORKER_TO_API, upstream, None)
    control_to_queue = opens_in_window(S3_CONTROL_TO_QUEUE, downstream, f"sha256:{queue_plan}")
    require(server_first and worker_to_api and len(server_first | worker_to_api) > 1
            and control_to_queue.difference(server_first | worker_to_api),
            "S3 needs distinct matching signed service opens for the three traffic probes")


def s3_nat_binding(plan, config):
    return {**s2_observation_binding(plan, config), "kind": "hostwright-cluster-nat-direct-probe"}


def s3_nat_endpoint(host, port):
    require(isinstance(host, str), "S3 NAT probe requires the control Mac's private IPv4 address")
    try:
        address = ipaddress.IPv4Address(host)
    except (ValueError, TypeError) as error:
        raise Rejected("S3 NAT probe requires the control Mac's private IPv4 address") from error
    require(any(address in ipaddress.IPv4Network(network) for network in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))
            and type(port) is int and 1 <= port <= 65_535,
            "S3 NAT probe requires a private IPv4 address and valid TCP port")
    return str(address), port


def observe_s3_nat(capture, config, worker, host, port, stage):
    plan = captured_s2_plan(capture, config)
    worker = node_id(worker)
    require(any(row["service"] == "web" and row["nodeUUID"] == worker for row in plan["replicas"])
            and worker in config["workerNodeUUIDs"], "S3 NAT probe must run on the assigned web worker")
    host, port = s3_nat_endpoint(host, port)
    started = time.time_ns() // 1_000_000
    try:
        with socket.create_connection((host, port), timeout=3):
            outcome = "connected"
    except (ConnectionRefusedError, TimeoutError):
        outcome = "blocked"
    require(outcome == ("connected" if stage == "baseline" else "blocked"),
            "S3 NAT direct connection did not match the expected outcome")
    return {**s3_nat_binding(plan, config), "stage": stage, "sourceWorkerUUID": worker,
            "controlAddress": host, "port": port, "outcome": outcome,
            "startedAtMilliseconds": started, "finishedAtMilliseconds": time.time_ns() // 1_000_000}


def validate_s3_nat(documents, probes, plan, config, worker_web, captured):
    binding = s3_nat_binding(plan, config)
    receipts = []
    endpoints = set()
    for stage in S3_NAT_STAGES:
        report = documents[S3_NAT_RECEIPTS[stage]]
        require(isinstance(report, dict) and report.keys() == binding.keys() | {
                    "stage", "sourceWorkerUUID", "controlAddress", "port", "outcome", "startedAtMilliseconds", "finishedAtMilliseconds"}
                and all(report[key] == value for key, value in binding.items()) and report["stage"] == stage
                and isinstance(report["sourceWorkerUUID"], str) and report["sourceWorkerUUID"] in worker_web
                and report["outcome"] == ("connected" if stage == "baseline" else "blocked"),
                "S3 NAT observation differs from the deployed web worker, stage, or direct outcome")
        endpoints.add(s3_nat_endpoint(report["controlAddress"], report["port"]))
        start, finish = report["startedAtMilliseconds"], report["finishedAtMilliseconds"]
        require(type(start) is int and type(finish) is int and 0 < start <= finish < 2**64, "S3 NAT observation has an invalid capture window")
        receipts.append((start, finish))
    require(len(endpoints) == 1, "S3 NAT probes must use the same direct control endpoint")
    host, _ = endpoints.pop()
    worker_routes = [(s3_peer_address(probe["peerAddress"]), probe["port"])
                     for probe in probes if probe["target"] in {"api", "db"}]
    require(all(address != ipaddress.IPv4Address(host) for address, _ in worker_routes),
            "S3 worker service probes must use the project gateway instead of the direct control address")
    # ControlGatewayDNSBindings assigns one shared IPv4 gateway per source project.
    require(len(worker_routes) == 2 and worker_routes[0][0].version == 4
            and worker_routes[0][0] == worker_routes[1][0] and worker_routes[0][1] != worker_routes[1][1],
            "S3 worker service probes must use the same IPv4 project gateway on distinct ports")
    baseline, blocked_before, blocked_after = receipts
    require(captured - WORKER_CLOCK_TOLERANCE_MS <= baseline[0] <= baseline[1] <= blocked_before[0]
            and blocked_before[1] <= min(probe["startedAtMilliseconds"] for probe in probes)
            and max(probe["finishedAtMilliseconds"] for probe in probes) <= blocked_after[0]
            and blocked_after[1] <= captured + 180_000,
            "S3 NAT observations must bracket the current relayed probes")


def s3_peer_address(value):
    try:
        peer = ipaddress.ip_address(value)
    except ValueError as error:
        raise Rejected("S3 probe has an invalid peer address") from error
    if isinstance(peer, ipaddress.IPv6Address) and peer.ipv4_mapped is not None:
        peer = peer.ipv4_mapped
    return peer


def s3_probe_nonce(probe, target, captured, result_key, result):
    require(isinstance(probe, dict) and probe.keys() == {
                "target", "port", "peerAddress", "nonce", result_key, "startedAtMilliseconds", "finishedAtMilliseconds"}
            and probe["target"] == target and type(probe[result_key]) is type(result) and probe[result_key] == result
            and type(probe["port"]) is int and 0 < probe["port"] <= 65_535 and digest(probe["nonce"])
            and isinstance(probe["peerAddress"], str), f"S3 probe does not verify the {target} service by name")
    peer = s3_peer_address(probe["peerAddress"])
    require(not (peer.is_loopback or peer.is_unspecified or peer.is_multicast),
            "S3 probe must connect to a non-loopback unicast peer")
    start, end = probe["startedAtMilliseconds"], probe["finishedAtMilliseconds"]
    require(type(start) is int and type(end) is int and 0 < start <= end < 2**64
            and captured - WORKER_CLOCK_TOLERANCE_MS <= start <= end <= captured + 120_000,
            "S3 probe must follow the current placement observation")
    return probe["nonce"]


def s3_refusal_binding(plan, config):
    return {**s2_observation_binding(plan, config), "kind": "hostwright-cluster-gateway-port-refusal"}


def s3_refused_gateway(diagnostic, plan, config):
    require(isinstance(diagnostic, dict) and diagnostic.keys() == {"kind", "code", "exitCode", "message"}
            and diagnostic["kind"] == "error" and diagnostic["code"] == "HW-DAEMON-103"
            and type(diagnostic["exitCode"]) is int and diagnostic["exitCode"] == 72
            and isinstance(diagnostic["message"], str),
            "S3 gateway port refusal must be the partial-failure daemon diagnostic")
    refused = re.fullmatch(r"Gateway TCP port ([1-9][0-9]{0,4}) on node ([a-f0-9-]{36}) is shared by 'api' and 'db'\.",
                           diagnostic["message"])
    placements = {(replica["service"], replica["replicaIndex"]): replica["nodeUUID"] for replica in plan["replicas"]}
    control = config["controlNodeUUID"]
    require(refused is not None and int(refused[1]) <= 65_535 and refused[2] in config["workerNodeUUIDs"]
            and placements["api", 0] == placements["db", 0] == control
            and refused[2] in {placements["web", 0], placements["web", 1]},
            "S3 gateway port refusal must name api and db sharing a valid TCP port on the web worker")
    return refused[2], int(refused[1])


def read_project_status(hostwright, project, offset):
    return decode(command_output(
        [hostwright, "status", "--cluster", "--project", project, "--from-replica", str(offset), "--json"],
        timeout=45, label="hostwright status --cluster",
    ))


def capture_replica_status(hostwright, plan, scenario):
    pages = []
    offset = 0
    replica_count = len(plan["replicas"])
    for _ in range(replica_count):
        page = read_project_status(hostwright, plan["projectUUID"], offset)
        pages.append(page)
        next_offset = page.get("nextReplicaOffset")
        if next_offset is None:
            break
        require(type(next_offset) is int and offset < next_offset < replica_count, f"{scenario} status pagination did not advance")
        offset = next_offset
    return pages


def captured_s2_plan(capture, config, *, for_cleanup=False):
    documents = []
    for name in (S2_DEPLOYMENT_PREVIEW, S2_DEPLOYMENT):
        with open_regular(capture / "S2" / name) as source:
            _, data = inspect_stream(source, TEXT_LIMIT, (), read=True)
        documents.append(decode(data))
    return deployment_plan(*documents, config, for_cleanup=for_cleanup)


def observe_s3_conflict(hostwright, manifest, conflicting_digest, capture, config):
    require(digest(conflicting_digest) and conflicting_digest != config.get("proofManifestSHA256"),
            "S3 requires a distinct conflicting manifest SHA-256")
    manifest_digest(manifest, "S3 conflicting", conflicting_digest)
    plan = captured_s2_plan(capture, config)
    version = command_output([hostwright, "--version"], timeout=15, label="hostwright --version")
    require(version.decode().strip() == config["verifiedRelease"]["packageVersion"],
            "installed Hostwright version does not match the verified release")
    _, raw = command_result(
        [hostwright, "up", str(manifest.resolve()), "--cluster", "--dry-run", "--json", "--manifest-sha256", conflicting_digest],
        timeout=90, label="S3 conflicting Up preview", exit_codes=(72,), standard_error=True,
    )
    diagnostic = decode(raw)
    s3_refused_gateway(diagnostic, plan, config)
    manifest_digest(manifest, "S3 conflicting", conflicting_digest)
    return {**s3_refusal_binding(plan, config), "manifestSHA256": conflicting_digest, "diagnostic": diagnostic}


def observe_s2(hostwright, manifest, capture, config):
    pin = manifest_digest(manifest, "S2", config.get("proofManifestSHA256"))
    plan = captured_s2_plan(capture, config)
    version = command_output([hostwright, "--version"], timeout=15, label="hostwright --version")
    require(version.decode().strip() == config["verifiedRelease"]["packageVersion"],
            "installed Hostwright version does not match the verified release")
    started = time.time_ns() // 1_000_000
    pages = capture_replica_status(hostwright, plan, "S2")
    finished = time.time_ns() // 1_000_000
    report = {**s2_observation_binding(plan, config), "statusPages": pages,
              "startedAtMilliseconds": started, "finishedAtMilliseconds": finished}
    validate_s2_observation(report, plan, config)
    require(matches_deployment_status(read_project_status(hostwright, plan["projectUUID"], 0), plan),
            "S2 confirmed operation changed while reading replica status")
    manifest_digest(manifest, "S2", pin)
    return report


def restart_observation_binding(plan, config, stage):
    return {"schemaVersion": 1, "kind": "hostwright-cluster-restart-observation", "receiptBinding": config, "stage": stage,
            **{key: plan[key] for key in ("operationUUID", "projectUUID", "clusterPlanSHA256")}}


def validate_restart_observation(report, plan, config, stage, outcomes):
    binding = restart_observation_binding(plan, config, stage)
    require(report.keys() == binding.keys() | {"statusPages"} and all(report[key] == value for key, value in binding.items()),
            "S11 observation does not match the exact operation and restart stage")
    return validate_replica_status_pages(report["statusPages"], plan, outcomes, "S11", require_native_instance=True,
                                         recording_control=rehearsal_control(config))


def read_proof_receipt(path):
    with open_regular(path) as source:
        _, data = inspect_stream(source, TEXT_LIMIT, (), read=True)
    return decode(data)


def read_s11_receipt(capture, name):
    return read_proof_receipt(capture / "S11" / name)


def observe_s11(hostwright, capture, config, stage):
    plan = parse_deployment_preview(read_s11_receipt(capture, S11_PREVIEW), config, "S11")
    receipt = read_s11_receipt(capture, S11_INTERRUPTED if stage == "before" else S11_RECOVERED)
    outcomes = require_deployment_outcomes(receipt, plan, config, "S11")
    require(receipt["disposition"] == ("incomplete" if stage == "before" else "completed")
            and "executed" in outcomes.values(), "S11 stage and operation outcome disagree")
    version = command_output([hostwright, "--version"], timeout=15, label="hostwright --version")
    require(version.decode().strip() == config["verifiedRelease"]["packageVersion"],
            "S11 control CLI differs from the verified release")
    report = {**restart_observation_binding(plan, config, stage), "statusPages": capture_replica_status(hostwright, plan, "S11")}
    validate_restart_observation(report, plan, config, stage, outcomes)
    require(matches_deployment_status(read_project_status(hostwright, plan["projectUUID"], 0), plan),
            "S11 confirmed operation changed while reading replica status")
    return report


def validate_restart(receipt, documents, config):
    require(S11_RECEIPTS <= documents.keys(), "S11 requires the preview, interrupted and recovered receipts, and both status observations")
    checks = receipt["checks"]
    require(checks["exact-operation-resumed"] == S11_RECOVERED and checks["no-duplicates"] == S11_AFTER
            and checks["worker-restarted"] != checks["control-restarted"]
            and all(checks[check] not in S11_RECEIPTS | WORKLOAD_CLEANUP_RECEIPTS for check in ("worker-restarted", "control-restarted")),
            "S11 needs exact recovery, replica status, and separate restart evidence for each daemon")
    plan = parse_deployment_preview(documents[S11_PREVIEW], config, "S11")
    before = require_deployment_outcomes(documents[S11_INTERRUPTED], plan, config, "S11")
    after = require_deployment_outcomes(documents[S11_RECOVERED], plan, config, "S11")
    require("executed" in before.values() and any(status != "executed" for status in before.values())
            and all(status == "executed" for status in after.values()),
            "S11 requires a partly executed operation followed by completion")
    validate_separate_workload_cleanup(documents, plan, config, "S11", config["restartManifestSHA256"])
    require(any(node in receipt["nodeEvidence"] for node in before.keys() & set(config["workerNodeUUIDs"])),
            "S11 restart evidence must include an assigned worker")
    old_samples = validate_restart_observation(documents[S11_BEFORE], plan, config, "before", before)
    new_samples = validate_restart_observation(documents[S11_AFTER], plan, config, "after", after)
    for key, old in old_samples.items():
        if old is None:
            continue
        recovered = new_samples[key]
        require(recovered is not None and recovered[0] > old[0],
                "S11 recovery needs fresh observations of the original running replicas")
        require(recovered[1] == old[1], "S11 replaced a replica that had already started before restart")
    return plan


def drain_status(page, project, service=None, *, recording_control=None):
    require(isinstance(page, dict) and page.get("kind") == "status.cluster.project"
            and reported_uuid(page.get("projectUUID")) == project and reported_uuid(page.get("operationUUID"))
            and page.get("nextReplicaOffset") is None
            and isinstance(page.get("replicas"), list) and len(page["replicas"]) == 1,
            "S9 needs a complete project status page for a single replica")
    replica = page["replicas"][0]
    require(isinstance(replica, dict) and isinstance(replica.get("service"), str)
            and re.fullmatch(r"[a-z0-9][a-z0-9-]{0,62}", replica["service"])
            and (service is None or replica["service"] == service)
            and type(replica.get("index")) is int and replica["index"] == 0
            and reported_uuid(replica.get("nodeUUID")) and reported_uuid(replica.get("placementID"))
            and type(replica.get("assignmentGeneration")) is int and 0 < replica["assignmentGeneration"] < 2**63
            and replica.get("assignmentOutcome") == "executed" and replica.get("observationStatus") == "observed",
            "S9 needs a current executed assignment for the expected replica")
    observation = replica.get("observation")
    require(isinstance(observation, dict) and observation.get("lifecycle") == "running"
            and reported_uuid(observation.get("resourceUUID")) == reported_uuid(replica["placementID"])
            and type(observation.get("observedAtMilliseconds")) is int and 0 < observation["observedAtMilliseconds"] < 2**64,
            "S9 needs a running observation of the exact placement and runtime instance")
    if "appleInstance" in observation:
        require(recording_control and reported_uuid(replica["nodeUUID"]) == recording_control,
                "S9 accepts Apple CLI lifetimes only on the T3 control destination")
        apple_instance(observation, "S9")
    else:
        require(reported_uuid(observation.get("runtimeInstanceUUID")),
                "S9 needs a running observation of the exact placement and runtime instance")
    return replica


def validate_drain(receipt, documents, config):
    require(S9_RECEIPTS <= documents.keys() and receipt["checks"] == {
        "stateless-moved": S9_COMPLETION, "stateful-refusal": S9_QUEUE_REFUSAL, "uncordon": S9_UNCORDON,
    }, "S9 needs the exact drain, queue refusal, and uncordon attachments")
    preview = documents[S9_PREVIEW]
    identity = ("projectUUID", "nodeUUID")
    idle_fields = ("held", "heldForDestination", "statefulServices")
    require(isinstance(preview, dict) and preview.get("kind") == "node.drain.preview"
            and all(preview.get(field) == [] for field in idle_fields)
            and not preview.get("unplannedNodes") and "lostSourceHeartbeatAtMilliseconds" not in preview
            and isinstance(preview.get("destinations"), list) and len(preview["destinations"]) == 1
            and digest(preview.get("drainPlanSHA256")), "S9 needs a single-move fenced drain preview")
    project, source = (reported_uuid(preview.get(key)) for key in identity)
    previous_operation = reported_uuid(preview.get("operationUUID"))
    require(project and previous_operation and source in config["workerNodeUUIDs"] and source in receipt["nodeEvidence"],
            "S9 requires the exact project, operation, and enrolled source worker")
    before = drain_status(documents[S9_BEFORE], project)
    after = drain_status(documents[S9_AFTER], project, before["service"],
                         recording_control=rehearsal_control(config))
    move = preview["destinations"][0]
    require(isinstance(move, dict) and move.keys() == {"source", "destination"},
            "S9 drain preview does not move the original replica")
    source_replica, destination_replica = (move[key] for key in ("source", "destination"))
    fields = {"serviceName", "replicaIndex", "nodeUUID", "epoch"}
    require(all(isinstance(replica, dict) and replica.keys() == fields and replica["serviceName"] == before["service"]
                and type(replica["replicaIndex"]) is int and replica["replicaIndex"] == 0
                and type(replica["epoch"]) is int and 0 < replica["epoch"] < 2**63
                for replica in (source_replica, destination_replica))
            and reported_uuid(source_replica["nodeUUID"]) == source and preview.get("admitted") == [source_replica]
            and destination_replica["epoch"] == source_replica["epoch"] + 1,
            "S9 drain preview does not move the original replica")
    destination = reported_uuid(destination_replica["nodeUUID"])
    stop = preview.get("sourceStop")
    plans = preview.get("destinationPlans")
    plan_fields = {"operationUUID", "assignmentGeneration", "nodePlanSHA256"}
    require(isinstance(stop, dict) and stop.keys() == plan_fields and isinstance(plans, list) and len(plans) == 1
            and isinstance(plans[0], dict) and plans[0].keys() == plan_fields | {"nodeUUID"}
            and all(reported_uuid(plan["operationUUID"]) and digest(plan["nodePlanSHA256"])
                    and type(plan["assignmentGeneration"]) is int and 0 < plan["assignmentGeneration"] < 2**63
                    for plan in (stop, plans[0])) and reported_uuid(plans[0]["nodeUUID"]) == destination,
            "S9 needs the previewed stop and destination plans")
    destination_operation = reported_uuid(plans[0]["operationUUID"])
    require(destination in {config["controlNodeUUID"], *config["workerNodeUUIDs"]} and destination != source
            and {config["controlNodeUUID"], destination} <= receipt["nodeEvidence"].keys()
            and reported_uuid(before["nodeUUID"]) == source and reported_uuid(after["nodeUUID"]) == destination
            and reported_uuid(before["placementID"]) == s2_placement_id(project, before["service"], 0, source, source_replica["epoch"])
            and reported_uuid(after["placementID"]) == s2_placement_id(project, after["service"], 0, destination, destination_replica["epoch"])
            and reported_uuid(documents[S9_BEFORE]["operationUUID"]) == previous_operation
            and len({previous_operation, reported_uuid(stop["operationUUID"]), destination_operation}) == 3
            and reported_uuid(documents[S9_AFTER]["operationUUID"]) == destination_operation
            and after["assignmentGeneration"] == plans[0]["assignmentGeneration"]
            and ("appleInstance" in after["observation"] or
                 reported_uuid(before["observation"]["runtimeInstanceUUID"]) != reported_uuid(after["observation"]["runtimeInstanceUUID"])),
            "S9 running placement did not move from the source to the previewed destination")
    completion = documents[S9_COMPLETION]
    require(isinstance(completion, dict) and completion.get("kind") == "node.drain"
            and all(reported_uuid(completion.get(key)) == reported_uuid(preview[key]) for key in identity)
            and completion.get("drainPlanSHA256") == preview["drainPlanSHA256"],
            "S9 confirmed drain does not match the preview")
    started = completion.get("destinationsStarted")
    require(completion.get("sourceStopped") is True and isinstance(started, list) and len(started) == 1
            and reported_uuid(started[0]) == destination and type(completion.get("remainingSourceReplicas")) is int
            and completion["remainingSourceReplicas"] == 0,
            "S9 confirmed drain did not execute the source stop and destination assignment")

    queue_before = documents[S9_QUEUE_BEFORE]
    queue_after = documents[S9_QUEUE_AFTER]
    queue_project = reported_uuid(queue_before.get("projectUUID")) if isinstance(queue_before, dict) else None
    require(queue_project and queue_project != project, "S9 needs a separate stateful queue project")
    old = drain_status(queue_before, queue_project, "queue")
    current = drain_status(queue_after, queue_project, "queue")
    require(reported_uuid(queue_before["operationUUID"]) == reported_uuid(queue_after["operationUUID"])
            and reported_uuid(old["nodeUUID"]) == reported_uuid(current["nodeUUID"]) == source
            and reported_uuid(old["placementID"]) == reported_uuid(current["placementID"])
            and old["assignmentGeneration"] == current["assignmentGeneration"]
            and reported_uuid(old["observation"]["runtimeInstanceUUID"]) == reported_uuid(current["observation"]["runtimeInstanceUUID"])
            and old["observation"]["observedAtMilliseconds"] < current["observation"]["observedAtMilliseconds"],
            "S9 stateful queue did not retain its original running assignment")
    refusal = documents[S9_QUEUE_REFUSAL]
    require(isinstance(refusal, dict) and refusal.get("kind") == "node.drain.preview"
            and reported_uuid(refusal.get("projectUUID")) == queue_project and reported_uuid(refusal.get("nodeUUID")) == source
            and reported_uuid(refusal.get("operationUUID")) == reported_uuid(queue_before["operationUUID"])
            and refusal.get("statefulServices") == ["queue"]
            and all(refusal.get(field) == [] for field in ("admitted", "held", "heldForDestination", "destinations", "destinationPlans"))
            and "drainPlanSHA256" not in refusal and "sourceStop" not in refusal,
            "S9 needs the queue-specific stateful drain refusal")
    uncordon = documents[S9_UNCORDON]
    require(isinstance(uncordon, dict) and uncordon.keys() == {"kind", "nodeUUID", "cordoned"}
            and uncordon["kind"] == "node.uncordon" and uncordon["nodeUUID"] == source and uncordon["cordoned"] is False,
            "S9 needs successful uncordon of the same worker")
    scheduling = placement_dry_run(documents[S9_SCHEDULING], config)
    require(scheduling["projectUUID"] not in {project, queue_project}
            and any(replica["nodeUUID"] == source for replica in scheduling["replicas"]),
            "S9 needs a fresh scheduling preview using the uncordoned worker")


def s12_container_identifier(value):
    return isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}", value) is not None


def s12_container_start(value):
    return isinstance(value, str) and re.fullmatch(
        r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?Z", value) is not None


def observe_s12_inventory(project, worker, owned, unrelated, stage, config):
    project = reported_uuid(project)
    require(project and worker in config["workerNodeUUIDs"] and stage in S12_INVENTORY
            and s12_container_identifier(owned) and s12_container_identifier(unrelated) and owned != unrelated,
            "S12 needs the proof project, enrolled worker and two distinct native container identifiers")
    started = time.time_ns() // 1_000_000
    data = command_output(["container", "list", "--all", "--format", "json"],
                          timeout=15, label="Apple container inventory")
    rows = json.loads(data, object_pairs_hook=unique_fields, parse_constant=reject_constant)
    require(isinstance(rows, list), "S12 native inventory is invalid")
    finished = time.time_ns() // 1_000_000
    seen = set()
    project_rows = []
    retained = None
    for row in rows:
        identifier = row.get("id") if isinstance(row, dict) else None
        configuration = row.get("configuration") if isinstance(row, dict) else None
        labels = configuration.get("labels") if isinstance(configuration, dict) else None
        require(s12_container_identifier(identifier) and identifier not in seen and isinstance(labels, dict),
                "S12 native inventory has invalid or duplicate identities")
        seen.add(identifier)
        if labels.get("dev.hostwright.project-uuid") == project:
            project_rows.append(identifier)
        if identifier not in (owned, unrelated):
            continue
        status = row.get("status")
        if identifier == owned:
            if stage == "before":
                require(labels.get("dev.hostwright.managed") == "true"
                        and labels.get("dev.hostwright.provider-id") == "apple-container-cli" and isinstance(status, dict)
                        and status.get("state") == "running", "S12 owned reset target must be running before removal")
        else:
            instance_start = status.get("startedDate") if isinstance(status, dict) else None
            require(s12_container_start(instance_start) and status.get("state") == "running"
                    and not any(key.startswith("dev.hostwright.") for key in labels),
                    "S12 unrelated native workload must be running with no Hostwright ownership")
            retained = {"id": identifier, "startedAt": instance_start}
    require(retained is not None, "S12 unrelated native workload was not found")
    if stage == "before":
        require(project_rows == [owned], "S12 needs exactly one running owned reset target")
    else:
        require(owned not in seen and not project_rows, "S12 reset target or another container for the proof project still exists")
    return {"schemaVersion": 1, "kind": "hostwright-s12-reset-inventory", "receiptBinding": config,
            "stage": stage, "workerNodeUUID": worker, "projectUUID": project, "ownedContainerID": owned,
            "ownedContainerPresent": stage == "before", "unrelatedContainer": retained,
            "startedAtMilliseconds": started, "finishedAtMilliseconds": finished}


def validate_s12_inventory(documents, worker, revoked_at, config):
    observations = {}
    for stage, name in S12_INVENTORY.items():
        observation = documents.get(name)
        require(isinstance(observation, dict) and type(observation.get("schemaVersion")) is int
                and observation["schemaVersion"] == 1 and observation.get("kind") == "hostwright-s12-reset-inventory"
                and observation.get("receiptBinding") == config and observation.get("stage") == stage
                and observation.get("workerNodeUUID") == worker and reported_uuid(observation.get("projectUUID"))
                and s12_container_identifier(observation.get("ownedContainerID"))
                and observation.get("ownedContainerPresent") is (stage == "before"),
                f"S12 needs the {stage} native inventory bound to this worker and proof project")
        unrelated = observation.get("unrelatedContainer")
        require(isinstance(unrelated, dict) and unrelated.keys() == {"id", "startedAt"}
                and s12_container_identifier(unrelated["id"]) and unrelated["id"] != observation["ownedContainerID"]
                and s12_container_start(unrelated["startedAt"]), "S12 needs an unrelated running native workload")
        started, finished = observation.get("startedAtMilliseconds"), observation.get("finishedAtMilliseconds")
        require(type(started) is int and type(finished) is int and 0 < started <= finished < 2**63
                and finished - started <= 20_000, "S12 native inventory needs a bounded capture window")
        observations[stage] = observation
    before, after = (observations[stage] for stage in S12_INVENTORY)
    require(all(before[key] == after[key] for key in ("projectUUID", "ownedContainerID", "unrelatedContainer")),
            "S12 reset must retain the same running unrelated container instance and observe the same owned target")
    before_end, after_start = before["finishedAtMilliseconds"], after["startedAtMilliseconds"]
    skew = WORKER_CLOCK_TOLERANCE_MS
    require(before_end < after_start and before_end <= revoked_at + skew and after_start >= revoked_at - skew,
            "S12 native inventories must bracket the worker revocation")


def validate_removal_and_reset(receipt, documents, config):
    require(S12_RECEIPTS <= documents.keys(), "S12 requires node remove, reset preview and reset completion JSON")
    checks = receipt["checks"]
    inventories = set(S12_INVENTORY.values())
    verify_inventory = config["mode"] == "live" or bool(inventories & documents.keys())
    require(checks["credentials-revoked"] == S12_REMOVAL
            and all(checks[check] not in S12_RECEIPTS | inventories
                    for check in ("active-stream-closed", "reconnect-refused")),
            "S12 requires separate observations of stream closure, reconnect refusal and scoped cleanup")
    if verify_inventory:
        require(checks["owned-only-reset"] == S12_INVENTORY["after"],
                "S12 owned-only reset must reference the after-reset native inventory")
    else:
        require(checks["owned-only-reset"] not in S12_RECEIPTS, "S12 rehearsal needs a separate scoped cleanup observation")

    removal = documents[S12_REMOVAL]
    revocation_fields = {"kind", "condition", "nodeUUID", "clusterOperationUUID", "membershipEpoch", "revokedAtMilliseconds"}
    require(revocation_fields <= removal.keys()
            and removal["kind"] == "node.remove" and removal["condition"] == "Revoked"
            and removal["nodeUUID"] in config["workerNodeUUIDs"]
            and type(removal["membershipEpoch"]) is int and 2 <= removal["membershipEpoch"] < 2**63
            and type(removal["revokedAtMilliseconds"]) is int and 0 < removal["revokedAtMilliseconds"] < 2**63,
            "S12 removal must record a revocation of an enrolled worker")
    delivery_fields = removal.keys() - revocation_fields
    if delivery_fields:
        delivery = removal.get("cleanupDelivery")
        acknowledged_at = removal.get("cleanupAcknowledgedAtMilliseconds")
        require(
            (delivery == "unverified" and delivery_fields == {"cleanupDelivery"})
            or (delivery == "staged" and delivery_fields == {"cleanupDelivery", "cleanupAcknowledgedAtMilliseconds"}
                and type(acknowledged_at) is int and removal["revokedAtMilliseconds"] <= acknowledged_at < 2**63),
            "S12 removal cleanup delivery metadata is invalid",
        )
    try:
        node_id(removal["clusterOperationUUID"])
    except ValueError as error:
        raise Rejected("S12 removal operation UUID is invalid") from error
    worker = removal["nodeUUID"]
    require({config["controlNodeUUID"], worker} <= receipt["nodeEvidence"].keys(),
            "S12 requires node evidence from the control and revoked worker")

    preview = documents[S12_RESET_PREVIEW]
    require(preview.keys() == {"kind", "disposition", "nodeUUID", "planSHA256", "targets"}
            and preview["kind"] == "node.reset" and preview["disposition"] == "preview" and preview["nodeUUID"] == worker
            and digest(preview["planSHA256"]) and type(preview["targets"]) is int and 1 <= preview["targets"] < 2**63,
            "S12 reset preview must identify the revoked worker and an exact plan with at least one owned cleanup target")
    require(documents[S12_RESET_COMPLETION] == {
        "kind": "node.reset", "disposition": "completed", "nodeUUID": worker, "planSHA256": preview["planSHA256"],
    }, "S12 reset must complete the exact previewed worker plan")
    if verify_inventory:
        validate_s12_inventory(documents, worker, removal["revokedAtMilliseconds"], config)


def enrollment_roster(report, config):
    expected = {config["controlNodeUUID"]: "control", **dict.fromkeys(config["workerNodeUUIDs"], "worker")}
    require(isinstance(report, dict) and report.get("kind") == "node.list" and report.get("nextName") is None
            and isinstance(report.get("nodes"), list) and len(report["nodes"]) == len(expected),
            "S13 requires a complete enrolled roster")
    roster = {}
    for row in report["nodes"]:
        require(isinstance(row, dict), "S13 has an invalid roster entry")
        node = reported_uuid(row.get("nodeUUID"))
        revoked = row.get("revokedAtMilliseconds")
        condition = row.get("condition")
        reauthorization = row.get("requiresReauthorization")
        require(node in expected and node not in roster and expected[node] == row.get("role")
                and type(reauthorization) is bool
                and ((revoked is None and condition in ("Ready", "NotReady", "Unknown") and reauthorization is False)
                     or (expected[node] == "worker" and condition == "Revoked"
                         and type(revoked) is int and 0 < revoked < 2**63)),
                "S13 roster contains an unexpected node or authorization state")
        roster[node] = (revoked, reauthorization)
    return roster


def validate_enrollment_refusals(receipt, documents, members, config):
    require(receipt["checks"] == S13_REFUSALS, "S13 requires separate refusal captures for all four checks")
    captures = [members[f"S13/{name}"]["sha256"] for name in S13_REFUSALS.values()]
    require(len(set(captures)) == len(captures), "S13 refusal captures must have distinct contents")
    require(S13_ROSTERS <= documents.keys(), "S13 requires before and after enrollment rosters")
    before = enrollment_roster(documents["roster-before.json"], config)
    after = enrollment_roster(documents["roster-after.json"], config)
    require(before == after, "S13 attempts changed the roster authorization state")
    revoked = [(node, stamp) for node, (stamp, _) in before.items() if stamp is not None]
    require(len(revoked) == 1 and {config["controlNodeUUID"], revoked[0][0]} <= receipt["nodeEvidence"].keys(),
            "S13 requires evidence from the control and the exact revoked worker")
    node, timestamp = revoked[0]
    return {"nodeUUID": node, "revokedAtMilliseconds": timestamp}


def s8_status(page, plan, placements):
    require(isinstance(page, dict) and page.get("kind") == "status.cluster.project"
            and reported_uuid(page.get("projectUUID")) == plan["projectUUID"]
            and reported_uuid(page.get("operationUUID")) == plan["operationUUID"]
            and page.get("nextReplicaOffset") is None
            and isinstance(page.get("replicas"), list) and len(page["replicas"]) == 2,
            "S8 requires a complete project status page for the exact operation")
    samples = {}
    for row in page["replicas"]:
        require(isinstance(row, dict) and row.get("service") == "web" and type(row.get("index")) is int
                and row["index"] in placements and row["index"] not in samples, "S8 requires both exact web replicas")
        index = row["index"]
        placement = placements[index]
        node = placement["nodeUUID"]
        sample = row.get("observation")
        require(reported_uuid(row.get("nodeUUID")) == node
                and reported_uuid(row.get("placementID")) == s2_placement_id(plan["projectUUID"], "web", index, node, placement["epoch"])
                and type(row.get("assignmentGeneration")) is int and row["assignmentGeneration"] == placement["generation"]
                and row.get("assignmentOutcome") == "executed",
                "S8 status differs from the confirmed placement or assignment generation")
        if sample is None:
            require(row.get("observationStatus") == "unavailable", "S8 status has inconsistent observation details")
            samples[index] = (None, None, False, None, None)
            continue
        require(isinstance(sample, dict) and row.get("observationStatus") == "observed"
                and type(sample.get("observedAtMilliseconds")) is int and 0 < sample["observedAtMilliseconds"] < 2**64,
                "S8 needs timestamped runtime observations")
        lifecycle = sample.get("lifecycle")
        resource = reported_uuid(sample.get("resourceUUID"))
        instance = reported_uuid(sample.get("runtimeInstanceUUID"))
        require(resource is not None and instance is not None and resource != instance,
                "S8 needs the exact native instance for each observed replica")
        healthy = (lifecycle == "running" and sample.get("readiness") in ("native-health", "configured-probe")
                   and has_replica_readiness(sample))
        samples[index] = (resource, sample["observedAtMilliseconds"], healthy, lifecycle, instance)
    return samples


def require_s8_placement(plan):
    replicas = plan["replicas"]
    require(len(replicas) == 2 and {(row["service"], row["replicaIndex"]) for row in replicas} == {("web", 0), ("web", 1)}
            and len({row["nodeUUID"] for row in replicas}) == 2,
            "S8 requires two web replicas on distinct enrolled nodes")


def s8_target(preview):
    wave = preview.get("wave")
    workers = wave.get("workers") if isinstance(wave, dict) else None
    require(isinstance(workers, list) and len(workers) == 1 and isinstance(workers[0], dict) and wave.get("status") == "planned",
            "S8 each wave must target exactly one node")
    targets = workers[0].get("replicas")
    require(isinstance(targets, list) and len(targets) == 1 and isinstance(targets[0], dict),
            "S8 each wave must target exactly one replica")
    target = targets[0]
    return workers, target


def confirm_s8_wave(arguments, preview, plan, placement_id):
    # The daemon returns both held and expired approvals on stdout with exit 72.
    code, output = command_result(arguments, timeout=315, label="S8 wave confirmation", exit_codes=(0, 72))
    invalid = "S8 wave confirmation did not match the approved wave"
    try:
        result = decode(output)
        require(result.get("kind") == "cluster.update.wave-result"
                and reported_uuid(result.get("projectUUID")) == plan["projectUUID"]
                and reported_uuid(result.get("baseOperationUUID")) == plan["operationUUID"]
                and result.get("confirmationPlanSHA256") == preview["confirmationPlanSHA256"], invalid)
        completed, pending = result.get("completedPlacementIDs"), result.get("pendingPlacementIDs")
        require(isinstance(completed, list) and isinstance(pending, list) and len(completed) + len(pending) <= 1, invalid)
        done = [reported_uuid(value) for value in completed]
        remaining = [reported_uuid(value) for value in pending]
    except (ValueError, RecursionError):
        raise Rejected(invalid) from None
    if code == 72:
        if result.get("status") == "held" and not done and remaining == [placement_id]:
            raise Rejected("S8 wave held (exit 72). Preserve the approval and inspect the pending replica before recovery.")
        if result.get("status") == "expiredUnopened" and not done and not remaining:
            raise Rejected("S8 approval expired before execution (exit 72). Review a fresh wave preview.")
        raise Rejected(invalid)
    require(result.get("status") == "completed" and done == [placement_id] and not remaining, invalid)
    return result


def validate_rolling_update(receipt, report, config):
    checks = receipt.get("checks")
    require(isinstance(checks, dict) and checks == dict.fromkeys(CHECKS["S8"], S8_ROLLOUT) and isinstance(report, dict),
            "S8 needs the rollout observation for both checks")
    require(report.keys() == {"schemaVersion", "receiptBinding", "deploymentPreview", "deployment", "before", "waves", "finalPreview"}
            and type(report["schemaVersion"]) is int and report["schemaVersion"] == 1 and report["receiptBinding"] == config,
            "S8 rollout observation does not match the evidence format or release binding")
    require(isinstance(report["deploymentPreview"], dict) and isinstance(report["deployment"], dict),
            "S8 needs the deployment preview and completion receipts")
    plan = parse_deployment_preview(report["deploymentPreview"], config, "S8")
    outcomes = require_deployment_outcomes(report["deployment"], plan, config, "S8")
    require_s8_placement(plan)
    require(len(outcomes) == 2 and all(status == "executed" for status in outcomes.values())
            and isinstance(receipt.get("nodeEvidence"), dict) and outcomes.keys() <= receipt["nodeEvidence"].keys(),
            "S8 requires a completed two-replica web deployment and ledger evidence on both assigned nodes")
    generations = {row["nodeUUID"]: row["assignmentGeneration"] for row in plan["nodePlans"]}
    placements = {row["replicaIndex"]: {"serviceName": "web", "replicaIndex": row["replicaIndex"],
                                      "nodeUUID": row["nodeUUID"], "epoch": row["epoch"],
                                      "generation": generations[row["nodeUUID"]]} for row in plan["replicas"]}
    before = s8_status(report["before"], plan, placements)
    for index, (resource, _, healthy, _, _) in before.items():
        row = placements[index]
        require(healthy and resource == s2_placement_id(plan["projectUUID"], "web", index, row["nodeUUID"], row["epoch"]),
                "S8 baseline must show both original replicas healthy")
    waves = report["waves"]
    require(isinstance(waves, list) and len(waves) == 2, "S8 needs two single-replica waves to preserve one available web replica")
    approvals = set()
    used_resources = {sample[0] for sample in before.values()}
    used_instances = {sample[4] for sample in before.values()}
    require(len(used_instances) == len(before), "S8 baseline must show distinct native instances")
    promoted = set()
    desired = None
    minimum_available = None
    captured_manifests = set()
    for captured in waves:
        required = {"preview", "confirmation", "during", "after"}
        require(isinstance(captured, dict) and required <= captured.keys() <= required | {"manifestSHA256"},
                "S8 wave needs its preview, confirmation, and runtime observations")
        manifest_bytes = captured.get("manifestSHA256")
        if "manifestSHA256" in captured or "rolloutBaseManifestSHA256" in config:
            require(digest(manifest_bytes) and manifest_bytes != config.get("rolloutBaseManifestSHA256"),
                    "S8 wave needs the approved rollout manifest SHA-256")
        captured_manifests.add(manifest_bytes)
        require(len(captured_manifests) == 1, "S8 waves must use the same approved rollout manifest")
        preview, confirmation = captured["preview"], captured["confirmation"]
        require(isinstance(preview, dict) and isinstance(confirmation, dict), "S8 needs wave CLI receipts")
        approval = preview.get("confirmationPlanSHA256")
        manifest = preview.get("desiredManifestSHA256")
        require(preview.get("kind") == "cluster.update.wave-preview"
                and reported_uuid(preview.get("projectUUID")) == plan["projectUUID"]
                and reported_uuid(preview.get("baseOperationUUID")) == plan["operationUUID"]
                and preview.get("baseClusterPlanSHA256") == plan["clusterPlanSHA256"]
                and digest(approval) and approval not in approvals
                and digest(manifest) and (desired is None or manifest == desired),
                "S8 wave preview must bind a unique approval to the original plan and desired revision")
        approvals.add(approval)
        desired = manifest

        workers, target = s8_target(preview)
        reported_floor = target.get("minimumAvailable")
        require(type(reported_floor) is int and 1 <= reported_floor <= len(placements)
                and (minimum_available is None or reported_floor == minimum_available),
                "S8 preview requires the same positive availability floor in every wave")
        minimum_available = reported_floor
        placement = target.get("placement")
        require(isinstance(placement, dict) and type(placement.get("replicaIndex")) is int
                and placement["replicaIndex"] in placements and placement["replicaIndex"] not in promoted,
                "S8 must roll each web replica once")
        index = placement["replicaIndex"]
        peer = 1 - index
        expected = {key: value for key, value in placements[index].items() if key != "generation"}
        require(type(placement.get("epoch")) is int and {**placement, "nodeUUID": reported_uuid(placement.get("nodeUUID"))} == expected
                and reported_uuid(workers[0].get("nodeUUID")) == expected["nodeUUID"]
                and reported_uuid(target.get("observedResourceUUID")) == before[index][0]
                and digest(target.get("workerPlanSHA256")),
                "S8 preview targets a different placement or predecessor")
        replacement = reported_uuid(target.get("replacementResourceUUID"))
        placement_id = s2_placement_id(plan["projectUUID"], "web", index, expected["nodeUUID"], expected["epoch"])
        require(replacement is not None and replacement not in used_resources,
                "S8 preview must name a new replacement resource")
        require(confirmation.get("kind") == "cluster.update.wave-result"
                and reported_uuid(confirmation.get("projectUUID")) == plan["projectUUID"]
                and reported_uuid(confirmation.get("baseOperationUUID")) == plan["operationUUID"]
                and confirmation.get("confirmationPlanSHA256") == approval and confirmation.get("status") == "completed"
                and isinstance(confirmation.get("completedPlacementIDs"), list)
                and [reported_uuid(value) for value in confirmation["completedPlacementIDs"]] == [placement_id]
                and confirmation.get("pendingPlacementIDs") == [],
                "S8 confirmation must complete the exact preview with no pending placements")

        samples = captured["during"]
        require(isinstance(samples, list) and 1 <= len(samples) <= 256, "S8 needs bounded status observations during each wave")
        peer_time = before[peer][1]
        last_stop = before[index][1]
        for page in samples:
            current = s8_status(page, plan, placements)
            resource, observed_at, healthy, _, instance = current[peer]
            require(healthy and resource == before[peer][0] and instance == before[peer][4] and observed_at > peer_time,
                    "S8 disruption budget requires a fresh healthy observation of the untouched replica in every sample")
            require(sum(sample[2] for sample in current.values()) >= minimum_available,
                    "S8 observations cross the preview's availability floor")
            peer_time = observed_at
            resource, observed_at, _, lifecycle, instance = current[index]
            if resource == before[index][0] and instance == before[index][4] and lifecycle == "stopped":
                last_stop = max(last_stop, observed_at)
        require(last_stop > before[index][1], "S8 needs an observation of the exact predecessor stopped during each wave")

        after = s8_status(captured["after"], plan, placements)
        require(all(resource and healthy and observed_at > before[key][1]
                    for key, (resource, observed_at, healthy, _, _) in after.items())
                and after[peer][0] == before[peer][0] and after[peer][4] == before[peer][4] and after[peer][1] > peer_time
                and after[index][0] == replacement and after[index][4] not in used_instances and after[index][1] > last_stop,
                "S8 needs fresh healthy replicas after each wave, with only the approved target replaced")
        before = after
        used_resources.add(after[index][0])
        used_instances.add(after[index][4])
        promoted.add(index)
    final = report["finalPreview"]
    require(isinstance(final, dict) and final.get("kind") == "cluster.update.wave-preview"
            and reported_uuid(final.get("projectUUID")) == plan["projectUUID"]
            and reported_uuid(final.get("baseOperationUUID")) == plan["operationUUID"]
            and final.get("baseClusterPlanSHA256") == plan["clusterPlanSHA256"]
            and final.get("desiredManifestSHA256") == desired and final.get("confirmationPlanSHA256") is None
            and final.get("wave") == {"status": "unchanged", "workers": [], "held": []},
            "S8 final preview must show no remaining wave for the exact desired revision")
    return plan


def read_s8_capture(capture, name):
    with open_regular(capture / name) as source:
        _, data = inspect_stream(source, TEXT_LIMIT, (), read=True)
    return data


def capture_s8_wave(hostwright, manifest, capture, config, approval, approved_manifest):
    require(digest(approval), "S8 requires the approved wave SHA-256")
    require(digest(approved_manifest), "S8 requires the approved rollout manifest SHA-256")
    deployment = decode(read_s8_capture(capture, "deployment-preview.json"))
    plan = parse_deployment_preview(deployment, config, "S8")
    completed = decode(read_s8_capture(capture, "deployment-completed.json"))
    outcomes = require_deployment_outcomes(completed, plan, config, "S8")
    require_s8_placement(plan)
    require(len(outcomes) == 2 and set(outcomes.values()) == {"executed"},
            "S8 capture requires both web replicas to be deployed")

    hostwright = verified_control_cli(hostwright, config)
    manifest_digest(manifest, "S8 rollout", approved_manifest)
    update = [hostwright, "update", str(manifest), "--cluster", "--parallelism", "1", "--json",
              "--manifest-sha256", approved_manifest]
    preview = decode(command_output([*update, "--dry-run"], timeout=45, label="S8 wave preview"))
    require(preview.get("kind") == "cluster.update.wave-preview"
            and reported_uuid(preview.get("projectUUID")) == plan["projectUUID"]
            and reported_uuid(preview.get("baseOperationUUID")) == plan["operationUUID"]
            and preview.get("baseClusterPlanSHA256") == plan["clusterPlanSHA256"]
            and preview.get("confirmationPlanSHA256") == approval,
            "S8 live preview differs from the approved wave or captured deployment")

    workers, target = s8_target(preview)
    placement = target.get("placement")
    require(isinstance(placement, dict) and type(placement.get("replicaIndex")) is int
            and type(placement.get("epoch")) is int and placement.get("serviceName") == "web",
            "S8 preview needs an exact web placement")
    node = reported_uuid(placement.get("nodeUUID"))
    index = placement["replicaIndex"]
    require(node == reported_uuid(workers[0].get("nodeUUID"))
            and any(r["service"] == "web" and r["replicaIndex"] == index and r["nodeUUID"] == node
                    and r["epoch"] == placement["epoch"] for r in plan["replicas"]),
            "S8 preview differs from the deployed placement")
    placement_id = s2_placement_id(plan["projectUUID"], "web", index, node, placement["epoch"])
    require(reported_uuid(target.get("observedResourceUUID")) == placement_id,
            "S8 preview differs from the deployed predecessor")

    def status():
        page = read_project_status(hostwright, plan["projectUUID"], 0)
        require(matches_deployment_status(page, plan) and page.get("nextReplicaOffset") is None,
                "S8 project status differs from the captured deployment")
        return page

    def confirm():
        verified_control_cli(hostwright, config)
        manifest_digest(manifest, "S8 rollout", approved_manifest)
        return confirm_s8_wave([*update, "--confirm-plan", approval], preview, plan, placement_id)

    samples = []
    with ThreadPoolExecutor(max_workers=1) as executor:
        result = executor.submit(confirm)
        while len(samples) < 256 and not result.done():
            try:
                page = status()
            except Rejected:
                if result.done():
                    break
                raise
            if result.done():
                break
            samples.append(page)
            time.sleep(0.1)
        confirmation = result.result()
    require(samples, "S8 wave completed without an in-flight status sample")
    after = status()
    verified_control_cli(hostwright, config)
    manifest_digest(manifest, "S8 rollout", approved_manifest)
    output = encoded({"preview": preview, "confirmation": confirmation, "during": samples, "after": after,
                      "manifestSHA256": approved_manifest})
    require(len(output) <= TEXT_LIMIT, "S8 wave capture exceeds the evidence size limit")
    return output


def assemble_s8(capture, tier):
    def read(name):
        return read_s8_capture(capture, name)

    preview = decode(read("deployment-preview.json"))
    config = preview.get("receiptBinding")
    require(isinstance(config, dict) and config.get("tier") == tier and config.get("mode") == TIER_MODES[tier],
            "S8 deployment preview does not match the requested tier")
    receipt = decode(read("scenario.json"))
    require(receipt.get("outcome") == "passed" and receipt.get("receiptBinding") == {"scenarioID": "S8", **config},
            "S8 assembly requires a passing scenario receipt for the captured deployment")
    waves = []
    for wave_number in (1, 2):
        prefix = f"wave-{wave_number}"
        try:
            captured = read(f"{prefix}.json")
        except FileNotFoundError:
            pass
        else:
            waves.append(decode(captured))
            continue
        samples = read(f"{prefix}-during.jsonl").splitlines()
        require(1 <= len(samples) <= 256, "S8 needs 1 through 256 project status samples per wave")
        waves.append({
            "preview": decode(read(f"{prefix}-preview.json")),
            "confirmation": decode(read(f"{prefix}-confirmation.json")),
            "during": [decode(sample) for sample in samples],
            "after": decode(read(f"{prefix}-after.json")),
        })
    report = {
        "schemaVersion": 1,
        "receiptBinding": config,
        "deploymentPreview": preview,
        "deployment": decode(read("deployment-completed.json")),
        "before": decode(read("before.json")),
        "waves": waves,
        "finalPreview": decode(read("final-preview.json")),
    }
    validate_rolling_update(receipt, report, config)
    output = encoded(report)
    require(len(output) <= TEXT_LIMIT, "S8 rollout observation exceeds the evidence attachment size limit")
    return output


def audit_export_records(document, head_sha256, scenario):
    require(isinstance(document, dict) and document.get("schemaVersion") == 1, f"{scenario} needs a versioned audit export")
    verification = document.get("verification")
    require(isinstance(verification, dict) and verification.get("health") == "healthy", f"{scenario} needs a healthy audit export")
    head = verification.get("databaseHead")
    require(isinstance(head, dict) and head == verification.get("externalHead")
            and head.get("segmentDigest") == f"sha256:{head_sha256}", f"{scenario} audit head differs from the receipt")
    exports = document.get("records")
    require(isinstance(exports, list) and verification.get("recordCount") == len(exports), f"{scenario} audit record count differs")
    require(all(isinstance(export, dict) and isinstance(export.get("record"), dict) for export in exports),
            f"{scenario} audit record is malformed")
    return [export["record"] for export in exports]


def verify_signed_audit(audit_tool, data, scenario):
    with tempfile.TemporaryDirectory(prefix="hostwright-proof-audit-") as directory:
        path = Path(directory) / "audit.json"
        path.write_bytes(data)
        report = decode(command_output([audit_tool, "verify-audit-export", "--input", str(path)],
                                       timeout=30, label=f"{scenario} signed audit verification"))
    verification = decode(data)["verification"]
    require(report.get("health") == "healthy" and all(report.get(key) == verification.get(key)
            for key in ("databaseHead", "externalHead", "recordCount", "segmentCount", "retainedCheckpointCount")),
            f"{scenario} signed audit verification differs from the captured export")


def capture_audit_export(control_tool, socket_path):
    require(socket_path.is_absolute(), "audit capture requires the absolute local daemon socket path")
    request_id = str(uuid.uuid4())
    with tempfile.TemporaryFile() as request:
        request.write(encoded({"apiVersion": 2, "protocolRevision": "2.1", "requestID": request_id,
                               "operation": "audit.export", "timeoutMilliseconds": 30_000}))
        request.seek(0)
        _, data = command_result([control_tool, "--socket", str(socket_path)], timeout=35,
                                 label="hostwright-control audit export", exit_codes=(0,), stdin=request)
    response = decode(data)
    require(response.get("apiVersion") == 2 and response.get("requestID") == request_id
            and response.get("status") == response.get("reasonCode") == "completed" and response.get("error") is None,
            "the local daemon did not return a completed response for the audit export request")
    result = response.get("result")
    require(isinstance(result, dict) and result.get("encoding") == "base64" and isinstance(result.get("payload"), str),
            "the local daemon returned an invalid audit export envelope")
    try:
        exported = base64.b64decode(result["payload"], validate=True)
    except ValueError as error:
        raise Rejected("the local daemon returned invalid audit export bytes") from error
    require(0 < len(exported) <= TEXT_LIMIT and base64.b64encode(exported).decode("ascii") == result["payload"],
            "the local daemon returned invalid audit export bytes")
    document = decode(exported)
    require(isinstance(document.get("verification"), dict) and document["verification"].get("health") == "healthy",
            "the local daemon returned an unhealthy audit export")
    return exported


def s7_audit_records(audit, request, assignment, target, phases, operation):
    records = [record for record in audit if record.get("requestID") == request]
    require([record.get("outcome") for record in records] == list(phases),
            f"S7 audit phases do not match the {operation} request")
    require(all(record.get("action") == "operation" and record.get("reasonCode") == f"cluster.{operation}.{phase}"
                and record.get("operationRef") == assignment and record.get("target") == target
                and isinstance(record.get("payloadDigest"), str) and record["payloadDigest"].startswith("sha256:")
                and digest(record["payloadDigest"][7:])
                and isinstance(record.get("planRef"), str) and record["planRef"].startswith("sha256:")
                and digest(record["planRef"][7:])
                for record, phase in zip(records, phases)), f"S7 audit record differs from the {operation} request")
    return {(record["payloadDigest"], record["planRef"]) for record in records}


def validate_s7_assignment_event(event, worker, operation):
    required = ("id", "message", "payloadJSONRedacted", "severity", "source", "timestamp", "type")
    optional = ("projectID", "runtimeAdapter", "serviceName")
    require(all(isinstance(event.get(key), str) for key in required)
            and all(key not in event or isinstance(event[key], str) for key in optional)
            and event["id"] == reported_uuid(event["id"]) and event["source"] == "cluster"
            and event["message"] == event["type"],
            "S7 assignment event differs from the recorded worker event")
    payload = decode(event["payloadJSONRedacted"])
    require(reported_uuid(payload.get("nodeUUID")) == worker
            and reported_uuid(payload.get("clusterOperationUUID")) == operation,
            "S7 assignment event differs from the worker or assignment operation")
    record = {key: event[key] for key in required + optional if key in event}
    canonical = json.dumps(record, sort_keys=True, ensure_ascii=False, separators=(",", ":")).encode()
    event_digest = hashlib.sha256(canonical).hexdigest()
    cursor_data = json.dumps({"eventID": event["id"], "eventSHA256": event_digest, "schemaVersion": 1},
                             sort_keys=True, separators=(",", ":")).encode()
    cursor = "hwe1." + base64.urlsafe_b64encode(cursor_data).decode().rstrip("=")
    require(event.get("cursor") == cursor and event.get("eventReference") == f"sha256:{event_digest}",
            "S7 assignment event does not match its cursor and event digest")


def s7_exec_request(execution, logs):
    require(isinstance(execution, dict) and isinstance(logs, dict), "S7 requires exec and logs JSON results")
    identity = ("nodeUUID", "placementID", "projectUUID", "operationUUID")
    matches = all((source := reported_uuid(logs.get(field))) and reported_uuid(execution.get(field)) == source
                  for field in identity)
    request = reported_uuid(execution.get("requestUUID"))
    require(matches and request and request not in {reported_uuid(logs.get("requestUUID")), reported_uuid(logs.get("operationUUID"))}
            and type(execution.get("exitCode")) is int and execution["exitCode"] == 0,
            "S7 needs a successful exec on the same remote assignment with a distinct request UUID")
    return request


def assemble_s7_exec(capture, config):
    require(capture.is_dir() and not capture.is_symlink(), "S7 capture must be a real directory")
    inputs = {}
    for name in (S7_LOGS, S7_EXEC_OUTPUT):
        with open_regular(capture / name) as source:
            _, data = inspect_stream(source, TEXT_LIMIT, (), read=True)
        inputs[name] = decode(data)
    logs = inputs[S7_LOGS]
    execution = inputs[S7_EXEC_OUTPUT]
    request = s7_exec_request(execution, logs)
    require(reported_uuid(logs.get("nodeUUID")) in config["workerNodeUUIDs"], "S7 capture must name an enrolled worker")
    require(execution.get("standardOutput") == "" and execution.get("standardError") == "" and execution.get("truncated") is False,
            "S7 /bin/true must return with empty, untruncated output")
    return {"schemaVersion": 1, "kind": "hostwright-cluster-worker-exec-observation",
            "receiptBinding": {"scenarioID": "S7", **config}, "requestUUID": request, "exitCode": 0,
            **{field: reported_uuid(execution.get(field)) for field in ("nodeUUID", "placementID", "projectUUID", "operationUUID")}}


def validate_operator_observability(receipt, documents, config):
    checks = receipt["checks"]
    require(checks["worker-logs"] == S7_LOGS and checks["worker-events"] == S7_EVENTS
            and checks["correlated-audit-chains"] == S7_CONTROL_AUDIT
            and checks["worker-exec"] == S7_EXEC and S7_RECEIPTS <= documents.keys(),
            "S7 needs distinct logs, worker events, control and worker audit exports, and exec evidence")
    logs = documents[S7_LOGS]
    require(isinstance(logs, dict), "S7 log receipt is malformed")
    worker = reported_uuid(logs.get("nodeUUID"))
    placement = reported_uuid(logs.get("placementID"))
    request = reported_uuid(logs.get("requestUUID"))
    assignment = reported_uuid(logs.get("operationUUID"))
    project = reported_uuid(logs.get("projectUUID"))
    require(worker in config["workerNodeUUIDs"] and placement and request and assignment and project and request != assignment,
            "S7 log receipt must name the enrolled worker, placement, and exact request")
    require(isinstance(logs.get("text"), str) and 0 < len(logs["text"].encode()) <= 32768
            and type(logs.get("lineLimit")) is int and 1 <= logs["lineLimit"] <= 1000
            and logs["text"].count("\n") + int(not logs["text"].endswith("\n")) <= logs["lineLimit"], "S7 log receipt must contain a bounded tail")
    events = documents[S7_EVENTS]
    require(isinstance(events, dict) and events.get("kind") == "cluster.events" and events.get("schemaVersion") == 1
            and events.get("mode") == "cursor-page" and events.get("status") == "ready"
            and reported_uuid(events.get("nodeUUID")) == worker, "S7 event page must come from the same worker")
    entries = events.get("events")
    require(isinstance(entries, list) and 1 <= len(entries) <= 64 and isinstance(events.get("nextCursor"), str)
            and all(isinstance(entry, dict) for entry in entries)
            and entries[-1].get("cursor") == events["nextCursor"], "S7 worker event page has an invalid cursor")
    accepted = [entry for entry in entries if entry.get("type") == "cluster.assignment.accepted"
                and reported_uuid(entry.get("clusterOperationUUID")) == assignment]
    require(accepted, "S7 worker events do not include the log page's assignment")
    for entry in accepted:
        validate_s7_assignment_event(entry, worker, assignment)
    nodes = receipt["nodeEvidence"]
    control = config["controlNodeUUID"]
    require(control in nodes and worker in nodes and nodes[control]["auditHeadSHA256"] != nodes[worker]["auditHeadSHA256"],
            "S7 needs distinct audit heads for the control and observed worker")
    target = f"cluster.node.{worker}.placement.{placement}"
    control_audit = audit_export_records(documents[S7_CONTROL_AUDIT], nodes[control]["auditHeadSHA256"], "S7")
    worker_audit = audit_export_records(documents[S7_WORKER_AUDIT], nodes[worker]["auditHeadSHA256"], "S7")

    execution = documents[S7_EXEC]
    require(isinstance(execution, dict) and execution.get("schemaVersion") == 1
            and execution.get("kind") == "hostwright-cluster-worker-exec-observation"
            and execution.get("receiptBinding") == receipt["receiptBinding"],
            "S7 exec observation differs from the verified release, tier, or topology")
    exec_request = s7_exec_request(execution, logs)

    plan_references = set()
    for operation, request_id in (("logs", request), ("exec", exec_request)):
        control_records = s7_audit_records(control_audit, request_id, assignment, target, ("issued", "succeeded"), operation)
        worker_records = s7_audit_records(worker_audit, request_id, assignment, target, ("accepted", "succeeded"), operation)
        require(len(control_records) == 1 and control_records == worker_records, f"S7 {operation} audit payload or plan digests differ")
        plan_references.update(plan for _, plan in control_records)
    require(len(plan_references) == 1, "S7 exec and logs audit records refer to different assignment plans")


def validate_star_relay(receipt, documents, members, config):
    response = members.get(f"S15/{S15_RESPONSE}")
    require(receipt["checks"]["worker-to-worker-via-control"] == S15_OBSERVATION
            and S15_RECEIPTS <= documents.keys() and response,
            "S15 needs a relay observation, response, and three audit exports")
    observation = documents[S15_OBSERVATION]
    fields = {"schemaVersion", "kind", "receiptBinding", "sourceWorkerUUID", "destinationWorkerUUID",
              "sourceOperationUUID", "destinationOperationUUID", "requestUUID", "responseSHA256"}
    require(isinstance(observation, dict) and observation.keys() == fields
            and observation["schemaVersion"] == 2 and observation["kind"] == "hostwright-cluster-star-relay-observation"
            and observation["receiptBinding"] == receipt["receiptBinding"],
            "S15 relay observation does not match the verified release, tier, and topology")
    source = reported_uuid(observation["sourceWorkerUUID"])
    destination = reported_uuid(observation["destinationWorkerUUID"])
    source_operation = reported_uuid(observation["sourceOperationUUID"])
    destination_operation = reported_uuid(observation["destinationOperationUUID"])
    request = reported_uuid(observation["requestUUID"])
    workers = config["workerNodeUUIDs"]
    require(source in workers and destination in workers and source != destination,
            "S15 needs two distinct enrolled workers")
    require(source_operation and destination_operation and request and request not in {source_operation, destination_operation},
            "S15 needs both assignment operations and the service-open request")
    require(observation["responseSHA256"] == response["sha256"], "S15 relay response digest differs")

    control = config["controlNodeUUID"]
    audits = {S15_SOURCE_AUDIT: source, S15_CONTROL_AUDIT: control, S15_WORKER_AUDIT: destination}
    heads = {name: receipt["nodeEvidence"][node]["auditHeadSHA256"] for name, node in audits.items()}
    require(len(set(heads.values())) == len(audits), "S15 needs three distinct audit heads")
    target = f"cluster.node.{destination}"
    relay = "cluster.relay.service-open"
    link = "cluster.link.service-open"

    def open_records(filename, expected):
        records = [record for record in audit_export_records(documents[filename], heads[filename], "S15")
                   if isinstance(record.get("requestID"), str) and record["requestID"].lower() == request]
        phases = [(f"{scope}.{phase}", phase) for scope, phase, _, _ in expected]
        require([(record.get("reasonCode"), record.get("outcome")) for record in records] == phases,
                f"S15 {filename} audit phases do not match a successful service open")
        bindings = {relay: set(), link: set()}
        for record, (scope, _, subject, operation) in zip(records, expected):
            require(record.get("action") == "operation" and reported_uuid(record.get("operationRef")) == operation
                    and reported_uuid(record.get("subjectID")) == subject and record.get("target") == target,
                    f"S15 {filename} audit record differs from the observed relay")
            payload, plan = record.get("payloadDigest"), record.get("planRef")
            require(isinstance(payload, str) and payload.startswith("sha256:") and digest(payload[7:]),
                    "S15 requires a canonical payload digest")
            require((scope == relay and plan is None)
                    or (scope == link and isinstance(plan, str) and plan.startswith("sha256:") and digest(plan[7:])),
                    "S15 requires the destination plan digest on the worker link")
            bindings[scope].add((payload, plan))
        return bindings

    source_bindings = open_records(S15_SOURCE_AUDIT, [
        (relay, "issued", source, source_operation), (relay, "opened", source, source_operation),
    ])
    control_bindings = open_records(S15_CONTROL_AUDIT, [
        (relay, "accepted", source, source_operation), (link, "issued", source, destination_operation),
        (link, "opened", source, destination_operation), (relay, "opened", source, source_operation),
    ])
    worker_bindings = open_records(S15_WORKER_AUDIT, [
        (link, "accepted", control, destination_operation), (link, "opened", control, destination_operation),
    ])
    require(len(source_bindings[relay] | control_bindings[relay]) == 1
            and len(control_bindings[link] | worker_bindings[link]) == 1,
            "S15 audit payload or plan digests differ within a relay leg")


def validate_measurement(report, config):
    manifest = config.get("proofManifestSHA256")
    network_manifest = config.get("networkManifestSHA256")
    require(isinstance(report, dict) and report.get("schemaVersion") == 2
            and report.get("kind") == "hostwright-cluster-network-measurement"
            and report.get("proofManifestSHA256") == manifest
            and ((manifest is None and config["tier"] != "T4") or digest(manifest))
            and report.get("networkManifestSHA256") == network_manifest
            and ((network_manifest is None and config["tier"] != "T4")
                 or (digest(network_manifest) and network_manifest != manifest))
            and report.get("tier") == config["tier"] and report.get("artifactSHA256") == config["artifactSHA256"]
            and report.get("controlNodeUUID") == config["controlNodeUUID"]
            and report.get("workerNodeUUIDs") == config["workerNodeUUIDs"]
            and report.get("probeNodeUUID") in config["workerNodeUUIDs"]
            and digest(report.get("probeInstanceSHA256")),
            "S14 measurement binding mismatch")
    start, end = report.get("startedAtMilliseconds"), report.get("finishedAtMilliseconds")
    require(type(start) is int and type(end) is int and 0 < start <= end < 2**64,
            "S14 measurement capture window is invalid")
    if "relayedStartedAtMilliseconds" in report or config.get("mode") == "live":
        midpoint = report.get("relayedStartedAtMilliseconds")
        require(type(midpoint) is int and start <= midpoint <= end, "S14 relayed capture window is invalid")
    size = report.get("transferBytes")
    require(type(size) is int and 1 <= size <= 64 * 1024 * 1024, "S14 transfer size is invalid")
    for path in ("direct", "relayed"):
        metrics = report.get(path)
        require(isinstance(metrics, dict), "S14 requires direct and relayed measurements")
        for key in ("uploadBytesPerSecond", "downloadBytesPerSecond", "connectionsPerSecond"):
            number = metrics.get(key)
            require(type(number) in (int, float) and math.isfinite(number) and number > 0, "S14 rate is invalid")
        for key, maximum in (("roundTripMilliseconds", 256), ("connectToGreetingMilliseconds", 128)):
            sample = metrics.get(key)
            require(isinstance(sample, dict) and type(sample.get("samples")) is int and 1 <= sample["samples"] <= maximum,
                    "S14 sample count is invalid")
            values = [sample.get(key) for key in ("median", "p95", "maximum")]
            require(all(type(n) in (int, float) and math.isfinite(n) and n >= 0 for n in values)
                    and values == sorted(values), "S14 latencies are invalid")
    for key in ("roundTripMilliseconds", "connectToGreetingMilliseconds"):
        require(report["direct"][key]["samples"] == report["relayed"][key]["samples"], "S14 path sample counts differ")
    latency = "roundTripMilliseconds"
    delta = report["relayed"][latency]["median"] - report["direct"][latency]["median"]
    reported_delta = report.get("relayMedianLatencyDeltaMilliseconds")
    require(type(reported_delta) in (int, float) and reported_delta == delta,
            "S14 relay latency difference is inconsistent")


def require_s14_placement(plan, config):
    placements = {(replica["service"], replica["replicaIndex"]): replica["nodeUUID"] for replica in plan["replicas"]}
    worker = placements.get(("probe", 0))
    require(len(plan["replicas"]) == 2 and worker in config["workerNodeUUIDs"]
            and placements.get(("control-anchor", 0)) == config["controlNodeUUID"],
            "S14 needs one probe on an enrolled worker and its companion on control")
    return worker


def s14_deployment(preview, completed, config, *, for_cleanup=False):
    plan = parse_deployment_preview(preview, config, "S14")
    require_s14_placement(plan, config)
    require_deployment_outcomes(completed, plan, config, "S14")
    require(for_cleanup or completed["disposition"] == "completed", "S14 requires a completed probe deployment")
    return plan


def validate_measurement_audits(receipt, documents, report, deployment, worker, config):
    opens = paired_service_opens(receipt, documents, "S14", (config["controlNodeUUID"], S14_CONTROL_AUDIT),
                                (worker, S14_WORKER_AUDIT), deployment["operationUUID"])
    plan = next(row["nodePlanSHA256"] for row in deployment["nodePlans"] if row["nodeUUID"] == worker)
    start, midpoint, finish = (report[key] for key in
                               ("startedAtMilliseconds", "relayedStartedAtMilliseconds", "finishedAtMilliseconds"))
    relayed = 0
    for issued, accepted in opens.values():
        _, binding, control_begin = issued[0]
        if binding[1] != f"sha256:{plan}":
            continue
        control_end, worker_begin, worker_end = issued[1][2], accepted[0][2], accepted[1][2]
        require(not start - 1 <= control_begin < midpoint - 1,
                "S14 direct measurement opened a worker relay")
        if (midpoint - 1 <= control_begin <= control_end <= finish + 1
                and midpoint - WORKER_CLOCK_TOLERANCE_MS <= worker_begin <= worker_end <= finish + WORKER_CLOCK_TOLERANCE_MS):
            relayed += 1
    # The latency, upload, and download arms each open one connection before churn.
    require(relayed == 3 + report["relayed"]["connectToGreetingMilliseconds"]["samples"],
            "S14 needs exactly the signed worker relay opens for the relayed measurement connections")


def validate_t3_probe_exit(report, measurement, teardown_started):
    count = 2 * (3 + measurement["direct"]["connectToGreetingMilliseconds"]["samples"])
    expected = {"schemaVersion": 1, "kind": "hostwright-network-probe-exit",
                "probeNodeUUID": measurement["probeNodeUUID"], "probeInstanceSHA256": measurement["probeInstanceSHA256"],
                "connectionLimit": count, "acceptedConnections": count, "completedConnections": count}
    require(isinstance(report, dict) and report.keys() == expected.keys() | {"startedAtMilliseconds", "finishedAtMilliseconds"}
            and all(report[key] == value and type(report[key]) is type(value) for key, value in expected.items()),
            "T3 S14 probe exit must match the measured instance and every measurement connection")
    start, end = report["startedAtMilliseconds"], report["finishedAtMilliseconds"]
    midpoint = measurement.get("relayedStartedAtMilliseconds")
    require(type(midpoint) is int and type(start) is int and type(end) is int and 0 < start <= end < 2**64
            and start <= measurement["startedAtMilliseconds"] + WORKER_CLOCK_TOLERANCE_MS
            and midpoint - WORKER_CLOCK_TOLERANCE_MS <= end <= teardown_started + WORKER_CLOCK_TOLERANCE_MS,
            "T3 S14 probe exit must bracket its measurements and precede teardown")


def attachment_limit(scenario, name):
    if name in SIGNED_AUDIT_EXPORTS.get(scenario, ()):
        return AUDIT_LIMIT
    return VIDEO_LIMIT if SCREEN.fullmatch(name) else TEXT_LIMIT


def collect_scenario(config, scenario, names, open_member, canaries, output=None, *, audit_tool="hostwright-dist"):
    require({"scenario.json", "transcript.txt"} <= names and 2 <= len(names) <= MAX_ATTACHMENTS,
            f"{scenario} has missing or excessive evidence files")
    require(all(ATTACHMENT.fullmatch(name) or SCREEN.fullmatch(name) for name in names), f"{scenario} has an unsupported evidence filename")
    documents = {}
    members = {}
    audit_names = SIGNED_AUDIT_EXPORTS.get(scenario, ())
    audit_exports = {}
    for name in sorted(names):
        member = f"{scenario}/{name}"
        is_video = SCREEN.fullmatch(name) is not None
        read = (name == "scenario.json" or name in audit_names or (scenario, name) in (("S1", S1_READINESS), ("S1", S1_INSTALLATIONS))
                or (scenario == "S14" and name in {S14_MEASUREMENT, S14_PROBE_EXIT} | S14_WORKLOAD_RECEIPTS)
                or (scenario == "S2" and name in S2_RECEIPTS | {S2_TEARDOWN, S2_REMOVAL})
                or (scenario == "S11" and name in S11_RECEIPTS | WORKLOAD_CLEANUP_RECEIPTS)
                or (scenario == "S3" and name in S3_RECEIPTS)
                or (scenario == "S4" and name in {S4_INGRESS} | S4_WORKLOAD_RECEIPTS)
                or (scenario == "S5" and name in S5_RECEIPTS | WORKLOAD_CLEANUP_RECEIPTS)
                or (scenario == "S6" and name in S6_RECEIPTS)
                or (scenario == "S7" and name in S7_RECEIPTS)
                or (scenario == "S9" and name in S9_RECEIPTS)
                or (scenario == "S10" and name in S10_RECEIPTS)
                or (scenario == "S15" and name in S15_RECEIPTS)
                or (scenario == "S8" and name in {S8_ROLLOUT} | WORKLOAD_CLEANUP_RECEIPTS)
                or (scenario == "S12" and name in S12_RECEIPTS | set(S12_INVENTORY.values()))
                or (scenario == "S13" and name in S13_ROSTERS))
        limit = attachment_limit(scenario, name)
        with open_member(member) as source:
            if output is None:
                proof, data = inspect_stream(source, limit, canaries, read=read)
            else:
                info = zipfile.ZipInfo(member)
                info.external_attr = (stat.S_IFREG | 0o600) << 16
                with output.open(info, "w", force_zip64=is_video) as destination:
                    proof, data = inspect_stream(source, limit, canaries, destination=destination, read=read)
        members[member] = proof
        if read:
            documents[name] = decode(data)
            if name in audit_names:
                audit_exports[name] = data
    receipt = documents["scenario.json"]
    outcome = validate_scenario(scenario, receipt, names, config)
    deployment = None
    if scenario == "S1" and outcome == "passed":
        checks = receipt["checks"]
        require(checks["nodes-ready"] == checks["same-release"] == S1_READINESS,
                "S1 readiness and version checks require the node-readiness observation")
        require(checks["clean-installs"] == S1_INSTALLATIONS, "S1 needs a clean installation observation")
        validate_readiness(documents[S1_READINESS], config)
        installations = documents[S1_INSTALLATIONS]
        installation_member = members[f"S1/{S1_INSTALLATIONS}"]
        installation_member["installationIdentities"] = validate_installations(installations, config)
        installation_member["installedAtMilliseconds"] = {row["nodeUUID"]: row["installedAtMilliseconds"]
                                                           for row in installations["nodes"]}
    if scenario == "S2" and outcome == "passed":
        deployment = validate_deployment(receipt, documents, config)
        observation = documents[S2_OBSERVATION]
        members[f"S2/{S2_OBSERVATION}"]["captureWindow"] = {
            key: observation[key] for key in ("startedAtMilliseconds", "finishedAtMilliseconds")
        }
    if scenario == "S3" and outcome == "passed":
        members[f"S3/{S3_SERVER_FIRST}"]["captureWindow"] = validate_s3_evidence(receipt, documents, config)
    if scenario == "S4" and outcome == "passed":
        require(set(receipt["checks"].values()) == {S4_INGRESS}, "S4 needs the ingress observation for both checks")
        report = documents.get(S4_INGRESS)
        worker = validate_ingress_observation(report, config)
        require({config["controlNodeUUID"], worker} <= receipt["nodeEvidence"].keys(),
                "S4 needs evidence from the control node and the observed worker")
        if config["mode"] == "live" or "ingressManifestSHA256" in config or S4_WORKLOAD_RECEIPTS & documents.keys():
            deployment = validate_s4_workload(documents, report, config)
        if config["mode"] == "live" or audit_exports:
            require("httpFinishedAtMilliseconds" in report, "S4 needs ordered HTTP and WebSocket capture windows")
            validate_ingress_audits(receipt, documents, report, worker, config, deployment)
        members[f"S4/{S4_INGRESS}"]["captureWindow"] = {
            key: report[key] for key in ("startedAtMilliseconds", "finishedAtMilliseconds")
        }
    if scenario == "S5" and outcome == "passed":
        deployment = validate_secret_surface_scans(receipt, documents, config)
        require(WORKLOAD_CLEANUP_RECEIPTS <= documents.keys(), "S5 proof requires completed Down and removal receipts")
        validate_proof_removal(documents[S2_REMOVAL], documents[S2_TEARDOWN], deployment, config,
                               config["secretScaleDownManifestSHA256"])
    if scenario == "S6" and outcome == "passed":
        validate_worker_image_trust(receipt, documents, config)
    if scenario == "S7" and outcome == "passed":
        validate_operator_observability(receipt, documents, config)
    if scenario == "S8" and outcome == "passed":
        deployment = validate_rolling_update(receipt, documents.get(S8_ROLLOUT), config)
        validate_separate_workload_cleanup(documents, deployment, config, "S8", config.get("rolloutBaseManifestSHA256"))
    if scenario == "S9" and outcome == "passed":
        validate_drain(receipt, documents, config)
    if scenario == "S10" and outcome == "passed":
        members[f"S10/{S10_RECOVERED}"]["captureWindow"] = validate_partition(receipt, documents, config)
    if scenario == "S11" and outcome == "passed":
        deployment = validate_restart(receipt, documents, config)
    if scenario == "S12" and outcome == "passed":
        validate_removal_and_reset(receipt, documents, config)
        removal = documents[S12_REMOVAL]
        members[f"S12/{S12_REMOVAL}"]["revocation"] = {
            "nodeUUID": reported_uuid(removal["nodeUUID"]), "revokedAtMilliseconds": removal["revokedAtMilliseconds"],
        }
    if scenario == "S13" and outcome == "passed":
        members["S13/roster-before.json"]["revocation"] = validate_enrollment_refusals(receipt, documents, members, config)
    if scenario == "S14" and outcome == "passed":
        require(receipt["checks"]["direct-and-relayed-measurements"] == S14_MEASUREMENT,
                "S14 needs the measurement harness JSON")
        measurement = documents[S14_MEASUREMENT]
        validate_measurement(measurement, config)
        if config.get("mode") == "live" or "networkManifestSHA256" in config or S14_WORKLOAD_RECEIPTS & documents.keys() or audit_exports:
            require(S14_WORKLOAD_RECEIPTS <= documents.keys(), "S14 proof needs the exact probe deployment and cleanup receipts")
            deployment = s14_deployment(documents[S14_PREVIEW], documents[S14_DEPLOYMENT], config)
            worker = require_s14_placement(deployment, config)
            require(measurement["probeNodeUUID"] == worker and {config["controlNodeUUID"], worker} <= receipt["nodeEvidence"].keys(),
                    "S14 measurements and node evidence must name the deployed probe worker")
            teardown = documents[S2_TEARDOWN]
            validate_proof_removal(documents[S2_REMOVAL], teardown, deployment, config, config["networkManifestSHA256"])
            _, deployed_at = workload_operation_window(documents[S14_DEPLOYMENT])
            teardown_started, _ = workload_operation_window(teardown)
            require(deployed_at <= measurement["startedAtMilliseconds"] <= measurement["finishedAtMilliseconds"] <= teardown_started,
                    "S14 measurement must be captured between deployment and teardown")
            if config["tier"] == "T3":
                validate_t3_probe_exit(documents.get(S14_PROBE_EXIT), measurement, teardown_started)
            if config.get("mode") == "live" or audit_exports:
                require("relayedStartedAtMilliseconds" in measurement, "S14 needs separate direct and relayed capture windows")
                validate_measurement_audits(receipt, documents, measurement, deployment, worker, config)
        members[f"S14/{S14_MEASUREMENT}"]["probeInstanceSHA256"] = measurement["probeInstanceSHA256"]
        members[f"S14/{S14_MEASUREMENT}"]["captureWindow"] = {
            key: measurement[key] for key in ("startedAtMilliseconds", "finishedAtMilliseconds")
        }
    if scenario == "S15" and outcome == "passed":
        validate_star_relay(receipt, documents, members, config)
    if deployment is not None and scenario in TIMED_WORKLOAD_DEPLOYMENTS:
        started, _ = workload_operation_window(documents[TIMED_WORKLOAD_DEPLOYMENTS[scenario]], scenario)
        _, finished = workload_operation_window(documents[S2_TEARDOWN], scenario)
        members[f"{scenario}/{S2_TEARDOWN}"]["workloadWindow"] = {
            "startedAtMilliseconds": started, "finishedAtMilliseconds": finished,
        }
    if deployment is not None and S2_REMOVAL in documents:
        members[f"{scenario}/{S2_REMOVAL}"]["workloadCleanup"] = workload_cleanup_identity(
            deployment, documents[S2_TEARDOWN], documents[S2_REMOVAL])
    if outcome == "passed":
        for data in audit_exports.values():
            verify_signed_audit(audit_tool, data, scenario)
    return outcome, members


def collect(config, files, open_member, canaries, output=None, *, audit_tool="hostwright-dist"):
    index = {"schemaVersion": 1, **config, "scenarios": {}, "members": {}}
    required = set(CHECKS)
    if len(config["workerNodeUUIDs"]) == 1:
        required.remove("S15")
        index["scenarios"]["S15"] = "unproved-two-node-topology"
    require(files.keys() == required, "scenario set differs from the declared topology")
    for scenario in CHECKS:
        if scenario in required:
            outcome, members = collect_scenario(config, scenario, files[scenario], open_member, canaries, output,
                                                audit_tool=audit_tool)
            index["scenarios"][scenario] = outcome
            index["members"].update(members)
    require_distinct_cleanup_identities(
        (name.split("/", 1)[0], member["workloadCleanup"])
        for name, member in index["members"].items() if "workloadCleanup" in member
    )
    if index["scenarios"]["S2"] == index["scenarios"]["S3"] == "passed":
        members = index["members"]
        for receipt in (S2_DEPLOYMENT_PREVIEW, S2_DEPLOYMENT):
            require(members[f"S2/{receipt}"]["sha256"] == members[f"S3/{receipt}"]["sha256"],
                    "S3 must use the same approved deployment as S2")
    if index["scenarios"]["S12"] == index["scenarios"]["S14"] == "passed":
        members = index["members"]
        probe_workload = members.get(f"S14/{S2_TEARDOWN}", {}).get("workloadWindow")
        if probe_workload is not None:
            revoked_at = members[f"S12/{S12_REMOVAL}"]["revocation"]["revokedAtMilliseconds"]
            require(probe_workload["finishedAtMilliseconds"] <= revoked_at,
                    "S14 Down must finish before S12 revokes the worker")
    if index["scenarios"]["S12"] == index["scenarios"]["S13"] == "passed":
        require(index["members"][f"S12/{S12_REMOVAL}"]["revocation"] == index["members"]["S13/roster-before.json"]["revocation"],
                "S13 must exercise the worker revocation recorded by S12")
    return index


def seal(args, config, canaries, *, audit_tool="hostwright-dist"):
    require(canaries, "sealing requires the disposable S5 canary")
    require(args.capture.is_dir() and not args.capture.is_symlink(), "capture must be a real directory")
    files = {}
    for directory in args.capture.iterdir():
        require(directory.is_dir() and not directory.is_symlink() and directory.name in CHECKS, "unexpected capture directory entry")
        files[directory.name] = {file.name for file in directory.iterdir()}
    with tempfile.TemporaryDirectory(prefix=".cluster-proof-", dir=args.bundle.parent) as private:
        temporary = Path(private) / "bundle.zip"
        with zipfile.ZipFile(temporary, "x") as archive:
            index = collect(config, files, lambda member: open_regular(args.capture / member), canaries, output=archive,
                            audit_tool=audit_tool)
            index_bytes = encoded(index)
            archive.writestr("index.json", index_bytes)
        # Scan filenames, ZIP metadata, and the generated index before publishing the archive.
        limit = sum(member["bytes"] for member in index["members"].values()) + len(index_bytes) + ZIP_METADATA_LIMIT
        with open_regular(temporary) as bundle:
            inspect_stream(bundle, limit, canaries)
        temporary.chmod(0o600)
        os.link(temporary, args.bundle)
    return index


class ProofBundleReader(io.BufferedReader):
    def read(self, size=-1):
        # ZipFile requests the complete central directory in one read.
        require(size <= ZIP_METADATA_LIMIT, "ZIP metadata exceeds the evidence size limit")
        if size >= 0:
            return super().read(size)
        data = super().read(ZIP_METADATA_LIMIT + 1)
        require(len(data) <= ZIP_METADATA_LIMIT, "ZIP metadata exceeds the evidence size limit")
        return data


def verify(args, config, canaries, *, audit_tool="hostwright-dist"):
    return verify_bundle(args.bundle, config, canaries, audit_tool=audit_tool)[0]


def verify_bundle(path, config, canaries, *, audit_tool="hostwright-dist"):
    require(canaries, "verification requires the disposable S5 canary")
    with open_regular(path, buffering=0) as raw:
        before = os.fstat(raw.fileno())
        with ProofBundleReader(raw) as bundle, zipfile.ZipFile(bundle) as archive:
            entries = archive.infolist()
            require(1 <= len(entries) <= len(CHECKS) * MAX_ATTACHMENTS + 1, "unexpected evidence member count")
            require(len({entry.filename for entry in entries}) == len(entries), "duplicate archive member")
            require(all(entry.compress_type == zipfile.ZIP_STORED and not entry.is_dir() and entry.flag_bits & 1 == 0 for entry in entries),
                    "archive contains unsupported entries")
            files = {}
            for entry in entries:
                name = entry.filename.rsplit("/", 1)[-1]
                limit = attachment_limit(entry.filename.partition("/")[0], name)
                require(0 < entry.file_size <= limit, "an evidence member has an invalid size")
                if entry.filename != "index.json":
                    parts = entry.filename.split("/")
                    require(len(parts) == 2 and parts[0] in CHECKS, "unexpected archive member path")
                    files.setdefault(parts[0], set()).add(parts[1])
            # ZIP_STORED preserves payload bytes; scanning the container also covers metadata and padding.
            bundle.seek(0)
            archive_proof, _ = inspect_stream(bundle, sum(entry.file_size for entry in entries) + ZIP_METADATA_LIMIT, canaries)
            with archive.open("index.json") as source:
                _, data = inspect_stream(source, TEXT_LIMIT, canaries, read=True)
            index = collect(config, files, archive.open, canaries, audit_tool=audit_tool)
            require(data == encoded(index), "evidence index, member digest, or scenario outcome differs")
            after = os.fstat(raw.fileno())
            require(before.st_size == after.st_size == archive_proof["bytes"]
                    and before.st_mtime_ns == after.st_mtime_ns and before.st_ctime_ns == after.st_ctime_ns,
                    "evidence bundle changed while verifying")
            return index, archive_proof["sha256"]


def rehearsal_log_binding(config):
    return {"schemaVersion": 1, "kind": "hostwright-cluster-rehearsal-log", "tier": config["tier"],
            "artifactSHA256": config["artifactSHA256"], "sourceCommit": config["verifiedRelease"]["sourceCommit"],
            "proofManifestSHA256": config["proofManifestSHA256"],
            **{key: config[key] for key in ("restartManifestSHA256", "rolloutBaseManifestSHA256",
                                            "secretManifestSHA256", "secretScaleDownManifestSHA256",
                                            "recordingWorkerDaemonSHA256") if key in config}}


def rehearsal_log_pair(path, config, bundles, canaries):
    with open_regular(path) as source:
        proof, data = inspect_stream(source, TEXT_LIMIT, canaries, read=True)
    log = decode(data)
    binding = rehearsal_log_binding(config)
    require(log.keys() == binding.keys() | {"attempts"} and type(log["schemaVersion"]) is int
            and all(log[key] == value for key, value in binding.items()),
            "rehearsal log differs from the verified tier, artifact, source or manifest")
    attempts = log["attempts"]
    require(isinstance(attempts, list) and 2 <= len(attempts) <= 1_024,
            "rehearsal log needs between two and 1024 numbered attempts")
    previous_finish = 0
    recorded = {}
    for number, entry in enumerate(attempts, start=1):
        require(isinstance(entry, dict)
                and entry.keys() == {"attempt", "startedAtMilliseconds", "finishedAtMilliseconds", "outcome", "bundleSHA256"}
                and type(entry["attempt"]) is int and entry["attempt"] == number,
                "rehearsal log attempt numbers must be contiguous")
        started, finished = entry["startedAtMilliseconds"], entry["finishedAtMilliseconds"]
        require(type(started) is int and type(finished) is int and previous_finish <= started and 0 < started < finished < 2**64,
                "rehearsal log attempts must have ordered, nonoverlapping times")
        previous_finish = finished
        outcome, bundle = entry["outcome"], entry["bundleSHA256"]
        require(outcome in ("passed", "failed", "incomplete")
                and (digest(bundle) or (bundle is None and outcome != "passed")), "rehearsal log attempt outcome or bundle digest is invalid")
        if bundle is not None:
            require(bundle not in recorded, "rehearsal log reuses a bundle")
            recorded[bundle] = entry
    left, right = (recorded.get(bundle) for bundle in bundles)
    require(left is not None and right is not None and left["outcome"] == right["outcome"] == "passed"
            and left["attempt"] + 1 == right["attempt"], "the verified bundles must be consecutive passing attempts in run order")
    require(all(entry["outcome"] == "passed" for entry in attempts[right["attempt"]:]),
            "a later failed or incomplete attempt resets the passing streak")
    return {"sha256": proof["sha256"], "attempts": [left["attempt"], right["attempt"]],
            "attemptWindows": [{key: entry[key] for key in ("startedAtMilliseconds", "finishedAtMilliseconds")}
                               for entry in (left, right)]}


def verify_rehearsal_pair(first_path, second_path, first, second, first_canary, second_canary, run_log, *,
                          audit_tool="hostwright-dist"):
    require(first["tier"] == second["tier"] and first["tier"] in ("T2b", "T3")
            and first["mode"] == second["mode"] == "rehearsal", "rehearsal pair requires the same rehearsal tier")
    require(first["artifactSHA256"] == second["artifactSHA256"] and first["verifiedRelease"] == second["verifiedRelease"],
            "rehearsal pair requires the same verified artifact and source")
    pin = first.get("proofManifestSHA256")
    require(digest(pin) and pin == second.get("proofManifestSHA256"),
            "rehearsal pair requires the same approved proof manifest")
    recording_pin = first.get("recordingWorkerDaemonSHA256")
    if first["tier"] == "T3":
        require(digest(recording_pin) and recording_pin == second.get("recordingWorkerDaemonSHA256")
                and recording_pin != first["verifiedRelease"]["daemonSHA256"],
                "rehearsal pair requires the same approved T3 recording worker build")
    restart_pin = first.get("restartManifestSHA256")
    require(digest(restart_pin) and restart_pin != pin and restart_pin == second.get("restartManifestSHA256"),
            "rehearsal pair requires the same distinct approved S11 manifest")
    rollout_pin = first.get("rolloutBaseManifestSHA256")
    require(rollout_pin == second.get("rolloutBaseManifestSHA256")
            and (rollout_pin is None or (digest(rollout_pin) and rollout_pin not in (pin, restart_pin))),
            "rehearsal pair requires the same distinct approved S8 deployment manifest")
    network_pins = (first.get("networkManifestSHA256"), second.get("networkManifestSHA256"))
    require(all(digest(value) and value not in (pin, restart_pin, rollout_pin) for value in network_pins)
            and network_pins[0] != network_pins[1],
            "rehearsal pair requires distinct approved S14 probe manifests for the two worker identities")
    ingress_pins = (first.get("ingressManifestSHA256"), second.get("ingressManifestSHA256"))
    require(all(digest(value) and value not in (pin, restart_pin, rollout_pin, *network_pins) for value in ingress_pins)
            and ingress_pins[0] != ingress_pins[1],
            "rehearsal pair requires distinct approved S4 ingress manifests for the two worker identities")
    s5_keys = ("secretManifestSHA256", "secretScaleDownManifestSHA256")
    secret_pins = tuple(first.get(key) for key in s5_keys)
    require(all(digest(value) and value not in (pin, restart_pin, rollout_pin, *network_pins, *ingress_pins) for value in secret_pins)
            and secret_pins[0] != secret_pins[1] and secret_pins == tuple(second.get(key) for key in s5_keys),
            "rehearsal pair requires the same distinct approved S5 deployment and scale-down manifests")
    first_nodes = {first["controlNodeUUID"], *first["workerNodeUUIDs"]}
    second_nodes = {second["controlNodeUUID"], *second["workerNodeUUIDs"]}
    require(len(first_nodes) == len(second_nodes) and first_nodes.isdisjoint(second_nodes),
            "rehearsal pair requires distinct enrolled nodes with the same topology size")
    require(first_canary and second_canary and set(first_canary).isdisjoint(second_canary),
            "rehearsal pair requires distinct disposable S5 canaries")
    expected = dict.fromkeys(CHECKS, "passed")
    if len(first_nodes) == 2:
        expected["S15"] = "unproved-two-node-topology"
    runs = []
    screen_digests = set()
    installation_identities = set()
    network_probes = set()
    capture_members = {"S2": S2_OBSERVATION, "S3": S3_SERVER_FIRST, "S4": S4_INGRESS,
                       "S10": S10_RECOVERED, "S14": S14_MEASUREMENT}
    canaries = (*first_canary, *second_canary)
    for number, (path, config) in enumerate(((first_path, first), (second_path, second)), start=1):
        index, checksum = verify_bundle(path, config, canaries, audit_tool=audit_tool)
        require(index["scenarios"] == expected, f"rehearsal {number} must pass every applicable scenario")
        require(f"S2/{S2_TEARDOWN}" in index["members"] and f"S2/{S2_REMOVAL}" in index["members"],
                f"rehearsal {number} must record verified Down and proof workload removal")
        require(all(f"S4/{name}" in index["members"] for name in S4_WORKLOAD_RECEIPTS),
                f"rehearsal {number} must record the ingress deployment and cleanup")
        require(all(f"S8/{name}" in index["members"] for name in WORKLOAD_CLEANUP_RECEIPTS),
                f"rehearsal {number} must record verified Down and rollout workload removal")
        require(all(f"S11/{name}" in index["members"] for name in WORKLOAD_CLEANUP_RECEIPTS),
                f"rehearsal {number} must record verified Down and restart workload removal")
        require(all(f"S14/{name}" in index["members"] for name in S14_WORKLOAD_RECEIPTS),
                f"rehearsal {number} must record the probe deployment and cleanup")
        screen = next(member["sha256"] for name, member in index["members"].items()
                      if name.startswith("S1/") and SCREEN.fullmatch(name.split("/", 1)[1]))
        require(screen not in screen_digests, "rehearsal pair reuses the S1 installation recording")
        screen_digests.add(screen)
        installations = index["members"].get(f"S1/{S1_INSTALLATIONS}", {})
        identities = installations.get("installationIdentities")
        require(isinstance(identities, list) and len(identities) == len(first_nodes) and all(digest(item) for item in identities)
                and len(set(identities)) == len(identities), f"rehearsal {number} needs clean installation identities for every node")
        require(installation_identities.isdisjoint(identities), "rehearsal pair reuses an installation identity")
        installation_identities.update(identities)
        installed = installations.get("installedAtMilliseconds")
        require(isinstance(installed, dict) and installed.keys() == {config["controlNodeUUID"], *config["workerNodeUUIDs"]}
                and all(type(stamp) is int and stamp > 0 for stamp in installed.values()),
                f"rehearsal {number} needs first-generation installation times for every node")
        capture_windows = {}
        for scenario, attachment in capture_members.items():
            window = index["members"].get(f"{scenario}/{attachment}", {}).get("captureWindow")
            require(isinstance(window, dict), f"rehearsal {number} needs the verified {scenario} capture window")
            capture_windows[f"{scenario.lower()}CaptureWindow"] = window
        workload_windows = {}
        for scenario in TIMED_WORKLOAD_DEPLOYMENTS:
            window = index["members"][f"{scenario}/{S2_TEARDOWN}"].get("workloadWindow")
            require(isinstance(window, dict), f"rehearsal {number} needs the verified {scenario} deployment and Down window")
            workload_windows[scenario] = window
        measurement = index["members"].get(f"S14/{S14_MEASUREMENT}", {})
        probe = measurement.get("probeInstanceSHA256")
        require(digest(probe), f"rehearsal {number} needs a verified S14 probe")
        require(probe not in network_probes, "rehearsal pair reuses an S14 probe instance")
        network_probes.add(probe)
        runs.append({"bundleSHA256": checksum, "controlNodeUUID": config["controlNodeUUID"],
                     "workerNodeUUIDs": config["workerNodeUUIDs"], "networkManifestSHA256": config["networkManifestSHA256"],
                     "ingressManifestSHA256": config["ingressManifestSHA256"], "s1RecordingSHA256": screen,
                     "s1InstallationIdentities": identities, "s1InstalledAtMilliseconds": installed,
                     "s14ProbeInstanceSHA256": probe,
                     "s12RevokedAtMilliseconds": index["members"][f"S12/{S12_REMOVAL}"]["revocation"]["revokedAtMilliseconds"],
                     "workloadWindows": workload_windows, **capture_windows})
    require(runs[0]["bundleSHA256"] != runs[1]["bundleSHA256"], "rehearsal pair reuses the same bundle")
    log = rehearsal_log_pair(run_log, first, [run["bundleSHA256"] for run in runs], canaries)
    for number, (run, window) in enumerate(zip(runs, log["attemptWindows"]), start=1):
        for scenario in capture_members:
            capture = run[f"{scenario.lower()}CaptureWindow"]
            require(window["startedAtMilliseconds"] <= capture["startedAtMilliseconds"]
                    <= capture["finishedAtMilliseconds"] <= window["finishedAtMilliseconds"],
                    f"rehearsal {number} {scenario} capture is outside the recorded attempt")
        for scenario, workload in run["workloadWindows"].items():
            require(window["startedAtMilliseconds"] <= workload["startedAtMilliseconds"]
                    <= workload["finishedAtMilliseconds"] <= window["finishedAtMilliseconds"],
                    f"rehearsal {number} {scenario} deployment and Down are outside the recorded attempt")
        require(window["startedAtMilliseconds"] <= run["s12RevokedAtMilliseconds"] <= window["finishedAtMilliseconds"],
                f"rehearsal {number} S12 worker revocation is outside the recorded attempt")
        for node, stamp in run["s1InstalledAtMilliseconds"].items():
            skew = 0 if node == run["controlNodeUUID"] else WORKER_CLOCK_TOLERANCE_MS
            require(window["startedAtMilliseconds"] - skew < stamp + INSTALLATION_TIMESTAMP_RESOLUTION_MS
                    and stamp <= run["s2CaptureWindow"]["startedAtMilliseconds"] + skew,
                    f"rehearsal {number} S1 installation is outside the recorded attempt or follows S2")
    return {"schemaVersion": 1, "kind": "hostwright-cluster-rehearsal-pair", "status": "verified",
            "tier": first["tier"], "artifactSHA256": first["artifactSHA256"], "verifiedRelease": first["verifiedRelease"],
            "proofManifestSHA256": pin, "restartManifestSHA256": restart_pin,
            **({"recordingWorkerDaemonSHA256": recording_pin} if recording_pin is not None else {}),
            **({"rolloutBaseManifestSHA256": rollout_pin} if rollout_pin is not None else {}),
            "scenarios": expected, "runs": runs, "runLog": log}


def scenario_state(state, reason, **details):
    return {"state": state, "reason": reason, **details}


def recording_worker_daemon(path, expected_sha256, release_daemon_sha256=None):
    require(digest(expected_sha256), "T3 recording worker needs an approved daemon SHA-256")
    require(expected_sha256 != release_daemon_sha256, "T3 recording daemon must differ from the signed production daemon")
    markers = {b"hostwright-test-recording-v1", b"test-recording-runtime-ledger", b"stand-in-services.json", b"recording-inbound-network-v1", b"recording-readiness-v1",
               b"recording-outbound-v1", b"stand-in-gateway.json", b"recording-rollout-v1", b"recording-rollout-images.json"}
    overlap = max(map(len, markers)) - 1
    tail = b""
    checksum = hashlib.sha256()
    with open_regular(path) as daemon:
        before = os.fstat(daemon.fileno())
        header = daemon.read(16)
        require(header[:8] == bytes.fromhex("cffaedfe0c000001") and header[12:] == bytes.fromhex("02000000"),
                "T3 recording daemon must be an arm64 Mach-O executable")
        daemon.seek(0)
        for chunk in iter(lambda: daemon.read(CHUNK), b""):
            checksum.update(chunk)
            if markers:
                segment = tail + chunk
                markers = {marker for marker in markers if marker not in segment}
                tail = segment[-overlap:]
        after = os.fstat(daemon.fileno())
    require((before.st_size, before.st_mtime_ns, before.st_ctime_ns) ==
            (after.st_size, after.st_mtime_ns, after.st_ctime_ns), "T3 recording daemon changed during preflight")
    require(checksum.hexdigest() == expected_sha256, "T3 recording daemon bytes differ from the approved digest")
    require(not markers, "T3 daemon is missing the recording runtime markers")
    return scenario_state("checked", "recording-daemon-verified", sha256=expected_sha256)


def preflight_manifest_pins(args):
    required = (
        "proof_manifest_sha256", "ingress_manifest_sha256", "secret_manifest_sha256",
        "secret_scale_down_manifest_sha256", "rollout_base_manifest_sha256",
        "restart_manifest_sha256", "network_manifest_sha256",
    )
    pins = {field: getattr(args, field, None) for field in required}
    missing = ["--" + field.replace("_", "-") for field, value in pins.items() if not digest(value)]
    if missing:
        return scenario_state("blocked", "approved-manifest-pins-required", missingArguments=missing)
    if len(set(pins.values())) != len(required):
        return scenario_state("blocked", "manifest-pins-must-be-distinct")
    return scenario_state("checked", "distinct-manifest-pins-declared")


def rehearsal(args, canaries=()):
    nodes = None
    config = None
    if args.control_node and args.worker_node:
        try:
            nodes = topology(args)
            topology_state = scenario_state("checked", "topology-declared", **nodes)
        except ValueError:
            topology_state = scenario_state("blocked", "invalid-topology")
    else:
        topology_state = scenario_state("blocked", "declare-control-and-worker-nodes")
    missing = ["--" + field.replace("_", "-") for field in RELEASE_ARGUMENTS if not getattr(args, field)]
    if args.tier == "T4" and args.proof_manifest_sha256 is None:
        missing.append("--proof-manifest-sha256")
    if missing:
        release_state = scenario_state("blocked", "supply-release-and-topology-inputs", missingArguments=missing)
    else:
        try:
            config = configuration(args)
            release_state = scenario_state("checked", "verified-release", artifactSHA256=config["artifactSHA256"],
                                           identity=config["verifiedRelease"])
        except Rejected as error:
            release_state = scenario_state("blocked", "release-verification-failed", message=str(error))
        except (ValueError, OSError, KeyError, TypeError):
            release_state = scenario_state("blocked", "release-input-unreadable")

    readiness = scenario_state("unproved", "read-only-probe-not-requested")
    placement = None
    manifest = None
    recording_daemon = None
    if getattr(args, "recording_worker_daemon", None) is not None:
        try:
            release_daemon = config["verifiedRelease"]["daemonSHA256"] if config is not None else None
            recording_daemon = recording_worker_daemon(args.recording_worker_daemon, args.recording_worker_sha256, release_daemon)
        except Rejected as error:
            recording_daemon = scenario_state("blocked", "recording-daemon-unverified", message=str(error))
        except OSError:
            recording_daemon = scenario_state("blocked", "recording-daemon-unreadable")
    elif args.action == "preflight" and args.tier == "T3":
        recording_daemon = scenario_state("blocked", "recording-daemon-and-digest-required")
    if args.action == "preflight" and args.manifest is None:
        manifest = scenario_state("blocked", "proof-manifest-required")
    elif args.manifest and (args.action == "preflight" or args.proof_manifest_sha256 is not None):
        try:
            measured = manifest_digest(args.manifest, "proof", args.proof_manifest_sha256)
            reason = "manifest-digest-verified" if args.proof_manifest_sha256 else "manifest-digest-measured"
            manifest = scenario_state("checked", reason, sha256=measured)
        except (Rejected, OSError):
            manifest = scenario_state("blocked", "proof-manifest-unverified")
    manifest_pins = preflight_manifest_pins(args) if args.action == "preflight" else None
    if args.probe:
        if config is None:
            readiness = scenario_state("blocked", "verified-release-required")
        else:
            try:
                observation = capture_control_observation(args.hostwright, config, lambda cli: observe_s1(cli, config))
                readiness = scenario_state("checked", "readiness-observed", observation=observation)
            except Rejected as error:
                readiness = scenario_state("blocked", "cluster-readiness-unverified", message=str(error))
            except (ValueError, OSError, KeyError, TypeError):
                readiness = scenario_state("blocked", "cluster-readiness-unverified")
    if args.manifest and args.probe:
        if manifest and manifest["state"] == "blocked":
            placement = scenario_state("blocked", "proof-manifest-unverified")
        elif readiness["state"] == "checked":
            try:
                observation = capture_control_observation(
                    args.hostwright, config, lambda cli: observe_placement(cli, args.manifest, config)
                )
                placement = scenario_state("checked", "placement-dry-run-observed", observation=observation)
            except Rejected as error:
                placement = scenario_state("blocked", "placement-dry-run-unverified", message=str(error))
            except (ValueError, OSError, KeyError, TypeError):
                placement = scenario_state("blocked", "placement-dry-run-unverified")
        else:
            placement = scenario_state("blocked", "ready-cluster-required")

    capture = args.capture
    capture_available = capture is not None and capture.is_dir() and not capture.is_symlink()
    capture_state = scenario_state("checked", "capture-directory-present") if capture_available else scenario_state(
        "unproved" if capture is None else "blocked", "capture-directory-not-supplied" if capture is None else "capture-directory-unreadable"
    )
    results = {}
    for scenario, requirements in CHECKS.items():
        details = {"scenario": SCENARIOS[scenario], "requiredChecks": requirements}
        if scenario == "S15" and nodes and len(nodes["workerNodeUUIDs"]) < 2:
            results[scenario] = scenario_state("unproved", "two-node-topology", **details)
            continue
        if config is None:
            results[scenario] = scenario_state("blocked", "verified-release-required", **details)
            continue
        directory = capture / scenario if capture_available and args.action == "rehearse" else None
        if directory and (directory.exists() or directory.is_symlink()):
            results[scenario] = assess_capture(scenario, directory, config, canaries, details, audit_tool=args.dist_tool)
            continue
        if scenario == "S1" and readiness["state"] == "checked":
            reason = "clean-install-and-operator-evidence-required"
        elif scenario == "S2" and placement and placement["state"] == "checked":
            reason = "confirmed-deployment-evidence-required"
        elif scenario == "S14":
            reason = "direct-and-relayed-measurements-required"
        elif args.probe and readiness["state"] == "blocked":
            results[scenario] = scenario_state("blocked", "ready-cluster-required", **details)
            continue
        else:
            reason = "scenario-evidence-not-recorded"
        results[scenario] = scenario_state("unproved", reason, **details)

    return {"schemaVersion": 1, "kind": "hostwright-cluster-local-rehearsal", "mode": TIER_MODES[args.tier],
            "tier": args.tier, "action": args.action, "qualificationStatus": "unsealed",
            **({"receiptBinding": config} if config is not None else {}),
            "host": {"platform": platform.system(), "architecture": platform.machine(),
                     "hostwrightAvailable": shutil.which(args.hostwright) is not None,
                     "releaseVerifierAvailable": shutil.which(args.dist_tool) is not None,
                     "appleContainerAvailable": shutil.which("container") is not None, "tartAvailable": shutil.which("tart") is not None},
            "prerequisites": {"topology": topology_state, "release": release_state, "readiness": readiness,
                              "capture": capture_state, **({"proofManifest": manifest} if manifest else {}),
                              **({"manifestPins": manifest_pins} if manifest_pins else {}),
                              **({"recordingWorkerDaemon": recording_daemon} if recording_daemon else {}),
                              **({"placementDryRun": placement} if placement else {})},
            "scenarios": results}


def assess_capture(scenario, directory, config, canaries, details, *, audit_tool="hostwright-dist"):
    names = set()
    try:
        require(directory.is_dir() and not directory.is_symlink(), f"{scenario} capture must be a real directory")
        for path in directory.iterdir():
            names.add(path.name)
            require(len(names) <= MAX_ATTACHMENTS, f"{scenario} has excessive evidence files")
        outcome, members = collect_scenario(config, scenario, names, lambda member: open_regular(directory.parent / member),
                                            canaries, audit_tool=audit_tool)
    except Rejected as error:
        return scenario_state("blocked", "capture-invalid", message=str(error), **details)
    except (ValueError, KeyError, OSError, RuntimeError):
        return scenario_state("blocked", "capture-unreadable", **details)
    if scenario == "S5" and outcome == "passed" and not canaries:
        return scenario_state("unproved", "secret-canary-scan-required", **details)
    return scenario_state(outcome, "capture-validated", members=members, **details)


def main():
    parser = argparse.ArgumentParser(
        description=__doc__,
        epilog="Save observe-s1 output to S1/node-readiness.json and reference it from "
               "the nodes-ready and same-release checks. Attach installation evidence separately.",
    )
    parser.add_argument("action", choices=("preflight", "rehearse", "observe-s1", "observe-s1-installs", "observe-s2", "observe-s3-conflict", "observe-s3-nat", "observe-s4", "observe-s10", "observe-s10-traffic",
                                           "observe-s11", "observe-s12-inventory", "assemble-s7-exec", "capture-s8-wave",
                                           "assemble-s8", "observe-s5-denial", "observe-s6-denial", "scan-s5", "capture-audit",
                                           "deploy", "teardown", "remove", "verify-cleanup", "seal", "verify", "verify-rehearsal-pair"),
                        help="deploy, teardown and remove preview or confirm the exact proof project")
    parser.add_argument("--tier", choices=TIER_MODES, required=True)
    parser.add_argument("--control-node")
    parser.add_argument("--worker-node", action="append")
    parser.add_argument("--artifact", type=Path)
    parser.add_argument("--artifact-sha256")
    parser.add_argument("--release-dir", type=Path)
    parser.add_argument("--team-id")
    parser.add_argument("--source-commit", help="full commit SHA approved for this Proof Day candidate")
    parser.add_argument("--dist-tool", default="hostwright-dist")
    parser.add_argument("--hostwright", default="hostwright", help="control CLI for readiness, deployment, and teardown")
    parser.add_argument("--audit-socket", type=Path, help="absolute local daemon Control API socket for capture-audit")
    parser.add_argument("--audit-control-tool", help="hostwright-control executable for capture-audit")
    parser.add_argument("--bundle", type=Path)
    parser.add_argument("--second-bundle", type=Path, help="second clean rehearsal bundle")
    parser.add_argument("--second-control-node", help="control node UUID from the second clean rehearsal")
    parser.add_argument("--second-worker-node", action="append", help="worker UUID from the second clean rehearsal")
    parser.add_argument("--second-ingress-manifest-sha256", help="approved S4 ingress manifest for the second rehearsal")
    parser.add_argument("--second-network-manifest-sha256", help="approved S14 probe manifest for the second clean rehearsal")
    parser.add_argument("--rehearsal-log", type=Path, help="chronological run log of all attempts for the candidate and tier")
    parser.add_argument("--capture", type=Path)
    parser.add_argument("--check-local-inventory", action="store_true",
                        help="also reject remaining proof containers and networks in this Mac's Apple container inventory")
    parser.add_argument("--s8-raw-capture", type=Path, help="original S8 deployment receipt directory for verify-cleanup")
    parser.add_argument("--prompt-canary", action="store_true", help="scan for the disposable S5 canary during partial rehearsal checks")
    parser.add_argument("--probe", action="store_true", help="collect a signed-release-bound readiness observation on the control Mac")
    parser.add_argument("--recording-worker-daemon", type=Path, help="local test-flavor worker binary for T3 preflight")
    parser.add_argument("--recording-worker-sha256", help="approved T3 worker build SHA-256 for rehearsal evidence")
    parser.add_argument("--manifest", type=Path, help="proof manifest for preflight, S2, S3 refusal, deployment, teardown or removal")
    parser.add_argument("--proof-manifest-sha256", help="approved proof manifest SHA-256, required for T4")
    parser.add_argument("--restart-manifest-sha256", help="approved separate S11 workload manifest SHA-256")
    parser.add_argument("--restart-workload", action="store_true", help="deploy, tear down or remove the separately pinned S11 workload")
    parser.add_argument("--rollout-base-manifest-sha256", help="approved separate S8 deployment manifest SHA-256")
    parser.add_argument("--rollout-workload", action="store_true", help="deploy, tear down or remove the separately pinned S8 workload")
    parser.add_argument("--network-manifest-sha256", help="approved separate S14 probe manifest SHA-256")
    parser.add_argument("--ingress-manifest-sha256", help="approved separate S4 ingress manifest SHA-256")
    parser.add_argument("--ingress-workload", action="store_true", help="deploy, tear down or remove the separately pinned S4 ingress")
    parser.add_argument("--network-workload", action="store_true", help="deploy, tear down or remove the separately pinned S14 probe")
    parser.add_argument("--secret-workload", action="store_true", help="tear down or remove the retained S5 workload")
    parser.add_argument("--secret-manifest-sha256", help="approved S5 two-replica deployment manifest SHA-256")
    parser.add_argument("--secret-scale-down-manifest-sha256", help="approved S5 reduced manifest SHA-256")
    parser.add_argument("--manifest-sha256", help="approved scenario manifest SHA-256 for S3, S5, S6 or S8")
    parser.add_argument("--project", help="exact project UUID for confirmation, teardown, removal or workload observation")
    parser.add_argument("--operation", help="operation UUID from the deployment, teardown or removal preview")
    parser.add_argument("--confirm-plan", help="plan SHA-256 from the deployment, teardown or removal preview")
    parser.add_argument("--restart-stage", choices=("before", "after"), help="S11 observation before or after daemon recovery")
    parser.add_argument("--nat-stage", choices=S3_NAT_STAGES, help="S3 worker direct-connection observation stage")
    parser.add_argument("--nat-worker", help="enrolled web worker UUID for the S3 direct-connection probe")
    parser.add_argument("--nat-control-address", help="private control Mac IPv4 address to probe directly from the worker")
    parser.add_argument("--nat-port", type=int, help="control Mac TCP port for the S3 direct-connection probe")
    parser.add_argument("--ingress-host", help="Host header for the S4 loopback ingress listener")
    parser.add_argument("--ingress-port", type=int, help="local ingress listener port for S4")
    parser.add_argument("--ingress-challenge", help="nonsecret 64-digit hex challenge served by the S4 workload")
    parser.add_argument("--partition-stage", choices=S10_STAGES, help="S10 observation phase")
    parser.add_argument("--partition-worker", help="UUID of the S10 source worker")
    parser.add_argument("--source-instance", help="original native web instance UUID for the S10 traffic probe")
    parser.add_argument("--source-address", help="private IPv4 address of the original S10 web instance")
    parser.add_argument("--source-port", type=int, help="local S10 web probe port")
    parser.add_argument("--source-challenge", help="nonsecret 64-digit hex challenge served by the S10 web workload")
    parser.add_argument("--reset-stage", choices=S12_INVENTORY, help="S12 worker inventory before removal or after reset")
    parser.add_argument("--reset-worker", help="enrolled S12 worker UUID")
    parser.add_argument("--reset-owned-container", help="native identifier of the S12 reset target")
    parser.add_argument("--reset-unrelated-container", help="native identifier of the unrelated S12 workload")
    parser.add_argument("--surface-dir", type=Path, help="local private snapshot directory for scan-s5")
    parser.add_argument("--scan-node", help="UUID of the node whose surfaces scan-s5 checks")
    parser.add_argument("--scan-project", help="UUID of the project under test in scan-s5")
    args = parser.parse_args()
    if args.action == "capture-audit":
        if args.audit_socket is None or not args.audit_socket.is_absolute():
            parser.error("capture-audit requires --audit-socket with an absolute path")
    elif args.audit_socket is not None or args.audit_control_tool is not None:
        parser.error("provide audit capture options only for capture-audit")
    if args.action == "scan-s5":
        if args.surface_dir is None or args.scan_node is None or args.scan_project is None:
            parser.error("scan-s5 requires --surface-dir, --scan-node, and --scan-project")
    elif any((args.surface_dir, args.scan_node, args.scan_project)):
        parser.error("provide --surface-dir, --scan-node, and --scan-project only for scan-s5")
    if (args.action == "observe-s11") != (args.restart_stage is not None):
        parser.error("provide --restart-stage only for observe-s11")
    reset_inputs = (args.reset_stage, args.reset_worker, args.reset_owned_container, args.reset_unrelated_container)
    if args.action == "observe-s12-inventory":
        if not args.project or not all(reset_inputs):
            parser.error("observe-s12-inventory requires --project and all four --reset-* arguments")
    elif any(value is not None for value in reset_inputs):
        parser.error("provide reset arguments only for observe-s12-inventory")
    nat_inputs = (args.nat_stage, args.nat_worker, args.nat_control_address, args.nat_port)
    if args.action == "observe-s3-nat":
        if any(value is None for value in nat_inputs):
            parser.error("observe-s3-nat requires --nat-stage, --nat-worker, --nat-control-address, and --nat-port")
    elif any(value is not None for value in nat_inputs):
        parser.error("provide NAT arguments only for observe-s3-nat")
    ingress_args = (args.ingress_host, args.ingress_port, args.ingress_challenge)
    if args.action == "observe-s4":
        if args.project is None or any(value is None for value in ingress_args):
            parser.error("observe-s4 requires --project, --ingress-host, --ingress-port, and --ingress-challenge")
    elif any(value is not None for value in ingress_args):
        parser.error("provide ingress arguments only for observe-s4")
    traffic_args = (args.source_instance, args.source_address, args.source_port, args.source_challenge)
    if args.action == "observe-s10-traffic":
        if not args.project or not args.partition_worker or any(value is None for value in traffic_args):
            parser.error("observe-s10-traffic requires --project, --partition-worker, and all four --source-* arguments")
    elif any(value is not None for value in traffic_args):
        parser.error("provide source traffic arguments only for observe-s10-traffic")
    if args.action == "observe-s10":
        if not all((args.project, args.partition_stage, args.partition_worker)):
            parser.error("observe-s10 requires --project, --partition-stage, and --partition-worker")
    elif args.partition_stage or (args.partition_worker and args.action != "observe-s10-traffic"):
        parser.error("provide --partition-stage only for observe-s10 and --partition-worker only for either S10 observation")

    local_report = args.action in ("preflight", "rehearse")
    if args.recording_worker_sha256 is not None and (args.tier != "T3" or not digest(args.recording_worker_sha256)
                                                       or args.action in {"capture-audit", "assemble-s8"}):
        parser.error("--recording-worker-sha256 needs a lowercase SHA-256 and a T3 release-bound action")
    if args.recording_worker_daemon is not None and (args.action != "preflight" or not digest(args.recording_worker_sha256)):
        parser.error("--recording-worker-daemon requires T3 preflight and --recording-worker-sha256")
    capture_actions = {"seal", "observe-s1-installs", "observe-s2", "observe-s3-conflict", "observe-s3-nat", "observe-s11", "assemble-s7-exec",
                       "capture-s8-wave", "assemble-s8", "teardown", "remove", "verify-cleanup"}
    if (args.action in capture_actions and args.capture is None) or (args.capture is not None and not local_report and args.action not in capture_actions):
        parser.error("provide --capture for sealing, observation, S8 capture and assembly, teardown, removal, cleanup verification, preflight or rehearsal")
    if args.check_local_inventory and args.action != "verify-cleanup":
        parser.error("--check-local-inventory is only valid for verify-cleanup")
    if (args.action == "verify-cleanup") != (args.s8_raw_capture is not None):
        parser.error("provide --s8-raw-capture only for verify-cleanup")
    if (args.action in ("observe-s3-conflict", "observe-s5-denial", "observe-s6-denial", "capture-s8-wave")) != (args.manifest_sha256 is not None):
        parser.error("provide --manifest-sha256 for observe-s3-conflict, observe-s5-denial, observe-s6-denial, or capture-s8-wave")
    s5_pins = (args.secret_manifest_sha256, args.secret_scale_down_manifest_sha256)
    if s5_pins != (None, None) and not all(map(digest, s5_pins)):
        parser.error("provide both S5 manifest digests as lowercase SHA-256 values")
    if args.action == "observe-s5-denial" and (s5_pins == (None, None) or args.manifest_sha256 != s5_pins[0]):
        parser.error("S5 denial requires both approved S5 pins and the exact deployment digest")
    if args.proof_manifest_sha256 is not None and not digest(args.proof_manifest_sha256):
        parser.error("--proof-manifest-sha256 must be a lowercase SHA-256")
    if args.restart_manifest_sha256 is not None and not digest(args.restart_manifest_sha256):
        parser.error("--restart-manifest-sha256 must be a lowercase SHA-256")
    if args.restart_workload and (args.action not in ("deploy", "teardown", "remove") or args.restart_manifest_sha256 is None):
        parser.error("--restart-workload requires deploy, teardown or removal and an approved --restart-manifest-sha256")
    if args.rollout_base_manifest_sha256 is not None and not digest(args.rollout_base_manifest_sha256):
        parser.error("--rollout-base-manifest-sha256 must be a lowercase SHA-256")
    if args.rollout_workload and (args.restart_workload or args.action not in ("deploy", "teardown", "remove")
                                  or args.rollout_base_manifest_sha256 is None):
        parser.error("--rollout-workload requires deploy, teardown or removal and a separate approved S8 manifest")
    if args.network_manifest_sha256 is not None and not digest(args.network_manifest_sha256):
        parser.error("--network-manifest-sha256 must be a lowercase SHA-256")
    if args.network_workload and (args.restart_workload or args.rollout_workload or args.action not in ("deploy", "teardown", "remove")
                                   or args.network_manifest_sha256 is None):
        parser.error("--network-workload requires deploy, teardown or removal and a separate approved S14 manifest")
    if args.ingress_manifest_sha256 is not None and not digest(args.ingress_manifest_sha256):
        parser.error("--ingress-manifest-sha256 must be a lowercase SHA-256")
    if args.ingress_workload and (args.restart_workload or args.rollout_workload or args.network_workload
                                 or args.action not in ("deploy", "teardown", "remove")
                                 or args.ingress_manifest_sha256 is None):
        parser.error("--ingress-workload requires deploy, teardown or removal and a separate approved S4 manifest")
    if args.secret_workload and (any((args.restart_workload, args.rollout_workload, args.network_workload, args.ingress_workload))
                                 or args.action not in ("teardown", "remove") or args.capture is None or not all(s5_pins)):
        parser.error("--secret-workload requires teardown or removal, the S5 capture, and both approved S5 pins")
    if args.ingress_workload and args.action == "teardown" and args.capture is None:
        parser.error("S4 teardown requires --capture with the completed ingress deployment")
    if args.action == "capture-s8-wave" and args.rollout_base_manifest_sha256 is None:
        parser.error("capture-s8-wave requires --rollout-base-manifest-sha256")
    if (args.action in ("seal", "verify", "verify-rehearsal-pair")) != (args.bundle is not None):
        parser.error("provide --bundle only when sealing or verifying")
    second_inputs = (args.second_bundle, args.second_control_node, args.second_worker_node,
                     args.second_network_manifest_sha256, args.second_ingress_manifest_sha256, args.rehearsal_log)
    if args.action == "verify-rehearsal-pair":
        if args.tier == "T4" or not all(second_inputs):
            parser.error("verify-rehearsal-pair requires a rehearsal tier, second bundle, second topology, second S4 and S14 manifest digests, and run log")
        if any(value is None for value in (args.proof_manifest_sha256, args.restart_manifest_sha256,
                                           args.network_manifest_sha256, args.ingress_manifest_sha256, *s5_pins)):
            parser.error("verify-rehearsal-pair requires the approved proof, restart, ingress, network and S5 manifest SHA-256 values")
        if args.tier == "T3" and args.recording_worker_sha256 is None:
            parser.error("T3 verify-rehearsal-pair requires --recording-worker-sha256")
        if not digest(args.second_ingress_manifest_sha256):
            parser.error("--second-ingress-manifest-sha256 must be a lowercase SHA-256")
        if not digest(args.second_network_manifest_sha256):
            parser.error("--second-network-manifest-sha256 must be a lowercase SHA-256")
    elif any(second_inputs):
        parser.error("provide second rehearsal inputs only for verify-rehearsal-pair")
    if args.probe and not local_report:
        parser.error("provide --probe only during preflight or rehearsal")
    if args.prompt_canary and args.action not in ("rehearse", "seal", "verify"):
        parser.error("provide --prompt-canary during rehearsal, sealing or verification")
    if args.action in ("deploy", "teardown", "remove"):
        discover_project = args.action == "deploy" and args.confirm_plan is None
        if (args.manifest is None or (not discover_project and args.project is None)
                or (args.operation is None) != (args.confirm_plan is None)):
            parser.error(f"{args.action} requires --manifest. Provide --project except for an initial deploy preview, "
                         "and confirm with both --operation and --confirm-plan")
    elif args.action == "capture-s8-wave":
        if args.manifest is None or not digest(args.confirm_plan) or args.operation or args.project:
            parser.error("capture-s8-wave requires --manifest and --confirm-plan and reads the project and operation from the capture")
    else:
        if args.action in ("observe-s2", "observe-s3-conflict", "observe-s5-denial", "observe-s6-denial"):
            if args.manifest is None:
                parser.error(f"{args.action} requires --manifest")
        elif args.manifest and not (args.action == "preflight" or (args.action == "rehearse" and args.probe)):
            parser.error("provide --manifest for preflight, deploy, teardown, the S2, S3, S5 or S6 observations, or rehearsal with --probe")
        if args.operation or args.confirm_plan or (args.project and args.action not in {
                "observe-s4", "observe-s10", "observe-s10-traffic", "observe-s12-inventory"}):
            parser.error("provide --operation and --confirm-plan only for deploy, teardown or removal. "
                         "Use --project for deploy, teardown, removal, or an S4, S10 or S12 observation")
    if args.action == "assemble-s8":
        if (any(pin is not None for pin in (args.proof_manifest_sha256, args.restart_manifest_sha256,
                                             args.rollout_base_manifest_sha256, *s5_pins))
                or any(getattr(args, field) for field in RELEASE_ARGUMENTS)):
            parser.error(f"{args.action} reads the release binding from the captured deployment preview")
    elif not local_report and args.action != "capture-audit" and any(not getattr(args, field) for field in RELEASE_ARGUMENTS):
        parser.error("provide the control node, workers, artifact, digest, release directory, signing team, and source commit")
    try:
        if args.action == "assemble-s8":
            sys.stdout.buffer.write(assemble_s8(args.capture, args.tier))
            return 0
        if local_report:
            report = rehearsal(args, canary_values(args.prompt_canary))
            sys.stdout.buffer.write(encoded(report))
            accepted = all(item["state"] != "blocked" for item in report["prerequisites"].values())
            if args.action == "rehearse":
                accepted = accepted and all(item["state"] == "passed" or item["reason"] == "two-node-topology"
                                            for item in report["scenarios"].values())
            return 0 if accepted else 1
        if args.action == "capture-audit":
            if args.audit_control_tool is not None:
                data = capture_audit_export(args.audit_control_tool, args.audit_socket)
            else:
                _, data = command_result([args.hostwright, "audit", "export", "--socket", str(args.audit_socket)],
                                         timeout=210, label="hostwright audit export", exit_codes=(0,), output_limit=AUDIT_LIMIT)
                document = decode(data)
                require(isinstance(document, dict) and isinstance(document.get("verification"), dict)
                        and document["verification"].get("health") == "healthy",
                        "audit export did not report a healthy signed trail")
            sys.stdout.buffer.write(data)
            return 0
        config = configuration(args)
        if args.action == "verify-cleanup":
            sys.stdout.buffer.write(encoded(verify_cleanup(
                args.capture, args.s8_raw_capture, config, check_local_inventory=args.check_local_inventory)))
            return 0
        if args.action == "capture-s8-wave":
            sys.stdout.buffer.write(capture_s8_wave(args.hostwright, args.manifest, args.capture, config,
                                                   args.confirm_plan, args.manifest_sha256))
            return 0
        if args.action in {"deploy", "teardown", "remove"}:
            args.hostwright = verified_control_cli(args.hostwright, config)
        control_observations = {
            "observe-s1": lambda cli: observe_s1(cli, config),
            "observe-s2": lambda cli: observe_s2(cli, args.manifest, args.capture, config),
            "observe-s3-conflict": lambda cli: observe_s3_conflict(cli, args.manifest, args.manifest_sha256, args.capture, config),
            "observe-s6-denial": lambda cli: observe_s6_denial(cli, args.manifest, args.manifest_sha256, config),
            "observe-s4": lambda cli: observe_s4(cli, args.project, args.ingress_host, args.ingress_port, args.ingress_challenge, config),
            "observe-s10": lambda cli: observe_s10(cli, args.project, args.partition_worker, args.partition_stage, config),
            "observe-s11": lambda cli: observe_s11(cli, args.capture, config, args.restart_stage),
        }
        if args.action in control_observations:
            report = capture_control_observation(args.hostwright, config, control_observations[args.action])
            sys.stdout.buffer.write(encoded(report))
            return 0
        if args.action == "assemble-s7-exec":
            sys.stdout.buffer.write(encoded(assemble_s7_exec(args.capture, config)))
            return 0
        if args.action == "verify-rehearsal-pair":
            second = {**config, **topology(SimpleNamespace(tier=args.tier, control_node=args.second_control_node,
                                                         worker_node=args.second_worker_node)),
                      "networkManifestSHA256": args.second_network_manifest_sha256,
                      "ingressManifestSHA256": args.second_ingress_manifest_sha256}
            print("Enter the first rehearsal canary, then the second.", file=sys.stderr)
            report = verify_rehearsal_pair(args.bundle, args.second_bundle, config, second, canary_values(True), canary_values(True),
                                           args.rehearsal_log, audit_tool=args.dist_tool)
            sys.stdout.buffer.write(encoded(report))
            return 0
        if args.action == "observe-s3-nat":
            sys.stdout.buffer.write(encoded(observe_s3_nat(args.capture, config, args.nat_worker,
                                                           args.nat_control_address, args.nat_port, args.nat_stage)))
            return 0
        if args.action == "observe-s5-denial":
            sys.stdout.buffer.write(encoded(observe_s5_denial(args.hostwright, args.manifest, args.manifest_sha256, config)))
            return 0
        if args.action == "scan-s5":
            report = scan_secret_surfaces(args.surface_dir, args.scan_node, args.scan_project, config, canary_values(True))
            sys.stdout.buffer.write(encoded(report))
            return 0
        if args.action == "observe-s1-installs":
            sys.stdout.buffer.write(encoded(observe_s1_installations(args.capture, config)))
            return 0
        if args.action == "observe-s10-traffic":
            report = observe_s10_traffic(args.project, args.partition_worker, args.source_instance, args.source_address,
                                         args.source_port, args.source_challenge, config)
            sys.stdout.buffer.write(encoded(report))
            return 0
        if args.action == "observe-s12-inventory":
            report = observe_s12_inventory(args.project, args.reset_worker, args.reset_owned_container,
                                           args.reset_unrelated_container, args.reset_stage, config)
            sys.stdout.buffer.write(encoded(report))
            return 0
        if args.action in ("deploy", "teardown"):
            report = workload_operation(
                args.hostwright, args.manifest, config, args.project, args.confirm_plan, args.operation, args.action,
                restart=args.restart_workload, rollout=args.rollout_workload, network=args.network_workload,
                ingress=args.ingress_workload, secret=args.secret_workload, capture=args.capture,
            )
            sys.stdout.buffer.write(encoded(report))
            return 1 if report["disposition"] == "incomplete" else 0
        if args.action == "remove":
            report = remove_proof_workload(args.hostwright, args.manifest, args.capture, config,
                                           args.project, args.confirm_plan, args.operation,
                                           restart=args.restart_workload, rollout=args.rollout_workload,
                                           network=args.network_workload, ingress=args.ingress_workload, secret=args.secret_workload)
            sys.stdout.buffer.write(encoded(report))
            return 1 if report["disposition"] == "incomplete" else 0
        canaries = canary_values(True)
        result = dict(config)
        if args.action == "seal":
            index = seal(args, config, canaries, audit_tool=args.dist_tool)
        else:
            index, checksum = verify_bundle(args.bundle, config, canaries, audit_tool=args.dist_tool)
            result.update(kind="hostwright.cluster-verification.v1", bundleSHA256=checksum)
        print(json.dumps({**result, "scenarios": index["scenarios"]}, sort_keys=True))
        return 1 if "failed" in index["scenarios"].values() else 0
    except Rejected as error:
        print(f"cluster-proof-evidence: {error}", file=sys.stderr)
    except (ValueError, OSError, RuntimeError, KeyError, EOFError, OverflowError, getpass.GetPassWarning,
            http.client.HTTPException, zipfile.BadZipFile):
        print("cluster-proof-evidence: unreadable evidence, artifact, or bundle destination", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
