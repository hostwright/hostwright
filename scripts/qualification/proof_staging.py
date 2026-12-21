#!/usr/bin/env python3
"""Stage the reviewed T4 tools and bind fresh manifests after enrollment."""

import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import tarfile
import tempfile
import uuid


TOOLS = ("authenticated-lifecycle.py", "cluster-network-measurement.py",
         "cluster-proof-evidence.py", "cluster-proof-workload.py", "proof_staging.py",
         "sdk_qualification_observer.py")
IMAGES = ("hostwright-proof-workload-linux-arm64.oci.tar",
          "hostwright-proof-workload-s8-linux-arm64.oci.tar",
          "hostwright-proof-network-probe-linux-arm64-final.oci.tar")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def checksums(files):
    return "".join(f"{digest(data)}  {name}\n" for name, data in sorted(files.items())).encode()


def checked(path, expected):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"Expected regular file: {path.name}")
    data = path.read_bytes()
    if digest(data) != expected:
        raise ValueError(f"Digest mismatch: {path.name}")
    return data


def inventory(root, pin):
    rows = {}
    for line in checked(root / "SHA256SUMS", pin).decode().splitlines():
        match = re.fullmatch(r"([a-f0-9]{64})  (.+)", line)
        if not match or match[2] in rows:
            raise ValueError("Malformed or duplicate checksum entry")
        rows[match[2]] = match[1]
    return rows


def pack(inputs, pin, output):
    """Allowlist files rather than copying the rehearsal directory."""
    pins = inventory(inputs, pin)
    files = {}
    for name in IMAGES:
        key = f"images/{name}"
        files[key] = checked(inputs / key, pins[key])
    for name in TOOLS:
        files[f"scripts/qualification/{name}"] = Path(__file__).with_name(name).read_bytes()
    files["extra.sha256"] = checksums(files)
    with output.open("xb") as stream, tarfile.open(fileobj=stream, mode="w") as archive:
        for name, data in files.items():
            item = tarfile.TarInfo(name)
            item.mode = 0o600
            item.size = len(data)
            archive.addfile(item, io.BytesIO(data))
    return digest(output.read_bytes())


def encode(value):
    return (json.dumps(value, indent=2, sort_keys=True) + "\n").encode()


def bind(source, trust, control, worker, output, manifest_pin, trust_pin, binding_pin):
    prior = json.loads(checked(source / "binding.json", binding_pin))
    old = prior["nodes"]
    nodes = {"control": control, "worker": worker}
    ids = [old["control"], old["worker"], control, worker]
    if (not all(isinstance(i, str) for i in ids) or len(set(ids)) != 4
            or any(not uuid.UUID(i).int or str(uuid.UUID(i)) != i for i in ids)):
        raise ValueError("Expected distinct, fresh canonical node UUIDs")

    files = {}
    for key, pin in inventory(source, manifest_pin).items():
        if not re.fullmatch(r"manifest-index/[a-zA-Z0-9_-]+\.(json|yaml)", key):
            raise ValueError("Unexpected manifest path")
        files[key] = checked(source / key, pin)
    pins = prior["pins"]
    for item in pins.values():
        if digest(files["manifest-index/" + item["file"]]) != item["digest"]:
            raise ValueError("Manifest does not match prior binding")

    network = pins["network"]
    key = "manifest-index/" + network["file"]
    command = json.loads(files[key])["services"]["probe"]["command"]
    if (not isinstance(command, list) or command.count("--node") != 1
            or command.index("--node") + 1 >= len(command)
            or command[command.index("--node") + 1] != old["worker"]
            or files[key].count(old["worker"].encode()) != 1):
        raise ValueError("Unexpected S14 probe identity")
    files[key] = files[key].replace(old["worker"].encode(), worker.encode())
    network["digest"] = digest(files[key])

    trusted = inventory(trust, trust_pin)
    root = trust.resolve() / "trusted-root.json"
    checked(root, trusted[root.name])
    for name in ("signed.yaml", "unsigned.yaml"):
        data = checked(trust / name, trusted[name]).decode()
        pattern = r"(?m)^  trustedRoot: /[^\r\n]+/trusted-root\.json$"
        if data.count("trustedRoot:") != 1 or not re.search(pattern, data):
            raise ValueError("Unexpected S6 trust root")
        target = "manifest-index/s6-" + name
        if target in files:
            raise ValueError("Conflicting S6 manifest")
        files[target] = re.sub(pattern, lambda _: "  trustedRoot: " + json.dumps(str(root)), data).encode()

    if any(i.encode() in data.lower() for i in ids[:2] for data in files.values()):
        raise ValueError("Stale rehearsal identity in manifest")
    files["approved-index.json"] = encode(pins)
    files["binding.json"] = encode({"tier": "T4", "nodes": nodes, "pins": pins})
    files["SHA256SUMS"] = checksums(files)
    if output.exists() or output.is_symlink():
        raise FileExistsError(output)
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        stage = Path(tmp) / "bound"
        (stage / "manifest-index").mkdir(parents=True)
        for name, data in files.items():
            (stage / name).write_bytes(data)
        stage.rename(output)
    return digest(files["SHA256SUMS"])


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    archive = commands.add_parser("pack")
    archive.add_argument("--inputs", type=Path, required=True)
    archive.add_argument("--inputs-sha256", required=True)
    roster = commands.add_parser("bind")
    for name in ("source", "trust"):
        roster.add_argument("--" + name, type=Path, required=True)
    for name in ("control", "worker", "manifest-sha256", "trust-sha256", "binding-sha256"):
        roster.add_argument("--" + name, required=True)
    for command in (archive, roster):
        command.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    try:
        if args.command == "pack":
            print(pack(args.inputs, args.inputs_sha256, args.output))
        else:
            print(bind(args.source, args.trust, args.control, args.worker, args.output,
                       args.manifest_sha256, args.trust_sha256, args.binding_sha256))
    except (ValueError, KeyError, TypeError, OSError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
