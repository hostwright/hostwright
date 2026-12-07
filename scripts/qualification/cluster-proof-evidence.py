#!/usr/bin/env python3
"""Inspect local rehearsal readiness, record observations, and verify cluster proof evidence."""

import argparse
import base64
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
import stat
import subprocess
import sys
import tempfile
import time
import uuid
import warnings
import zipfile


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
RELEASE_ARGUMENTS = ("control_node", "worker_node", "artifact", "artifact_sha256", "release_dir", "team_id")
S1_READINESS = "node-readiness.json"
S2_DEPLOYMENT_PREVIEW = "deployment-preview.json"
S2_DEPLOYMENT = "deployment.json"
S2_OBSERVATION = "deployment-observation.json"
S2_RECEIPTS = {S2_DEPLOYMENT_PREVIEW, S2_DEPLOYMENT, S2_OBSERVATION}
S2_REPLICAS = {("api", 0), ("db", 0), ("queue", 0), ("web", 0), ("web", 1)}
S4_INGRESS = "ingress-observation.json"
S5_CONTROL_SCAN = "control-redaction.json"
S5_WORKER_SCAN = "worker-redaction.json"
S5_GRANT = "secret-grant.json"
S5_BEFORE = "secret-status-before.json"
S5_AFTER = "secret-status-after.json"
S5_SCALE_DOWN = "secret-scale-down.json"
S5_WORKER_EVENTS = "secret-worker-events.json"
S5_RECEIPTS = {S5_CONTROL_SCAN, S5_WORKER_SCAN, S5_GRANT, S5_BEFORE, S5_AFTER, S5_SCALE_DOWN, S5_WORKER_EVENTS}
S5_SURFACES = {"logs": "logs.txt", "events": "events.jsonl", "state": "state.sqlite3", "diagnostics": "diagnostics.txt"}
S5_SIDECARS = {"stateWAL": "state.sqlite3-wal", "stateJournal": "state.sqlite3-journal"}
S5_SURFACE_LIMIT = 256 * 1024 * 1024
S7_LOGS = "replica-logs.json"
S7_EVENTS = "worker-events.json"
S7_CONTROL_AUDIT = "control-audit.json"
S7_WORKER_AUDIT = "worker-audit.json"
S7_RECEIPTS = {S7_LOGS, S7_EVENTS, S7_CONTROL_AUDIT, S7_WORKER_AUDIT}
S15_OBSERVATION = "relay-observation.json"
S15_RESPONSE = "relay-response.txt"
S15_CONTROL_AUDIT = "control-audit.json"
S15_WORKER_AUDIT = "worker-audit.json"
S15_RECEIPTS = {S15_OBSERVATION, S15_CONTROL_AUDIT, S15_WORKER_AUDIT}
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
WORKER_CLOCK_TOLERANCE_MS = 1_000
S10_RECEIPTS = {f"partition-{stage}.json" for stage in S10_STAGES} | {S10_TRAFFIC}
S11_PREVIEW = "restart-preview.json"
S11_INTERRUPTED = "restart-interrupted.json"
S11_RECOVERED = "restart-recovered.json"
S11_BEFORE = "restart-before.json"
S11_AFTER = "restart-after.json"
S11_RECEIPTS = {S11_PREVIEW, S11_INTERRUPTED, S11_RECOVERED, S11_BEFORE, S11_AFTER}
S12_REMOVAL = "node-remove.json"
S12_RESET_PREVIEW = "node-reset-preview.json"
S12_RESET_COMPLETION = "node-reset-completion.json"
S12_RECEIPTS = {S12_REMOVAL, S12_RESET_PREVIEW, S12_RESET_COMPLETION}
TIER_MODES = {"T2b": "rehearsal", "T3": "rehearsal", "T4": "live"}
HEX = re.compile(r"[0-9a-f]{64}")
ATTACHMENT = re.compile(r"[a-z][a-z0-9-]{0,60}\.(?:jsonl?|txt)")
SCREEN = re.compile(r"screen\.(?:mp4|mov)")
TOKEN = re.compile(rb"hwjoin1\.[A-Za-z0-9_-]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----")
TEXT_LIMIT = 4 * 1024 * 1024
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
    return {"mode": TIER_MODES[args.tier], "tier": args.tier, "artifactSHA256": measured, **nodes, "verifiedRelease": release}


def command_output(arguments, *, timeout, label, exit_codes=(0,)):
    return command_result(arguments, timeout=timeout, label=label, exit_codes=exit_codes)[1]


def command_result(arguments, *, timeout, label, exit_codes):
    deadline = time.monotonic() + timeout
    data = bytearray()
    try:
        with subprocess.Popen(
            arguments, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True,
        ) as process:
            try:
                with selectors.DefaultSelector() as selector:
                    selector.register(process.stdout, selectors.EVENT_READ)
                    while True:
                        remaining = deadline - time.monotonic()
                        if remaining <= 0 or not selector.select(remaining):
                            raise subprocess.TimeoutExpired(arguments, timeout)
                        chunk = os.read(process.stdout.fileno(), min(CHUNK, TEXT_LIMIT + 1 - len(data)))
                        if not chunk:
                            break
                        data.extend(chunk)
                        require(len(data) <= TEXT_LIMIT, f"{label} output has an invalid size")
                status = process.wait(timeout=max(0, deadline - time.monotonic()))
            except BaseException:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                raise
    except (OSError, subprocess.TimeoutExpired) as error:
        raise Rejected(f"could not run {label}") from error
    require(status in exit_codes, f"{label} did not pass")
    require(data, f"{label} output has an invalid size")
    return status, bytes(data)


def verified_release(args, artifact_sha256, artifact_size):
    require(re.fullmatch(r"[A-Z0-9]{10}", args.team_id), "expected a ten-character Developer ID team")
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
    return {"artifactKind": matches[0], "sourceCommit": commit, "releaseTag": tag, "packageVersion": version,
            "signerTeamIdentifier": args.team_id}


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
    require(roster.get("nextNodeName") is None and isinstance(roster.get("nodes"), list),
            "S1 requires a complete cluster roster")
    nodes = []
    for node in roster["nodes"]:
        require(isinstance(node, dict) and isinstance(node.get("nodeUUID"), str)
                and isinstance(node.get("versions"), dict), "S1 node status has invalid fields")
        uuid = node_id(node["nodeUUID"].lower())
        require(node.get("requiresReauthorization") is False and node.get("revokedAtMilliseconds") is None,
                f"S1 node {uuid} is not authorized")
        nodes.append({
            "nodeUUID": uuid, "role": node.get("role"), "condition": node.get("condition"),
            "productVersion": node["versions"].get("product"),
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
    require(isinstance(placement, dict) and set(placement) == {"projectUUID", "replicas"},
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

    plans = preview["nodePlans"]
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
    require(set(node_plans) == {replica["nodeUUID"] for replica in placements.values()},
            f"{label} node plans do not match the replica placements")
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


def observe_placement(hostwright, manifest, config):
    with open_regular(manifest) as source:
        require(0 < os.fstat(source.fileno()).st_size <= 1024 * 1024, "S2 manifest must be a bounded regular file")
    preview = decode(command_output(
        [hostwright, "up", str(manifest.resolve()), "--cluster", "--dry-run", "--json"],
        timeout=90, label="hostwright up --dry-run",
    ))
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


def workload_operation(hostwright, manifest, config, project, confirmation, operation, action):
    verb, kind = {"deploy": ("up", "deployment"), "teardown": ("down", "teardown")}[action]
    project = node_id(project)
    with open_regular(manifest) as source:
        require(0 < os.fstat(source.fileno()).st_size <= 1024 * 1024, f"{action} manifest must be a bounded regular file")
    if confirmation is not None:
        require(digest(confirmation), f"{action} requires an exact plan SHA-256")
        operation = node_id(operation)
    version = command_output([hostwright, "--version"], timeout=15, label="hostwright --version")
    require(version.decode().strip() == config["verifiedRelease"]["packageVersion"],
            f"{action} control CLI differs from the verified release")
    command = [hostwright, verb, str(manifest.resolve()), "--timeout", "30", "--parallelism", "1", "--json", "--cluster"]
    accepted_exits = (0, 1, 72) if action == "deploy" else (0, 72)
    preview_exit, preview_body = command_result(
        command + ["--dry-run"], timeout=120, label=f"hostwright {verb} --dry-run", exit_codes=accepted_exits
    )
    preview = decode(preview_body)
    if isinstance(preview, dict) and "placement" in preview:
        plan = placement_dry_run(preview, config, command=verb)
        require(plan["projectUUID"] == project, f"{action} preview differs from the expected project")
        observed = {key: plan[key] for key in ("operationUUID", "projectUUID", "clusterPlanSHA256")}
        observed.update(disposition="preview", nodePlans=plan["nodePlans"])
        if action == "deploy":
            observed["replicas"] = plan["replicas"]
        expected_workers = {entry["nodeUUID"] for entry in plan["nodePlans"]}
    else:
        observed = workload_receipt(preview, project, config, action)
        expected_workers = {entry["nodeUUID"] for entry in observed["nodes"]}
    preview_partial = 1 if action == "deploy" and "nodeOutcomes" in preview else 72
    require(preview_exit == (preview_partial if observed["disposition"] == "incomplete" else 0),
            f"{action} preview exit status disagrees with its outcomes")
    if confirmation is not None:
        require((operation, confirmation) == (observed["operationUUID"], observed["clusterPlanSHA256"]),
                f"{action} preview changed. Review the current operation and plan before confirming")
        verified_nodes = {entry["nodeUUID"] for entry in observed.get("nodes", ()) if entry["status"] == "executed"}
        confirmed_exit, confirmed_body = command_result(
            command + ["--confirm-plan", confirmation], timeout=120, label=f"hostwright {verb} --confirm-plan", exit_codes=accepted_exits
        )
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
    return {"schemaVersion": 1, "kind": f"hostwright-cluster-{kind}", "receiptBinding": config, **observed}


def open_regular(path, *, buffering=-1):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        require(stat.S_ISREG(os.fstat(fd).st_mode), "evidence inputs must be regular files")
        return os.fdopen(fd, "rb", buffering=buffering)
    except BaseException:
        os.close(fd)
        raise


def canary_values(prompt):
    if not prompt:
        return ()
    with warnings.catch_warnings():
        warnings.simplefilter("error", getpass.GetPassWarning)
        value = getpass.getpass("S5 disposable secret canary: ").encode()
    require(re.fullmatch(rb"[A-Za-z0-9_-]{16,1024}", value), "use a disposable canary of 16 through 1024 URL-safe characters")
    return (value, base64.b64encode(value), base64.urlsafe_b64encode(value).rstrip(b"="),
            value.decode("ascii").encode("utf-16-le"), value.decode("ascii").encode("utf-16-be"))


def inspect_stream(stream, limit, canaries, *, destination=None, read=False):
    length = 0
    sha = hashlib.sha256()
    suffix = b""
    captured = bytearray()
    overlap = max([128, *(len(secret) for secret in canaries)])
    while chunk := stream.read(CHUNK):
        length += len(chunk)
        require(length <= limit, "an evidence member is too large")
        sample = suffix + chunk
        require(not TOKEN.search(sample) and not any(secret in sample for secret in canaries), "credential found in evidence")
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
            "receiptBinding": config, "nodeUUID": node, "projectUUID": project, "surfaces": scanned}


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
    for filename, expected_node in ((S5_CONTROL_SCAN, config["controlNodeUUID"]), (S5_WORKER_SCAN, worker)):
        report = documents[filename]
        require(isinstance(report, dict) and report.keys() == {"schemaVersion", "kind", "receiptBinding", "nodeUUID", "projectUUID", "surfaces"}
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

    validate_secret_scale_down(receipt, documents, config, project, worker)


def exact_running_status(page, project, nodes, scenario):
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
        instance = reported_uuid(observation.get("runtimeInstanceUUID"))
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
        headers = {"Host": host}
        if websocket:
            nonce = base64.b64encode(os.urandom(16)).decode("ascii")
            headers.update({"Connection": "Upgrade", "Upgrade": "websocket", "Sec-WebSocket-Key": nonce,
                            "Sec-WebSocket-Version": "13"})
        initial.request("GET", "/proof-ws" if websocket else "/proof-http", headers=headers)
        with initial.getresponse() as response:
            expected = challenge.encode("ascii")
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
            return {"status": response.status, "responseSHA256": hashlib.sha256(observed).hexdigest()}
    finally:
        initial.close()


def observe_s4(hostwright, project, host, port, challenge, config):
    project = reported_uuid(project)
    require(project is not None and digest(challenge), "S4 needs a project UUID and a 64-digit hex challenge")
    ingress_target(host, port)
    before = read_project_status(hostwright, project, 0)
    _, replicas = exact_running_status(before, project, set(config["workerNodeUUIDs"]), "S4")
    require(len(replicas) == 1, "S4 needs one confirmed worker replica before probing")
    report = {
        "receiptBinding": {"scenarioID": "S4", **config},
        "projectUUID": project, "ingressHost": host, "loopbackPort": port, "challenge": challenge,
        "statusBefore": before,
        "http": ingress_probe(host, port, challenge, websocket=False),
        "websocket": ingress_probe(host, port, challenge, websocket=True),
        "statusAfter": read_project_status(hostwright, project, 0),
    }
    validate_ingress_observation(report, config)
    return report


def validate_ingress_observation(report, config):
    require(isinstance(report, dict)
            and report.get("receiptBinding") == {"scenarioID": "S4", **config},
            "S4 needs an ingress observation bound to this release and topology")
    project, challenge = reported_uuid(report.get("projectUUID")), report.get("challenge")
    require(project is not None and digest(challenge), "S4 needs a project UUID and a 64-digit hex challenge")
    ingress_target(report.get("ingressHost"), report.get("loopbackPort"))
    workers = set(config["workerNodeUUIDs"])
    before_operation, before = exact_running_status(report.get("statusBefore"), project, workers, "S4")
    after_operation, after = exact_running_status(report.get("statusAfter"), project, workers, "S4")
    require(before_operation == after_operation and len(before) == len(after) == 1 and before.keys() == after.keys(),
            "S4 needs one confirmed worker replica throughout both probes")
    original, final = next(iter(before.values())), next(iter(after.values()))
    require(final["observedAt"] >= original["observedAt"]
            and all(final[key] == original[key] for key in ("node", "placement", "instance", "generation")),
            "S4 worker placement changed during the probes")
    expected_digest = hashlib.sha256(challenge.encode("ascii")).hexdigest()
    for protocol, status in (("http", 200), ("websocket", 101)):
        require(report.get(protocol) == {"status": status, "responseSHA256": expected_digest},
                f"S4 {protocol} response does not prove the worker challenge")
    return original["node"]


def require_partition_roster(roster, source, condition, config):
    expected = {config["controlNodeUUID"]: "control", **dict.fromkeys(config["workerNodeUUIDs"], "worker")}
    require(isinstance(roster, dict) and roster.get("nextNodeName") is None
            and isinstance(roster.get("nodes"), list) and len(roster["nodes"]) == len(expected),
            "S10 needs the complete enrolled roster")
    observed = set()
    for row in roster["nodes"]:
        require(isinstance(row, dict), "S10 roster entry is malformed")
        node = reported_uuid(row.get("nodeUUID"))
        require(node in expected and node not in observed and row.get("role") == expected[node]
                and row.get("requiresReauthorization") is False and row.get("revokedAtMilliseconds") is None
                and isinstance(row.get("versions"), dict)
                and row["versions"].get("product") == config["verifiedRelease"]["packageVersion"]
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
    require(checks["superseded-stopped"] == "partition-recovered.json",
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
    recovered = documents["partition-recovered.json"]
    after_operation, after = exact_running_status(recovered.get("status"), project, nodes, "S10")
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
    during_operation, replacement = exact_running_status({**during, "replicas": available_rows}, project, nodes - {source}, "S10")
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


def validate_secret_scale_down(receipt, documents, config, project, worker):
    checks = receipt["checks"]
    require({S5_BEFORE, S5_AFTER, S5_SCALE_DOWN, S5_WORKER_EVENTS} <= documents.keys()
            and checks["delivered-after-grant"] == S5_WORKER_EVENTS and checks["removed-on-scale-down"] == S5_SCALE_DOWN,
            "S5 needs the worker event page, both status pages, and the confirmed scale-down receipt")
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

    page = documents[S5_WORKER_EVENTS]
    entries = page.get("events") if isinstance(page, dict) else None
    require(isinstance(entries, list) and 1 <= len(entries) <= 1000 and all(isinstance(entry, dict) for entry in entries)
            and page.get("kind") == "cluster.events" and page.get("schemaVersion") == 1
            and page.get("mode") == "cursor-page" and page.get("status") == "ready"
            and isinstance(page.get("nextCursor"), str) and entries[-1].get("cursor") == page["nextCursor"],
            "S5 requires a bounded local worker event page")
    delivered = set()
    revoked = set()
    for entry in entries:
        kind, operation = entry.get("type"), reported_uuid(entry.get("clusterOperationUUID"))
        if (kind, operation) not in {("cluster.secret.delivered", before_operation), ("cluster.secret.revoked", after_operation)}:
            continue
        raw = entry.get("payloadJSONRedacted")
        require(isinstance(raw, str) and len(raw.encode()) <= 2048, "S5 needs the redacted event payload")
        event = decode(raw.encode())
        require(isinstance(event, dict) and reported_uuid(event.get("nodeUUID")) == worker
                and reported_uuid(event.get("clusterOperationUUID")) == operation
                and isinstance(event.get("name"), str) and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]{0,127}", event["name"]),
                "S5 secret event does not identify the exact worker, operation, and secret name")
        (delivered if kind == "cluster.secret.delivered" else revoked).add(event["name"])
    require(delivered & revoked, "S5 needs matching delivery and scale-down revocation events")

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


def validate_deployment(receipt, documents, config):
    checks = receipt["checks"]
    require(S2_RECEIPTS <= documents.keys() and checks["confirmed-plan"] == S2_DEPLOYMENT,
            "S2 requires the deployment preview, completed receipt, and readiness observation")
    require(all(checks[check] == S2_OBSERVATION for check in ("all-replicas-ready", "placement-explanations")),
            "S2 readiness and placement checks must reference the deployment observation")
    plan = deployment_plan(documents[S2_DEPLOYMENT_PREVIEW], documents[S2_DEPLOYMENT], config)
    validate_s2_observation(documents[S2_OBSERVATION], plan, config)


def parse_deployment_preview(preview, config, scenario):
    common = {"schemaVersion": 1, "kind": "hostwright-cluster-deployment", "receiptBinding": config}
    identity = {"operationUUID", "projectUUID", "clusterPlanSHA256"}
    require(preview.keys() == common.keys() | identity | {"disposition", "nodePlans", "replicas"}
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
    require(receipt.keys() == common.keys() | {"disposition", "nodes"} and all(receipt[key] == value for key, value in common.items()),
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


def deployment_plan(preview, completed, config):
    plan = parse_deployment_preview(preview, config, "S2")
    placements = {(replica["service"], replica["replicaIndex"]): replica["nodeUUID"] for replica in plan["replicas"]}
    require(placements.keys() == S2_REPLICAS
            and placements["db", 0] == config["controlNodeUUID"]
            and placements["queue", 0] in config["workerNodeUUIDs"]
            and placements["web", 0] != placements["web", 1],
            "S2 requires web replicas on different nodes, db on the control Mac, and queue on a worker")
    require(completed == {
        "schemaVersion": 1, "kind": "hostwright-cluster-deployment", "receiptBinding": config,
        **{key: plan[key] for key in ("operationUUID", "projectUUID", "clusterPlanSHA256")},
        "disposition": "completed",
        "nodes": [{"nodeUUID": item["nodeUUID"], "status": "executed"} for item in plan["nodePlans"]],
    }, "S2 completion must match the exact preview operation, plan, and executed nodes")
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
    return readiness == "running-without-health-checks" and health in (
        {"availability": "not-configured"}, {"availability": "unsupported"},
    )


def matches_deployment_status(page, plan):
    return (isinstance(page, dict) and page.get("kind") == "status.cluster.project"
            and page.get("operationKind") == "up"
            and reported_uuid(page.get("projectUUID")) == plan["projectUUID"]
            and reported_uuid(page.get("operationUUID")) == plan["operationUUID"])


def validate_replica_status_pages(pages, plan, outcomes, scenario, *, require_readiness=False, require_native_instance=False):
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
                instance = reported_uuid(sample.get("runtimeInstanceUUID"))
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
                "statusPages", "explanations", "startedAtMilliseconds", "finishedAtMilliseconds"}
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
    explanations = report["explanations"]
    require(isinstance(explanations, dict) and explanations.keys() == {service for service, _ in replicas},
            "S2 needs one confirmed placement explanation per service")
    for service, page in explanations.items():
        require(isinstance(page, dict) and page.get("kind") == "placement.explain" and page.get("source") == "confirmed"
                and reported_uuid(page.get("projectUUID")) == plan["projectUUID"] and page.get("service") == service
                and page.get("nextReplica") is None and isinstance(page.get("replicas"), list),
                "S2 explanation does not identify the confirmed project and service")
        expected = [row for row in plan["replicas"] if row["service"] == service]
        expected.sort(key=lambda row: row["replicaIndex"])
        actual = page["replicas"]
        require(len(actual) == len(expected), "S2 explanation has the wrong replica count")
        for row, replica in zip(actual, expected):
            require(isinstance(row, dict) and row.get("serviceName") == service
                    and type(row.get("replicaIndex")) is int and row["replicaIndex"] == replica["replicaIndex"]
                    and type(row.get("epoch")) is int and row["epoch"] == replica["epoch"]
                    and reported_uuid(row.get("nodeUUID")) == replica["nodeUUID"],
                    "S2 explanation disagrees with the confirmed placement")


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


def observe_s2(hostwright, manifest, capture, config):
    def read_receipt(name):
        with open_regular(capture / "S2" / name) as source:
            _, data = inspect_stream(source, TEXT_LIMIT, (), read=True)
        return decode(data)

    with open_regular(manifest) as source:
        require(0 < os.fstat(source.fileno()).st_size <= 1024 * 1024, "S2 manifest must be a bounded regular file")
    plan = deployment_plan(read_receipt(S2_DEPLOYMENT_PREVIEW), read_receipt(S2_DEPLOYMENT), config)
    version = command_output([hostwright, "--version"], timeout=15, label="hostwright --version")
    require(version.decode().strip() == config["verifiedRelease"]["packageVersion"],
            "installed Hostwright version does not match the verified release")
    started = time.time_ns() // 1_000_000
    pages = capture_replica_status(hostwright, plan, "S2")
    finished = time.time_ns() // 1_000_000
    explanations = {}
    for service in sorted({service for service, _ in S2_REPLICAS}):
        explanations[service] = decode(command_output(
            [hostwright, "explain", "placement", service, "--config", str(manifest.resolve()), "--json"],
            timeout=30, label=f"hostwright explain placement {service}",
        ))
    report = {**s2_observation_binding(plan, config), "statusPages": pages, "explanations": explanations,
              "startedAtMilliseconds": started, "finishedAtMilliseconds": finished}
    validate_s2_observation(report, plan, config)
    require(matches_deployment_status(read_project_status(hostwright, plan["projectUUID"], 0), plan),
            "S2 confirmed operation changed while reading placement explanations")
    return report


def restart_observation_binding(plan, config, stage):
    return {"schemaVersion": 1, "kind": "hostwright-cluster-restart-observation", "receiptBinding": config, "stage": stage,
            **{key: plan[key] for key in ("operationUUID", "projectUUID", "clusterPlanSHA256")}}


def validate_restart_observation(report, plan, config, stage, outcomes):
    binding = restart_observation_binding(plan, config, stage)
    require(report.keys() == binding.keys() | {"statusPages"} and all(report[key] == value for key, value in binding.items()),
            "S11 observation does not match the exact operation and restart stage")
    return validate_replica_status_pages(report["statusPages"], plan, outcomes, "S11", require_native_instance=True)


def observe_s11(hostwright, capture, config, stage):
    def read_receipt(name):
        with open_regular(capture / "S11" / name) as source:
            _, data = inspect_stream(source, TEXT_LIMIT, (), read=True)
        return decode(data)

    plan = parse_deployment_preview(read_receipt(S11_PREVIEW), config, "S11")
    receipt = read_receipt(S11_INTERRUPTED if stage == "before" else S11_RECOVERED)
    outcomes = require_deployment_outcomes(receipt, plan, config, "S11")
    require(receipt["disposition"] == ("incomplete" if stage == "before" else "completed")
            and "executed" in outcomes.values(), "S11 stage and operation outcome disagree")
    version = command_output([hostwright, "--version"], timeout=15, label="hostwright --version")
    require(version.decode().strip() == config["verifiedRelease"]["packageVersion"],
            "S11 control CLI differs from the verified release")
    report = {**restart_observation_binding(plan, config, stage), "statusPages": capture_replica_status(hostwright, plan, "S11")}
    validate_restart_observation(report, plan, config, stage, outcomes)
    return report


def validate_restart(receipt, documents, config):
    require(S11_RECEIPTS <= documents.keys(), "S11 requires the preview, interrupted and recovered receipts, and both status observations")
    checks = receipt["checks"]
    require(checks["exact-operation-resumed"] == S11_RECOVERED and checks["no-duplicates"] == S11_AFTER
            and checks["worker-restarted"] != checks["control-restarted"]
            and all(checks[check] not in S11_RECEIPTS for check in ("worker-restarted", "control-restarted")),
            "S11 needs exact recovery, replica status, and separate restart evidence for each daemon")
    plan = parse_deployment_preview(documents[S11_PREVIEW], config, "S11")
    before = require_deployment_outcomes(documents[S11_INTERRUPTED], plan, config, "S11")
    after = require_deployment_outcomes(documents[S11_RECOVERED], plan, config, "S11")
    require("executed" in before.values() and any(status != "executed" for status in before.values())
            and all(status == "executed" for status in after.values()),
            "S11 requires a partly executed operation followed by completion")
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


def drain_status(page, project, service=None):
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
            "S9 needs a running observation of the exact placement")
    return replica


def validate_drain(receipt, documents, config):
    require(S9_RECEIPTS <= documents.keys() and receipt["checks"] == {
        "stateless-moved": S9_COMPLETION, "stateful-refusal": S9_QUEUE_REFUSAL, "uncordon": S9_UNCORDON,
    }, "S9 needs the exact drain, queue refusal, and uncordon attachments")
    preview = documents[S9_PREVIEW]
    identity = ("projectUUID", "sourceNodeUUID", "operationUUID", "confirmationSHA256")
    require(isinstance(preview, dict) and preview.keys() == {"kind", "moves", *identity}
            and preview["kind"] == "node.drain.project-preview"
            and isinstance(preview["moves"], list) and len(preview["moves"]) == 1 and digest(preview["confirmationSHA256"]),
            "S9 needs a single-move fenced drain preview")
    project, source, operation = (reported_uuid(preview[key]) for key in identity[:3])
    require(project and operation and source in config["workerNodeUUIDs"] and source in receipt["nodeEvidence"],
            "S9 requires the exact project, operation, and enrolled source worker")
    before = drain_status(documents[S9_BEFORE], project)
    after = drain_status(documents[S9_AFTER], project, before["service"])
    move = preview["moves"][0]
    require(isinstance(move, dict) and move.keys() == {"serviceName", "replicaIndex", "nodeUUID", "epoch"}
            and before["service"] == move["serviceName"] and type(move["replicaIndex"]) is int and move["replicaIndex"] == 0
            and type(move["epoch"]) is int and 1 < move["epoch"] < 2**63,
            "S9 drain preview does not move the original replica")
    destination = reported_uuid(move["nodeUUID"])
    require(destination in {config["controlNodeUUID"], *config["workerNodeUUIDs"]} and destination != source
            and {config["controlNodeUUID"], destination} <= receipt["nodeEvidence"].keys()
            and reported_uuid(before["nodeUUID"]) == source and reported_uuid(after["nodeUUID"]) == destination
            and reported_uuid(before["placementID"]) == s2_placement_id(project, before["service"], 0, source, move["epoch"] - 1)
            and reported_uuid(after["placementID"]) == s2_placement_id(project, after["service"], 0, destination, move["epoch"])
            and reported_uuid(documents[S9_BEFORE]["operationUUID"]) != operation
            and reported_uuid(documents[S9_AFTER]["operationUUID"]) == operation,
            "S9 running placement did not move from the source to the previewed destination")
    completion = documents[S9_COMPLETION]
    require(isinstance(completion, dict) and completion.keys() == {"kind", "nodeOutcomes", *identity}
            and completion["kind"] == "node.drain.project"
            and all(reported_uuid(completion[key]) == reported_uuid(preview[key]) for key in identity[:3])
            and completion["confirmationSHA256"] == preview["confirmationSHA256"],
            "S9 confirmed drain does not match the preview")
    outcomes = completion["nodeOutcomes"]
    require(isinstance(outcomes, dict) and outcomes.keys() == {destination}
            and isinstance(outcomes[destination], dict) and outcomes[destination].get("status") == "executed",
            "S9 confirmed drain did not execute the destination assignment")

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
            and old["observation"].get("runtimeInstanceUUID") == current["observation"].get("runtimeInstanceUUID")
            and old["observation"]["observedAtMilliseconds"] < current["observation"]["observedAtMilliseconds"],
            "S9 stateful queue did not retain its original running assignment")
    require(documents[S9_QUEUE_REFUSAL] == {
        "kind": "error", "code": "HW-SECURITY-001", "exitCode": 71,
        "message": "Drain is held for stateful or secret-using service 'queue'.",
    }, "S9 needs the queue-specific stateful drain refusal")
    uncordon = documents[S9_UNCORDON]
    require(isinstance(uncordon, dict) and uncordon.keys() == {"kind", "nodeUUID", "cordoned"}
            and uncordon["kind"] == "node.uncordon" and uncordon["nodeUUID"] == source and uncordon["cordoned"] is False,
            "S9 needs successful uncordon of the same worker")
    scheduling = placement_dry_run(documents[S9_SCHEDULING], config)
    require(scheduling["projectUUID"] not in {project, queue_project}
            and any(replica["nodeUUID"] == source for replica in scheduling["replicas"]),
            "S9 needs a fresh scheduling preview using the uncordoned worker")


def validate_removal_and_reset(receipt, documents, config):
    require(S12_RECEIPTS <= documents.keys(), "S12 requires node remove, reset preview and reset completion JSON")
    checks = receipt["checks"]
    require(checks["credentials-revoked"] == S12_REMOVAL
            and all(checks[check] not in S12_RECEIPTS for check in ("active-stream-closed", "reconnect-refused", "owned-only-reset")),
            "S12 requires separate observations of stream closure, reconnect refusal and scoped cleanup")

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
            and digest(preview["planSHA256"]) and type(preview["targets"]) is int and 0 <= preview["targets"] < 2**63,
            "S12 reset preview must identify the revoked worker and an exact cleanup plan")
    require(documents[S12_RESET_COMPLETION] == {
        "kind": "node.reset", "disposition": "completed", "nodeUUID": worker, "planSHA256": preview["planSHA256"],
    }, "S12 reset must complete the exact previewed worker plan")


def s8_status(page, plan, placements, manifest):
    require(isinstance(page, dict) and page.get("kind") == "status.cluster.project"
            and reported_uuid(page.get("projectUUID")) == plan["projectUUID"]
            and reported_uuid(page.get("operationUUID")) == plan["operationUUID"]
            and page.get("nextReplicaOffset") is None and page.get("appliedManifestSHA256") == manifest
            and isinstance(page.get("replicas"), list) and len(page["replicas"]) == 2,
            "S8 requires a complete project status page for the exact operation and applied revision")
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
            samples[index] = (None, None, False, None)
            continue
        require(isinstance(sample, dict) and row.get("observationStatus") == "observed"
                and type(sample.get("observedAtMilliseconds")) is int and 0 < sample["observedAtMilliseconds"] < 2**64,
                "S8 needs timestamped runtime observations")
        lifecycle = sample.get("lifecycle")
        healthy = lifecycle == "running" and sample.get("health") == {"availability": "available", "state": "healthy"}
        samples[index] = (reported_uuid(sample.get("resourceUUID")), sample["observedAtMilliseconds"], healthy, lifecycle)
    return samples


def validate_rolling_update(receipt, report, config):
    checks = receipt.get("checks")
    require(isinstance(checks, dict) and checks == dict.fromkeys(CHECKS["S8"], S8_ROLLOUT) and isinstance(report, dict),
            "S8 needs the rollout observation for both checks")
    require(report.keys() == {"schemaVersion", "receiptBinding", "deploymentPreview", "deployment", "before", "waves"}
            and type(report["schemaVersion"]) is int and report["schemaVersion"] == 1 and report["receiptBinding"] == config,
            "S8 rollout observation does not match the evidence format or release binding")
    require(isinstance(report["deploymentPreview"], dict) and isinstance(report["deployment"], dict),
            "S8 needs the deployment preview and completion receipts")
    plan = parse_deployment_preview(report["deploymentPreview"], config, "S8")
    outcomes = require_deployment_outcomes(report["deployment"], plan, config, "S8")
    require(len(plan["replicas"]) == 2 and all(row["service"] == "web" for row in plan["replicas"])
            and {row["replicaIndex"] for row in plan["replicas"]} == {0, 1}
            and len(outcomes) == 2 and all(status == "executed" for status in outcomes.values())
            and isinstance(receipt.get("nodeEvidence"), dict) and outcomes.keys() <= receipt["nodeEvidence"].keys(),
            "S8 requires a completed two-replica web deployment and ledger evidence on both assigned nodes")
    generations = {row["nodeUUID"]: row["assignmentGeneration"] for row in plan["nodePlans"]}
    placements = {row["replicaIndex"]: {"serviceName": "web", "replicaIndex": row["replicaIndex"],
                                      "nodeUUID": row["nodeUUID"], "epoch": row["epoch"],
                                      "generation": generations[row["nodeUUID"]]} for row in plan["replicas"]}
    before = s8_status(report["before"], plan, placements, None)
    for index, (resource, _, healthy, _) in before.items():
        row = placements[index]
        require(healthy and resource == s2_placement_id(plan["projectUUID"], "web", index, row["nodeUUID"], row["epoch"]),
                "S8 baseline must show both original replicas healthy")
    waves = report["waves"]
    require(isinstance(waves, list) and len(waves) == 2, "S8 needs two single-replica waves to preserve one available web replica")
    approvals = set()
    used_resources = {sample[0] for sample in before.values()}
    promoted = set()
    desired = None
    minimum_available = None
    for ordinal, captured in enumerate(waves):
        require(isinstance(captured, dict) and captured.keys() == {"preview", "confirmation", "during", "after"},
                "S8 wave needs its preview, confirmation, and runtime observations")
        preview, confirmation = captured["preview"], captured["confirmation"]
        require(isinstance(preview, dict) and isinstance(confirmation, dict), "S8 needs wave CLI receipts")
        approval = preview.get("approvalSHA256")
        manifest = preview.get("desiredManifestSHA256")
        assignment_generations = preview.get("assignmentGenerations")
        require(preview.get("kind") == "cluster.update.wave-preview"
                and reported_uuid(preview.get("projectUUID")) == plan["projectUUID"]
                and reported_uuid(preview.get("baseOperationUUID")) == plan["operationUUID"]
                and preview.get("baseClusterPlanSHA256") == plan["clusterPlanSHA256"]
                and isinstance(assignment_generations, dict)
                and all(type(value) is int for value in assignment_generations.values())
                and {reported_uuid(key): value for key, value in assignment_generations.items()} == generations
                and len(assignment_generations) == len(generations)
                and digest(approval) and approval not in approvals and digest(preview.get("waveEvidenceSHA256"))
                and digest(manifest) and (desired is None or manifest == desired),
                "S8 wave preview must bind a unique approval to the original plan, generations, and desired revision")
        approvals.add(approval)
        desired = manifest

        wave = preview.get("wave")
        workers = wave.get("workers") if isinstance(wave, dict) else None
        require(isinstance(workers, list) and len(workers) == 1 and isinstance(workers[0], dict) and wave.get("status") == "planned",
                "S8 each wave must target exactly one node")
        targets = workers[0].get("replicas")
        require(isinstance(targets, list) and len(targets) == 1 and isinstance(targets[0], dict),
                "S8 each wave must target exactly one replica")
        target = targets[0]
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
        committed = desired if ordinal == len(waves) - 1 else None
        require(confirmation.get("kind") == "cluster.update.wave-confirmation"
                and reported_uuid(confirmation.get("projectUUID")) == plan["projectUUID"]
                and reported_uuid(confirmation.get("baseOperationUUID")) == plan["operationUUID"]
                and confirmation.get("approvalSHA256") == approval
                and confirmation.get("replicas") == [{"placement": placement, "phase": "completed"}]
                and confirmation.get("committedManifestSHA256") == committed,
                "S8 confirmation must complete the exact preview and commit the revision only in the final wave")

        samples = captured["during"]
        require(isinstance(samples, list) and 1 <= len(samples) <= 256, "S8 needs bounded status observations during each wave")
        peer_time = before[peer][1]
        last_stop = before[index][1]
        for page in samples:
            current = s8_status(page, plan, placements, None)
            resource, observed_at, healthy, _ = current[peer]
            require(healthy and resource == before[peer][0] and observed_at > peer_time,
                    "S8 disruption budget requires a fresh healthy observation of the untouched replica in every sample")
            require(sum(sample[2] for sample in current.values()) >= minimum_available,
                    "S8 observations cross the preview's availability floor")
            peer_time = observed_at
            resource, observed_at, _, lifecycle = current[index]
            if resource == before[index][0] and lifecycle == "stopped":
                last_stop = max(last_stop, observed_at)
        require(last_stop > before[index][1], "S8 needs an observation of the exact predecessor stopped during each wave")

        after = s8_status(captured["after"], plan, placements, committed)
        require(all(resource and healthy and observed_at > before[key][1]
                    for key, (resource, observed_at, healthy, _) in after.items())
                and after[peer][0] == before[peer][0] and after[peer][1] > peer_time
                and after[index][0] not in used_resources and after[index][1] > last_stop,
                "S8 needs fresh healthy replicas after each wave, with only the approved target replaced")
        before = after
        used_resources.add(after[index][0])
        promoted.add(index)


def assemble_s8(capture, tier):
    def read(name):
        with open_regular(capture / name) as source:
            _, data = inspect_stream(source, TEXT_LIMIT, (), read=True)
        return data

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


def s7_audit_records(document, head_sha256, request, assignment, target, phases):
    records = [record for record in audit_export_records(document, head_sha256, "S7")
               if record.get("requestID") == request]
    require([record.get("outcome") for record in records] == list(phases), "S7 audit phases do not match the log request")
    require(all(record.get("action") == "operation" and record.get("reasonCode") == f"cluster.logs.{phase}"
                and record.get("operationRef") == assignment and record.get("target") == target
                and isinstance(record.get("payloadDigest"), str) and record["payloadDigest"].startswith("sha256:")
                and digest(record["payloadDigest"][7:])
                and isinstance(record.get("planRef"), str) and record["planRef"].startswith("sha256:")
                and digest(record["planRef"][7:])
                for record, phase in zip(records, phases)), "S7 audit record differs from the log request")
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


def validate_operator_observability(receipt, documents, config):
    checks = receipt["checks"]
    require(checks["worker-logs"] == S7_LOGS and checks["worker-events"] == S7_EVENTS
            and checks["correlated-audit-chains"] == S7_CONTROL_AUDIT
            and checks["worker-exec"] not in S7_RECEIPTS and S7_RECEIPTS <= documents.keys(),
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
    control_records = s7_audit_records(
        documents[S7_CONTROL_AUDIT], nodes[control]["auditHeadSHA256"], request, assignment, target, ("issued", "succeeded"),
    )
    worker_records = s7_audit_records(
        documents[S7_WORKER_AUDIT], nodes[worker]["auditHeadSHA256"], request, assignment, target, ("accepted", "succeeded"),
    )
    require(len(control_records) == 1 and control_records == worker_records, "S7 audit payload or plan digests differ")


def validate_star_relay(receipt, documents, members, config):
    response = members.get(f"S15/{S15_RESPONSE}")
    require(receipt["checks"]["worker-to-worker-via-control"] == S15_OBSERVATION
            and S15_RECEIPTS <= documents.keys() and response,
            "S15 needs a relay observation, response, and both audit exports")
    observation = documents[S15_OBSERVATION]
    fields = {"schemaVersion", "kind", "receiptBinding", "sourceWorkerUUID", "destinationWorkerUUID",
              "operationUUID", "requestUUID", "responseSHA256"}
    require(isinstance(observation, dict) and observation.keys() == fields
            and observation["schemaVersion"] == 1 and observation["kind"] == "hostwright-cluster-star-relay-observation"
            and observation["receiptBinding"] == receipt["receiptBinding"],
            "S15 relay observation does not match the verified release, tier, and topology")
    source = reported_uuid(observation["sourceWorkerUUID"])
    destination = reported_uuid(observation["destinationWorkerUUID"])
    operation = reported_uuid(observation["operationUUID"])
    request = reported_uuid(observation["requestUUID"])
    workers = config["workerNodeUUIDs"]
    require(source in workers and destination in workers and source != destination,
            "S15 needs two distinct enrolled workers")
    require(operation and request and operation != request, "S15 needs the assignment operation and service-open request")
    require(observation["responseSHA256"] == response["sha256"], "S15 relay response digest differs")
    nodes = receipt["nodeEvidence"]
    control = config["controlNodeUUID"]
    control_head = nodes[control]["auditHeadSHA256"]
    destination_head = nodes[destination]["auditHeadSHA256"]
    require(control_head != destination_head, "S15 needs distinct control and destination audit heads")

    target = f"cluster.node.{destination}.service"
    digests = set()
    for filename, head, side, subject, phases in (
        (S15_CONTROL_AUDIT, control_head, "control", source, ("issued", "verified")),
        (S15_WORKER_AUDIT, destination_head, "worker", control, ("accepted", "prepared")),
    ):
        records = [record for record in audit_export_records(documents[filename], head, "S15")
                   if reported_uuid(record.get("requestID")) == request]
        require([record.get("outcome") for record in records] == list(phases),
                f"S15 {side} audit phases do not match a successful service open")
        for record, phase in zip(records, phases):
            require(record.get("action") == "operation"
                    and record.get("reasonCode") == f"cluster.service-open.{side}.{phase}"
                    and reported_uuid(record.get("operationRef")) == operation
                    and reported_uuid(record.get("subjectID")) == subject and record.get("target") == target,
                    f"S15 {side} audit record differs from the observed relay")
            payload_digest, plan_ref = record.get("payloadDigest"), record.get("planRef")
            require(all(isinstance(value, str) and value.startswith("sha256:") and digest(value[7:])
                        for value in (payload_digest, plan_ref)), "S15 requires canonical payload and plan digests")
            digests.add((payload_digest, plan_ref))
    require(len(digests) == 1, "S15 audit payload or plan digests differ")


def validate_measurement(report, config):
    require(report.get("schemaVersion") == 1 and report.get("kind") == "hostwright-cluster-network-measurement"
            and report.get("tier") == config["tier"] and report.get("artifactSHA256") == config["artifactSHA256"]
            and digest(report.get("probeInstanceSHA256")),
            "S14 measurement binding mismatch")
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
    require(report.get("relayMedianLatencyDeltaMilliseconds") == delta, "S14 relay latency difference is inconsistent")


def collect_scenario(config, scenario, names, open_member, canaries, output=None):
    require({"scenario.json", "transcript.txt"} <= names and 2 <= len(names) <= MAX_ATTACHMENTS,
            f"{scenario} has missing or excessive evidence files")
    require(all(ATTACHMENT.fullmatch(name) or SCREEN.fullmatch(name) for name in names), f"{scenario} has an unsupported evidence filename")
    documents = {}
    members = {}
    for name in sorted(names):
        member = f"{scenario}/{name}"
        is_video = SCREEN.fullmatch(name) is not None
        read = (name == "scenario.json" or (scenario, name) in (("S1", S1_READINESS), ("S14", "measurement.json"))
                or (scenario == "S2" and name in S2_RECEIPTS) or (scenario == "S11" and name in S11_RECEIPTS)
                or (scenario == "S4" and name == S4_INGRESS)
                or (scenario == "S5" and name in S5_RECEIPTS)
                or (scenario == "S7" and name in S7_RECEIPTS)
                or (scenario == "S9" and name in S9_RECEIPTS)
                or (scenario == "S10" and name in S10_RECEIPTS)
                or (scenario == "S15" and name in S15_RECEIPTS)
                or (scenario == "S8" and name == S8_ROLLOUT) or (scenario == "S12" and name in S12_RECEIPTS))
        limit = VIDEO_LIMIT if is_video else TEXT_LIMIT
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
    receipt = documents["scenario.json"]
    outcome = validate_scenario(scenario, receipt, names, config)
    if scenario == "S1" and outcome == "passed":
        checks = receipt["checks"]
        require(checks["nodes-ready"] == checks["same-release"] == S1_READINESS,
                "S1 readiness and version checks require the node-readiness observation")
        require(checks["clean-installs"] != S1_READINESS, "S1 needs separate evidence of clean installations")
        validate_readiness(documents[S1_READINESS], config)
    if scenario == "S2" and outcome == "passed":
        validate_deployment(receipt, documents, config)
    if scenario == "S4" and outcome == "passed":
        require(set(receipt["checks"].values()) == {S4_INGRESS}, "S4 needs the ingress observation for both checks")
        worker = validate_ingress_observation(documents.get(S4_INGRESS), config)
        require({config["controlNodeUUID"], worker} <= receipt["nodeEvidence"].keys(),
                "S4 needs evidence from the control node and the observed worker")
    if scenario == "S5" and outcome == "passed":
        validate_secret_surface_scans(receipt, documents, config)
    if scenario == "S7" and outcome == "passed":
        validate_operator_observability(receipt, documents, config)
    if scenario == "S8" and outcome == "passed":
        validate_rolling_update(receipt, documents.get(S8_ROLLOUT), config)
    if scenario == "S9" and outcome == "passed":
        validate_drain(receipt, documents, config)
    if scenario == "S10" and outcome == "passed":
        validate_partition(receipt, documents, config)
    if scenario == "S11" and outcome == "passed":
        validate_restart(receipt, documents, config)
    if scenario == "S12" and outcome == "passed":
        validate_removal_and_reset(receipt, documents, config)
    if scenario == "S14" and outcome == "passed":
        measurement = documents.get(receipt["checks"]["direct-and-relayed-measurements"])
        require(measurement is not None, "S14 needs the measurement harness JSON")
        validate_measurement(measurement, config)
    if scenario == "S15" and outcome == "passed":
        validate_star_relay(receipt, documents, members, config)
    return outcome, members


def collect(config, files, open_member, canaries, output=None):
    index = {"schemaVersion": 1, **config, "scenarios": {}, "members": {}}
    required = set(CHECKS)
    if len(config["workerNodeUUIDs"]) == 1:
        required.remove("S15")
        index["scenarios"]["S15"] = "unproved-two-node-topology"
    require(files.keys() == required, "scenario set differs from the declared topology")
    for scenario in CHECKS:
        if scenario in required:
            outcome, members = collect_scenario(config, scenario, files[scenario], open_member, canaries, output)
            index["scenarios"][scenario] = outcome
            index["members"].update(members)
    return index


def seal(args, config, canaries):
    require(canaries, "sealing requires the disposable S5 canary")
    require(args.capture.is_dir() and not args.capture.is_symlink(), "capture must be a real directory")
    files = {}
    for directory in args.capture.iterdir():
        require(directory.is_dir() and not directory.is_symlink() and directory.name in CHECKS, "unexpected capture directory entry")
        files[directory.name] = {file.name for file in directory.iterdir()}
    with tempfile.TemporaryDirectory(prefix=".cluster-proof-", dir=args.bundle.parent) as private:
        temporary = Path(private) / "bundle.zip"
        with zipfile.ZipFile(temporary, "x") as archive:
            index = collect(config, files, lambda member: open_regular(args.capture / member), canaries, output=archive)
            archive.writestr("index.json", encoded(index))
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


def verify(args, config, canaries):
    with open_regular(args.bundle, buffering=0) as raw, ProofBundleReader(raw) as bundle, zipfile.ZipFile(bundle) as archive:
        entries = archive.infolist()
        require(1 <= len(entries) <= len(CHECKS) * MAX_ATTACHMENTS + 1, "unexpected evidence member count")
        require(len({entry.filename for entry in entries}) == len(entries), "duplicate archive member")
        require(all(entry.compress_type == zipfile.ZIP_STORED and not entry.is_dir() and entry.flag_bits & 1 == 0 for entry in entries),
                "archive contains unsupported entries")
        files = {}
        for entry in entries:
            name = entry.filename.rsplit("/", 1)[-1]
            limit = VIDEO_LIMIT if SCREEN.fullmatch(name) else TEXT_LIMIT
            require(0 < entry.file_size <= limit, "an evidence member has an invalid size")
            if entry.filename != "index.json":
                parts = entry.filename.split("/")
                require(len(parts) == 2 and parts[0] in CHECKS, "unexpected archive member path")
                files.setdefault(parts[0], set()).add(parts[1])
        # ZIP_STORED preserves payload bytes; scanning the container also covers metadata and padding.
        bundle.seek(0)
        inspect_stream(bundle, sum(entry.file_size for entry in entries) + ZIP_METADATA_LIMIT, canaries)
        with archive.open("index.json") as source:
            _, data = inspect_stream(source, TEXT_LIMIT, canaries, read=True)
        index = collect(config, files, archive.open, canaries)
        require(data == encoded(index), "evidence index, member digest, or scenario outcome differs")
        return index


def scenario_state(state, reason, **details):
    return {"state": state, "reason": reason, **details}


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
    if args.probe:
        if config is None:
            readiness = scenario_state("blocked", "verified-release-required")
        else:
            try:
                observation = observe_s1(args.hostwright, config)
                readiness = scenario_state("checked", "readiness-observed", observation=observation)
            except Rejected as error:
                readiness = scenario_state("blocked", "cluster-readiness-unverified", message=str(error))
            except (ValueError, OSError, KeyError, TypeError):
                readiness = scenario_state("blocked", "cluster-readiness-unverified")
    if args.manifest:
        if readiness["state"] == "checked":
            try:
                observation = observe_placement(args.hostwright, args.manifest, config)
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
            results[scenario] = assess_capture(scenario, directory, config, canaries, details)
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
                              "capture": capture_state, **({"placementDryRun": placement} if placement else {})},
            "scenarios": results}


def assess_capture(scenario, directory, config, canaries, details):
    names = set()
    try:
        require(directory.is_dir() and not directory.is_symlink(), f"{scenario} capture must be a real directory")
        for path in directory.iterdir():
            names.add(path.name)
            require(len(names) <= MAX_ATTACHMENTS, f"{scenario} has excessive evidence files")
        outcome, members = collect_scenario(config, scenario, names, lambda member: open_regular(directory.parent / member), canaries)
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
    parser.add_argument("action", choices=("preflight", "rehearse", "observe-s1", "observe-s2", "observe-s4", "observe-s10", "observe-s10-traffic",
                                           "observe-s11", "assemble-s8", "scan-s5",
                                           "deploy", "teardown", "seal", "verify"),
                        help="deploy and teardown preview or confirm the exact proof project")
    parser.add_argument("--tier", choices=TIER_MODES, required=True)
    parser.add_argument("--control-node")
    parser.add_argument("--worker-node", action="append")
    parser.add_argument("--artifact", type=Path)
    parser.add_argument("--artifact-sha256")
    parser.add_argument("--release-dir", type=Path)
    parser.add_argument("--team-id")
    parser.add_argument("--dist-tool", default="hostwright-dist")
    parser.add_argument("--hostwright", default="hostwright", help="control CLI for readiness, deployment, and teardown")
    parser.add_argument("--bundle", type=Path)
    parser.add_argument("--capture", type=Path)
    parser.add_argument("--prompt-canary", action="store_true", help="repeat the disposable S5 canary scan during rehearsal or verification")
    parser.add_argument("--probe", action="store_true", help="collect a signed-release-bound readiness observation on the control Mac")
    parser.add_argument("--manifest", type=Path, help="proof manifest for S2, deployment, or teardown")
    parser.add_argument("--project", help="exact proof project UUID for deployment, teardown, or ingress observation")
    parser.add_argument("--operation", help="operation UUID from the deployment or teardown preview")
    parser.add_argument("--confirm-plan", help="plan SHA-256 from the deployment or teardown preview")
    parser.add_argument("--restart-stage", choices=("before", "after"), help="S11 observation before or after daemon recovery")
    parser.add_argument("--ingress-host", help="Host header for the S4 loopback ingress listener")
    parser.add_argument("--ingress-port", type=int, help="local ingress listener port for S4")
    parser.add_argument("--ingress-challenge", help="nonsecret 64-digit hex challenge served by the S4 workload")
    parser.add_argument("--partition-stage", choices=S10_STAGES, help="S10 observation phase")
    parser.add_argument("--partition-worker", help="UUID of the S10 source worker")
    parser.add_argument("--source-instance", help="original native web instance UUID for the S10 traffic probe")
    parser.add_argument("--source-address", help="private IPv4 address of the original S10 web instance")
    parser.add_argument("--source-port", type=int, help="local S10 web probe port")
    parser.add_argument("--source-challenge", help="nonsecret 64-digit hex challenge served by the S10 web workload")
    parser.add_argument("--surface-dir", type=Path, help="local private snapshot directory for scan-s5")
    parser.add_argument("--scan-node", help="UUID of the node whose surfaces scan-s5 checks")
    parser.add_argument("--scan-project", help="UUID of the project under test in scan-s5")
    args = parser.parse_args()
    if args.action == "scan-s5":
        if args.surface_dir is None or args.scan_node is None or args.scan_project is None:
            parser.error("scan-s5 requires --surface-dir, --scan-node, and --scan-project")
    elif any((args.surface_dir, args.scan_node, args.scan_project)):
        parser.error("provide --surface-dir, --scan-node, and --scan-project only for scan-s5")
    if (args.action == "observe-s11") != (args.restart_stage is not None):
        parser.error("provide --restart-stage only for observe-s11")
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
    capture_actions = {"seal", "observe-s2", "observe-s11", "assemble-s8"}
    if (args.action in capture_actions and args.capture is None) or (args.capture is not None and not local_report and args.action not in capture_actions):
        parser.error("provide --capture for sealing, observe-s2, observe-s11, assemble-s8, preflight or rehearsal")
    if (args.action in ("seal", "verify")) != (args.bundle is not None):
        parser.error("provide --bundle only when sealing or verifying")
    if args.probe and not local_report:
        parser.error("provide --probe only during preflight or rehearsal")
    if args.prompt_canary and args.action not in ("rehearse", "seal", "verify"):
        parser.error("provide --prompt-canary during rehearsal, sealing or verification")
    if args.action in ("deploy", "teardown"):
        if args.manifest is None or args.project is None or (args.operation is None) != (args.confirm_plan is None):
            parser.error(f"{args.action} requires --manifest and --project, and confirmation requires both --operation and --confirm-plan")
    else:
        if args.action == "observe-s2":
            if args.manifest is None:
                parser.error("observe-s2 requires --manifest")
        elif args.manifest and (args.action != "rehearse" or not args.probe):
            parser.error("provide --manifest for deploy, teardown, observe-s2, or when rehearsing with --probe")
        if args.operation or args.confirm_plan or (args.project and args.action not in {"observe-s4", "observe-s10", "observe-s10-traffic"}):
            parser.error("provide --operation and --confirm-plan only for deploy or teardown. "
                         "Use --project for deploy, teardown, or an S4 or S10 observation")
    if args.action == "assemble-s8":
        if any(getattr(args, field) for field in RELEASE_ARGUMENTS):
            parser.error("assemble-s8 reads the release binding from the captured deployment preview")
    elif not local_report and any(not getattr(args, field) for field in RELEASE_ARGUMENTS):
        parser.error("provide the control node, workers, artifact, digest, release directory and signing team")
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
        config = configuration(args)
        if args.action == "scan-s5":
            report = scan_secret_surfaces(args.surface_dir, args.scan_node, args.scan_project, config, canary_values(True))
            sys.stdout.buffer.write(encoded(report))
            return 0
        if args.action == "observe-s1":
            sys.stdout.buffer.write(encoded(observe_s1(args.hostwright, config)))
            return 0
        if args.action == "observe-s2":
            sys.stdout.buffer.write(encoded(observe_s2(args.hostwright, args.manifest, args.capture, config)))
            return 0
        if args.action == "observe-s4":
            report = observe_s4(args.hostwright, args.project, args.ingress_host, args.ingress_port, args.ingress_challenge, config)
            sys.stdout.buffer.write(encoded(report))
            return 0
        if args.action == "observe-s10":
            report = observe_s10(args.hostwright, args.project, args.partition_worker, args.partition_stage, config)
            sys.stdout.buffer.write(encoded(report))
            return 0
        if args.action == "observe-s10-traffic":
            report = observe_s10_traffic(args.project, args.partition_worker, args.source_instance, args.source_address,
                                         args.source_port, args.source_challenge, config)
            sys.stdout.buffer.write(encoded(report))
            return 0
        if args.action == "observe-s11":
            sys.stdout.buffer.write(encoded(observe_s11(args.hostwright, args.capture, config, args.restart_stage)))
            return 0
        if args.action in ("deploy", "teardown"):
            report = workload_operation(
                args.hostwright, args.manifest, config, args.project, args.confirm_plan, args.operation, args.action
            )
            sys.stdout.buffer.write(encoded(report))
            return 1 if report["disposition"] == "incomplete" else 0
        canaries = canary_values(args.action == "seal" or args.prompt_canary)
        index = seal(args, config, canaries) if args.action == "seal" else verify(args, config, canaries)
        print(json.dumps({**config, "scenarios": index["scenarios"]}, sort_keys=True))
        return 1 if "failed" in index["scenarios"].values() else 0
    except Rejected as error:
        print(f"cluster-proof-evidence: {error}", file=sys.stderr)
    except (ValueError, OSError, RuntimeError, KeyError, EOFError, OverflowError, getpass.GetPassWarning,
            http.client.HTTPException, zipfile.BadZipFile):
        print("cluster-proof-evidence: unreadable evidence, artifact, or bundle destination", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
