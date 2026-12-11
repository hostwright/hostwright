#!/usr/bin/env python3
"""Assemble exact runtime build evidence into a deterministic source archive."""

import argparse
import gzip
import hashlib
import importlib.util
import io
import pathlib
import re
import subprocess
import sys
import tarfile
import tempfile


HERE = pathlib.Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location(
    "runtime_provenance_verifier", HERE / "verify-runtime-provenance.py"
)
VERIFIER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(VERIFIER)
SIGNATURE_SPEC = importlib.util.spec_from_file_location(
    "kernel_source_signature", HERE / "verify-kernel-source-signature.py"
)
KERNEL_SIGNATURE = importlib.util.module_from_spec(SIGNATURE_SPEC)
SIGNATURE_SPEC.loader.exec_module(KERNEL_SIGNATURE)
RELEASE_LINE = sys.modules.get("hostwright_release_line")
if RELEASE_LINE is None:
    LINE_SPEC = importlib.util.spec_from_file_location("hostwright_release_line", HERE / "release_line.py")
    RELEASE_LINE = importlib.util.module_from_spec(LINE_SPEC)
    sys.modules["hostwright_release_line"] = RELEASE_LINE
    LINE_SPEC.loader.exec_module(RELEASE_LINE)


def runtime_version(version):
    try:
        return RELEASE_LINE.require_current(version)
    except ValueError as error:
        fail("invalid runtime corresponding-source version: " + str(error))


def fail(message):
    raise ValueError(message)


def verify_kernel_receipts(retained, independent):
    """Compare the signed inputs and signer without comparing GnuPG diagnostics."""
    claims = []
    for data in (retained, independent):
        receipt = VERIFIER.parse(data)
        if not (isinstance(receipt, dict)
                and receipt.get("kind") == "hostwright.kernel-source-signature.v1"
                and receipt.get("archiveSHA256") == KERNEL_SIGNATURE.SOURCE_PINS["6.18.55"]
                and receipt.get("fingerprint") == KERNEL_SIGNATURE.FINGERPRINT
                and receipt.get("identitySource") == "https://www.kernel.org/signature.html"
                and receipt.get("signatureVerified") is True
                and type(receipt.get("exitStatus")) is int
                and isinstance(receipt.get("status"), str)):
            fail("kernel upstream signature receipt is not qualified")
        KERNEL_SIGNATURE.valid_status(receipt["status"], receipt["exitStatus"])
        claim = tuple(receipt.get(field) for field in ("signatureSHA256", "publicKeySHA256"))
        if not all(isinstance(value, str) and re.fullmatch("[a-f0-9]{64}", value) for value in claim):
            fail("kernel upstream signature receipt lacks exact input digests")
        claims.append(claim)
    if claims[0] != claims[1]:
        fail("retained kernel signature inputs differ from independent verification")


def regular(root, relative):
    relative = VERIFIER.path(relative)
    candidate = root.joinpath(*relative.split("/"))
    if candidate.is_symlink() or not candidate.is_file():
        fail("missing regular runtime provenance input: " + relative)
    resolved_root = root.resolve()
    if resolved_root not in candidate.resolve().parents:
        fail("runtime provenance input escapes root: " + relative)
    return candidate


def records(value):
    found = {}

    def visit(item):
        if isinstance(item, dict):
            if {"path", "sha256", "sizeBytes"} <= set(item):
                name = VERIFIER.path(item["path"])
                if name in found and found[name] != item:
                    fail("conflicting runtime provenance record: " + name)
                found[name] = item
            for child in item.values():
                visit(child)
        elif isinstance(item, list):
            for child in item:
                visit(child)

    visit(value)
    return found


def evidence_records(manifest, fetch):
    found = records(manifest)

    def include(document, prefix):
        for name, record in records(document).items():
            qualified = dict(record, path=prefix + name)
            if qualified["path"] in found and found[qualified["path"]] != qualified:
                fail("conflicting nested provenance record")
            found[qualified["path"]] = qualified

    for link in [manifest.get("loader", {}), *manifest.get("oci", {}).get("links", [])]:
        for selected in link.get("selectedInputs", []):
            if "compilerInputs" in selected:
                document, prefix = VERIFIER.compiler_input_document(selected, fetch)
                VERIFIER.native_source_files(selected, fetch)
                include(document, prefix)
    capture_record = manifest.get("loader", {}).get("buildCapture")
    if capture_record is None:
        return found
    prefix = capture_record["path"].rsplit("/", 1)[0] + "/" if "/" in capture_record["path"] else ""

    def local(name):
        return fetch(prefix + VERIFIER.path(name))

    capture = VERIFIER.parse(VERIFIER.substantive(capture_record, fetch))
    if capture.get("kind") != "hostwright.go-build-capture.v1":
        fail("wrong Go build capture")
    documents = [capture]
    for record in capture["commands"] + [capture["packages"]]:
        documents.append(VERIFIER.parse(VERIFIER.substantive(record, local)))
    for document in documents:
        include(document, prefix)
    return found


def write_archive(output, evidence, source_manifest_data):
    with output.open("xb") as raw:
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw, mtime=0) as compressed:
            with tarfile.open(fileobj=compressed, mode="w|", format=tarfile.PAX_FORMAT) as archive:
                for name, data in [*sorted(evidence.items()), ("source-manifest.json", source_manifest_data)]:
                    info = tarfile.TarInfo(name)
                    info.size = len(data)
                    info.mode = 0o644
                    info.uid = info.gid = 0
                    info.uname = info.gname = ""
                    info.mtime = 0
                    archive.addfile(info, io.BytesIO(data))
    digest = hashlib.sha256()
    with output.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def assemble(input_root, output, version, prepared_source_state, signature_receipt_data):
    if input_root.is_symlink():
        fail("runtime provenance input root must not be a symlink")
    input_root = input_root.resolve()
    if not input_root.is_dir():
        fail("runtime provenance input root must be a directory")
    if output.is_symlink() or output.exists():
        fail("runtime provenance output must not exist")
    if input_root == output.parent.resolve() or input_root in output.parent.resolve().parents:
        fail("runtime provenance output must be outside the input root")

    manifest_path = regular(input_root, "runtime-provenance/manifest.json")
    inventory_path = regular(input_root, "licenses/runtime-license-inventory.json")
    signature_receipt_path = regular(input_root, "upstream/kernel-source-signature.json")
    manifest_data = manifest_path.read_bytes()
    inventory_data = inventory_path.read_bytes()
    manifest = VERIFIER.parse(manifest_data)
    inventory = VERIFIER.parse(inventory_data)
    signature_receipt = VERIFIER.parse(signature_receipt_data)
    if signature_receipt_path.read_bytes() != signature_receipt_data:
        fail("kernel upstream signature receipt changed before assembly")
    VERIFIER.validate_schema(manifest)
    if manifest_data != VERIFIER.canonical(manifest):
        fail("runtime provenance manifest is not canonical JSON")
    if inventory_data != VERIFIER.canonical(inventory):
        fail("runtime license inventory is not canonical JSON")
    if VERIFIER.digest(inventory_data) != manifest["runtimeInventorySHA256"]:
        fail("runtime license inventory digest mismatch")
    runtime_version(version)
    expected_state = {
        "head": manifest["sourceCommit"],
        "clean": True,
        "gitStatusSHA256": hashlib.sha256(b"").hexdigest(),
    }
    if prepared_source_state != expected_state:
        fail("runtime producer source state is not the exact clean source commit")
    if not (signature_receipt.get("kind") == "hostwright.kernel-source-signature.v1"
            and signature_receipt.get("archiveSHA256") == "f410638061a165c12f42ab871d2f3fcd525515359b5faeee80969cff84524df9"
            and signature_receipt.get("fingerprint") == "647F28654894E3BD457199BE38DBBDC86092693E"
            and signature_receipt.get("signatureVerified") is True
            and signature_receipt.get("exitStatus") == 0):
        fail("kernel upstream signature receipt is not qualified")

    required = {
        "runtime-provenance/manifest.json": manifest_path,
        "licenses/runtime-license-inventory.json": inventory_path,
        "upstream/kernel-source-signature.json": signature_receipt_path,
    }
    layer_files = {
        (record["path"], record["sha256"], record["sizeBytes"])
        for record in manifest["oci"]["files"]
    }
    for name, record in evidence_records(manifest, lambda name: regular(input_root, name).read_bytes()).items():
        if (name, record["sha256"], record["sizeBytes"]) in layer_files:
            continue
        archive_name = name
        if record in manifest["payloads"]:
            archive_name = "runtime-provenance/payloads/" + name
        candidate = regular(input_root, archive_name)
        data = candidate.read_bytes()
        if len(data) != record["sizeBytes"] or hashlib.sha256(data).hexdigest() != record["sha256"]:
            fail("runtime provenance evidence bytes mismatch: " + archive_name)
        required[archive_name] = candidate

    actual = {}
    for candidate in input_root.rglob("*"):
        relative = candidate.relative_to(input_root).as_posix()
        if candidate.is_symlink():
            fail("runtime provenance input contains a symlink: " + relative)
        if candidate.is_file():
            actual[VERIFIER.path(relative)] = candidate
        elif not candidate.is_dir():
            fail("runtime provenance input contains a special file: " + relative)
    if set(actual) != set(required):
        missing = sorted(set(required) - set(actual))
        extra = sorted(set(actual) - set(required))
        fail("runtime provenance input closure mismatch: missing=%r extra=%r" % (missing, extra))

    evidence = {name: candidate.read_bytes() for name, candidate in required.items()}
    evidence["runtime-provenance/manifest.json"] = manifest_data
    evidence["licenses/runtime-license-inventory.json"] = inventory_data
    evidence["upstream/kernel-source-signature.json"] = signature_receipt_data
    payloads = {
        record["path"]: evidence["runtime-provenance/payloads/" + record["path"]]
        for record in manifest["payloads"]
    }
    VERIFIER.verify(
        manifest_data,
        inventory,
        payloads,
        evidence.__getitem__,
        manifest["sourceCommit"],
        require_authentication=False,
    )

    source_records = [
        {"path": name, "sha256": hashlib.sha256(data).hexdigest(), "sizeBytes": len(data),
         "mode": 0o644, "type": "regular", "linkTarget": ""}
        for name, data in sorted(evidence.items())
    ]
    source_manifest_data = VERIFIER.canonical({
        "kind": "hostwright.corresponding-source.new-runtime.v1",
        "schemaVersion": 1,
        "releaseSourceRevision": manifest["sourceCommit"],
        "version": version,
        "status": "prepared-not-release-qualified",
        "publicationRoute": "same-github-release-alongside-binaries",
        "upstreamSignatureVerified": True,
        "preparedSourceState": prepared_source_state,
        "files": source_records,
    })

    output.parent.mkdir(parents=True, exist_ok=True)
    return write_archive(output, evidence, source_manifest_data)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--input-root", type=pathlib.Path, required=True)
    parser.add_argument("--output", type=pathlib.Path, required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--source-root", type=pathlib.Path, required=True)
    parser.add_argument("--kernel-signature-inputs", type=pathlib.Path, required=True)
    parser.add_argument("--gpg")
    parser.add_argument("--gpg-sha256")
    args = parser.parse_args()
    if (args.gpg is None) != (args.gpg_sha256 is None):
        fail("GPG path and SHA256 must be supplied together")
    head = subprocess.check_output(["git", "-C", str(args.source_root), "rev-parse", "HEAD"], text=True).strip()
    status = subprocess.check_output(["git", "-C", str(args.source_root), "status", "--porcelain=v1", "--untracked-files=all"])
    state = {"head": head, "clean": not status, "gitStatusSHA256": hashlib.sha256(status).hexdigest()}
    with tempfile.TemporaryDirectory(prefix="runtime-kernel-signature-") as temporary:
        verified_receipt = pathlib.Path(temporary) / "kernel-source-signature.json"
        command = ["python3", str(HERE / "verify-kernel-source-signature.py"),
                   "--kernel-version", "6.18.55",
                   "--inputs", str(args.kernel_signature_inputs), "--output", str(verified_receipt)]
        if args.gpg is not None:
            command += ["--gpg", args.gpg, "--gpg-sha256", args.gpg_sha256]
        subprocess.run(command, check=True)
        receipt = verified_receipt.read_bytes()
        retained = regular(args.input_root.resolve(), "upstream/kernel-source-signature.json").read_bytes()
        verify_kernel_receipts(retained, receipt)
        print(assemble(args.input_root, args.output, args.version, state, retained))


if __name__ == "__main__":
    main()
