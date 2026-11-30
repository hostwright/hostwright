#!/usr/bin/env python3
"""Inspect local rehearsal readiness, record observations, and verify cluster proof evidence."""

import argparse
import base64
import getpass
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import shutil
import stat
import subprocess
import sys
import tempfile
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
TIER_MODES = {"T2b": "rehearsal", "T3": "rehearsal", "T4": "live"}
HEX = re.compile(r"[0-9a-f]{64}")
ATTACHMENT = re.compile(r"[a-z][a-z0-9-]{0,60}\.(?:jsonl?|txt)")
SCREEN = re.compile(r"screen\.(?:mp4|mov)")
TOKEN = re.compile(rb"hwjoin1\.[A-Za-z0-9_-]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----")
TEXT_LIMIT = 4 * 1024 * 1024
VIDEO_LIMIT = 2 * 1024 ** 3
MAX_ATTACHMENTS = 32
CHUNK = 256 * 1024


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


def command_output(arguments, *, timeout, label):
    with tempfile.TemporaryFile() as output:
        try:
            result = subprocess.run(
                arguments, stdin=subprocess.DEVNULL, stdout=output,
                stderr=subprocess.DEVNULL, timeout=timeout,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            raise Rejected(f"could not run {label}") from error
        require(result.returncode == 0, f"{label} did not pass")
        output.seek(0)
        data = output.read(TEXT_LIMIT + 1)
        require(1 <= len(data) <= TEXT_LIMIT, f"{label} output has an invalid size")
    return data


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
            and all(isinstance(value, str) and 1 <= len(value) <= 128 and re.fullmatch(r"[A-Za-z0-9.+-]+", value)
                    for value in (tag, version)), "verified release identity is invalid")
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
    roster = decode(command_output(
        [hostwright, "status", "--cluster", "--json"], timeout=30, label="hostwright status --cluster",
    ))
    return readiness_report(roster, version.decode().strip(), config)


def placement_dry_run(preview, config):
    require(preview.get("kind") == "cluster.lifecycle.preview", "S2 dry run did not return a cluster plan")
    placement, commitment = preview.get("placement"), preview.get("commitment")
    require(isinstance(placement, dict) and isinstance(commitment, dict)
            and digest(commitment.get("clusterPlanSHA256")), "S2 dry run did not return a plan digest")
    operation_id, project_id = preview.get("operationUUID"), placement.get("projectUUID")
    require(isinstance(operation_id, str) and isinstance(project_id, str), "S2 dry run lacks the operation and project UUIDs")
    replicas = placement.get("replicas")
    require(isinstance(replicas, list) and 1 <= len(replicas) <= 10_000, "S2 dry run returned an invalid replica count")
    nodes = {config["controlNodeUUID"], *config["workerNodeUUIDs"]}
    placements = {}
    for replica in replicas:
        require(isinstance(replica, dict), "S2 dry run returned a malformed placement")
        service, index, epoch, node = (replica.get(key) for key in ("serviceName", "replicaIndex", "epoch", "nodeUUID"))
        require(isinstance(service, str) and re.fullmatch(r"[a-z0-9][a-z0-9-]{0,62}", service)
                and type(index) is int and 0 <= index < 10_000 and type(epoch) is int and 0 < epoch < 2**63
                and isinstance(node, str) and node.lower() in nodes, "S2 dry run returned an invalid replica placement")
        require((service, index) not in placements, "S2 dry run contains a duplicate replica placement")
        placements[service, index] = {"service": service, "replicaIndex": index, "nodeUUID": node.lower(), "epoch": epoch}
    return {**readiness_binding(config), "kind": "hostwright-cluster-placement-dry-run",
            "operationUUID": node_id(operation_id.lower()),
            "projectUUID": node_id(project_id.lower()),
            "clusterPlanSHA256": commitment["clusterPlanSHA256"],
            "replicas": [placements[key] for key in sorted(placements)]}


def observe_placement(hostwright, manifest, config):
    with open_regular(manifest) as source:
        require(0 < os.fstat(source.fileno()).st_size <= 1024 * 1024, "S2 manifest must be a bounded regular file")
    preview = decode(command_output(
        [hostwright, "up", str(manifest.resolve()), "--dry-run", "--json"],
        timeout=90, label="hostwright up --dry-run",
    ))
    return placement_dry_run(preview, config)


def open_regular(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        require(stat.S_ISREG(os.fstat(fd).st_mode), "evidence inputs must be regular files")
        return os.fdopen(fd, "rb")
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
    return (value, base64.b64encode(value), base64.urlsafe_b64encode(value).rstrip(b"="))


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


def validate_scenario(scenario, receipt, names, config):
    fields = {"outcome", "durationMilliseconds", "checks", "nodeEvidence"}
    require(receipt.keys() == fields, f"{scenario} receipt fields differ from the evidence format")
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
    for evidence in nodes.values():
        require(isinstance(evidence, dict) and evidence.keys() == {"stateSHA256", "auditHeadSHA256", "eventCursor"}
                and digest(evidence["stateSHA256"]) and digest(evidence["auditHeadSHA256"])
                and type(evidence["eventCursor"]) is int and evidence["eventCursor"] >= 0,
                f"{scenario} needs a state digest, signed audit head, and event cursor")
    if outcome == "passed":
        require(sum(bool(SCREEN.fullmatch(name)) for name in names) == 1, f"{scenario} needs one reviewed screen recording")
    return outcome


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
        read = name == "scenario.json" or (scenario, name) in (("S1", S1_READINESS), ("S14", "measurement.json"))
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
    if scenario == "S14" and outcome == "passed":
        measurement = documents.get(receipt["checks"]["direct-and-relayed-measurements"])
        require(measurement is not None, "S14 needs the measurement harness JSON")
        validate_measurement(measurement, config)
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


def verify(args, config, canaries):
    with open_regular(args.bundle) as bundle, zipfile.ZipFile(bundle) as archive:
        entries = archive.infolist()
        require(1 <= len(entries) <= len(CHECKS) * MAX_ATTACHMENTS + 1, "unexpected evidence member count")
        require(len({entry.filename for entry in entries}) == len(entries), "duplicate archive member")
        require(all(entry.compress_type == zipfile.ZIP_STORED and not entry.is_dir() and entry.flag_bits & 1 == 0 for entry in entries),
                "archive contains unsupported entries")
        files = {}
        for entry in entries:
            if entry.filename != "index.json":
                parts = entry.filename.split("/")
                require(len(parts) == 2 and parts[0] in CHECKS, "unexpected archive member path")
                files.setdefault(parts[0], set()).add(parts[1])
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
    parser.add_argument("action", choices=("preflight", "rehearse", "observe-s1", "seal", "verify"),
                        help="preflight checks prerequisites, rehearse inspects partial captures, and observe-s1 records readiness")
    parser.add_argument("--tier", choices=TIER_MODES, required=True)
    parser.add_argument("--control-node")
    parser.add_argument("--worker-node", action="append")
    parser.add_argument("--artifact", type=Path)
    parser.add_argument("--artifact-sha256")
    parser.add_argument("--release-dir", type=Path)
    parser.add_argument("--team-id")
    parser.add_argument("--dist-tool", default="hostwright-dist")
    parser.add_argument("--hostwright", default="hostwright", help="control CLI for observe-s1")
    parser.add_argument("--bundle", type=Path)
    parser.add_argument("--capture", type=Path)
    parser.add_argument("--prompt-canary", action="store_true", help="repeat the disposable S5 canary scan during rehearsal or verification")
    parser.add_argument("--probe", action="store_true", help="collect a signed-release-bound readiness observation on the control Mac")
    parser.add_argument("--manifest", type=Path, help="collect an S2 placement dry run during rehearsal with --probe")
    args = parser.parse_args()
    local_report = args.action in ("preflight", "rehearse")
    if (args.action == "seal" and args.capture is None) or (args.capture is not None and not local_report and args.action != "seal"):
        parser.error("provide --capture for sealing, preflight or rehearsal")
    if (args.action in ("seal", "verify")) != (args.bundle is not None):
        parser.error("provide --bundle only when sealing or verifying")
    if args.probe and not local_report:
        parser.error("provide --probe only during preflight or rehearsal")
    if args.prompt_canary and args.action not in ("rehearse", "seal", "verify"):
        parser.error("provide --prompt-canary during rehearsal, sealing or verification")
    if args.manifest and (args.action != "rehearse" or not args.probe):
        parser.error("provide --manifest only when rehearsing with --probe")
    if not local_report and any(not getattr(args, field) for field in RELEASE_ARGUMENTS):
        parser.error("provide the control node, workers, artifact, digest, release directory and signing team")
    try:
        if local_report:
            report = rehearsal(args, canary_values(args.prompt_canary))
            sys.stdout.buffer.write(encoded(report))
            accepted = all(item["state"] != "blocked" for item in report["prerequisites"].values())
            if args.action == "rehearse":
                accepted = accepted and all(item["state"] == "passed" or item["reason"] == "two-node-topology"
                                            for item in report["scenarios"].values())
            return 0 if accepted else 1
        config = configuration(args)
        if args.action == "observe-s1":
            sys.stdout.buffer.write(encoded(observe_s1(args.hostwright, config)))
            return 0
        canaries = canary_values(args.action == "seal" or args.prompt_canary)
        index = seal(args, config, canaries) if args.action == "seal" else verify(args, config, canaries)
        print(json.dumps({**config, "scenarios": index["scenarios"]}, sort_keys=True))
        return 1 if "failed" in index["scenarios"].values() else 0
    except Rejected as error:
        print(f"cluster-proof-evidence: {error}", file=sys.stderr)
    except (ValueError, OSError, RuntimeError, KeyError, EOFError, OverflowError, getpass.GetPassWarning, zipfile.BadZipFile):
        print("cluster-proof-evidence: unreadable evidence, artifact, or bundle destination", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
