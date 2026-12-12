#!/usr/bin/env python3
"""Reject recording runtime markers in a Mach-O binary or release archive."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
from tempfile import TemporaryDirectory
from typing import BinaryIO
from zipfile import BadZipFile, ZipFile, ZipInfo


LITERAL_MARKERS = ("hostwright-test-recording-v1", "test-recording-runtime-ledger", "stand-in-services.json", "recording-inbound-network-v1", "recording-readiness-v1",
                   "recording-outbound-v1", "stand-in-gateway.json", "recording-rollout-v1", "recording-rollout-images.json")
SYMBOL_MARKERS = ("HostwrightTestRecordingRuntime", "HostwrightTestRuntimeCommand", "HostwrightTestRuntimeKeychain", "RecordingRolloutHelper")
MACH_O_MAGICS = {
    bytes.fromhex(magic) for magic in (
        "feedface", "cefaedfe", "feedfacf", "cffaedfe",
        "cafebabe", "bebafeca", "cafebabf", "bfbafeca",
    )
}


def scan(binary: Path) -> list[str]:
    binary = binary.resolve(strict=True)
    if not binary.is_file():
        raise ValueError(f"{binary} is not a regular file")
    with binary.open("rb") as artifact:
        if artifact.read(4) not in MACH_O_MAGICS:
            raise ValueError(f"{binary} is not a Mach-O binary")

    symbols = subprocess.run(
        ["/usr/bin/nm", "-arch", "all", "-j", "--", str(binary)],
        capture_output=True, check=True,
    ).stdout
    literals = subprocess.run(
        ["/usr/bin/strings", "-a", "--", str(binary)],
        capture_output=True, check=True,
    ).stdout

    findings = [
        marker for marker in SYMBOL_MARKERS
        if marker.encode("ascii") in symbols or marker.encode("ascii") in literals
    ]
    findings.extend(marker for marker in LITERAL_MARKERS if marker.encode("ascii") in literals)
    return findings


def digest(source: BinaryIO) -> str:
    source.seek(0)
    checksum = hashlib.sha256()
    for block in iter(lambda: source.read(1024 * 1024), b""):
        checksum.update(block)
    return checksum.hexdigest()


def scan_archive(archive: Path | BinaryIO, artifact_id: str) -> tuple[int, list[str], str]:
    daemon = artifact_id + "/bin/hostwrightd"
    scanned = 0
    findings = []
    seen = set()
    daemon_digest = None
    with ZipFile(archive) as package, TemporaryDirectory(prefix="hostwright-test-runtime-archive-") as directory:
        binary = Path(directory) / "payload"
        for member in package.infolist():
            if member.filename in seen:
                raise ValueError(f"duplicate archive member: {member.filename}")
            seen.add(member.filename)
            file_type = stat.S_IFMT(member.external_attr >> 16)
            if member.is_dir() or file_type not in (0, stat.S_IFREG):
                continue
            with package.open(member) as source:
                magic = source.read(4)
                if magic not in MACH_O_MAGICS:
                    continue
                with binary.open("wb") as destination:
                    destination.write(magic)
                    shutil.copyfileobj(source, destination)
            scanned += 1
            if member.filename == daemon:
                with binary.open("rb") as payload:
                    daemon_digest = digest(payload)
            findings.extend(f"{member.filename}: {marker}" for marker in scan(binary))
    if daemon_digest is None:
        raise ValueError("archive does not contain a regular Mach-O daemon at the declared artifact path")
    return scanned, findings, daemon_digest


def scan_release_archive(archive: Path, artifact_id: str, expected_sha256: str | None) -> dict:
    with archive.open("rb") as source:
        before = digest(source)
        if expected_sha256 is not None and before != expected_sha256:
            raise ValueError("archive SHA-256 differs from the verified release manifest")
        source.seek(0)
        checked, findings, daemon_digest = scan_archive(source, artifact_id)
        if digest(source) != before:
            raise ValueError("archive SHA-256 changed during the recording runtime scan")
    return {"schemaVersion": 1, "kind": "hostwright-test-runtime-artifact-scan", "artifactID": artifact_id,
            "archiveSHA256": before, "daemonSHA256": daemon_digest, "machOFiles": checked,
            "status": "failed" if findings else "passed",
            "findings": findings}


def self_test() -> None:
    fixtures = [("clean", "int main(void) { return 0; }", [], False)]
    for marker in LITERAL_MARKERS:
        fixtures.append((marker, f'#include <stdio.h>\nint main(void) {{ return puts("{marker}"); }}', [marker], True))
    for marker in SYMBOL_MARKERS:
        fixtures.append((marker, f"int {marker}Probe(void) {{ return 0; }}\n"
                         f"int main(void) {{ return {marker}Probe(); }}", [marker], False))
        fixtures.append((f"{marker}-stripped", f'#include <stdio.h>\nint main(void) {{ return puts("{marker}"); }}',
                         [marker], True))

    with TemporaryDirectory(prefix="hostwright-test-runtime-artifact-") as directory:
        for name, source, expected, strip in fixtures:
            binary = Path(directory) / name
            subprocess.run(
                ["/usr/bin/clang", "-O2", "-x", "c", "-", "-o", str(binary)],
                input=source.encode("ascii"), capture_output=True, check=True,
            )
            if strip:
                subprocess.run(["/usr/bin/strip", str(binary)], capture_output=True, check=True)
            findings = scan(binary)
            if findings != expected:
                raise ValueError(f"{name} fixture expected {expected}, found {findings}")
        archive = Path(directory) / "release.zip"
        with ZipFile(archive, "w") as package:
            package.write(Path(directory) / "clean", "fixture/bin/hostwrightd")
            package.write(Path(directory) / LITERAL_MARKERS[0], "fixture/bin/hostwright-control")
            package.write(Path(directory) / LITERAL_MARKERS[0], "sidecar/hostwright-control")
            package.writestr("fixture/share/plain.txt", "a regular data file")
        expected = [f"{path}/hostwright-control: {LITERAL_MARKERS[0]}" for path in ("fixture/bin", "sidecar")]
        daemon_digest = hashlib.sha256((Path(directory) / "clean").read_bytes()).hexdigest()
        if scan_archive(archive, "fixture") != (3, expected, daemon_digest):
            raise ValueError("archive fixture did not identify both recording companions")
        with ZipFile(archive, "w") as package:
            package.write(Path(directory) / "clean", "fixture/bin/hostwrightd")
            package.write(Path(directory) / "clean", "fixture/bin/hostwright-control")
        if scan_archive(archive, "fixture") != (2, [], daemon_digest):
            raise ValueError("archive fixture rejected a clean release")
        checksum = hashlib.sha256(archive.read_bytes()).hexdigest()
        report = scan_release_archive(archive, "fixture", checksum)
        if report != {"schemaVersion": 1, "kind": "hostwright-test-runtime-artifact-scan", "artifactID": "fixture",
                      "archiveSHA256": checksum, "daemonSHA256": daemon_digest,
                      "machOFiles": 2, "status": "passed", "findings": []}:
            raise ValueError("archive scan receipt did not describe the exact clean fixture")
        try:
            scan_release_archive(archive, "fixture", "0" * 64)
        except ValueError as error:
            if "differs from the verified release manifest" not in str(error):
                raise
        else:
            raise ValueError("archive scan accepted a different release digest")
        for file_type in (stat.S_IFREG, stat.S_IFLNK, stat.S_IFIFO):
            with ZipFile(archive, "w") as package:
                member = ZipInfo("fixture/bin/hostwrightd")
                member.create_system = 3
                member.external_attr = (file_type | 0o600) << 16
                content = b"not a Mach-O binary" if file_type == stat.S_IFREG else (Path(directory) / "clean").read_bytes()
                package.writestr(member, content)
            try:
                scan_archive(archive, "fixture")
            except ValueError as error:
                if "regular Mach-O daemon" not in str(error):
                    raise
            else:
                raise ValueError("archive fixture accepted an invalid daemon entry")
    print("test-runtime artifact self-test passed for binary and archive fixtures")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("binary", nargs="?", type=Path)
    mode.add_argument("--self-test", action="store_true")
    mode.add_argument("--archive", type=Path)
    parser.add_argument("--artifact-id")
    parser.add_argument("--expected-sha256")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    if args.archive is not None:
        if not args.artifact_id or not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._+-]*", args.artifact_id):
            parser.error("--archive requires the release manifest's --artifact-id")
        if args.expected_sha256 is not None and not re.fullmatch(r"[0-9a-f]{64}", args.expected_sha256):
            parser.error("--expected-sha256 must contain 64 lowercase hexadecimal digits")
    elif args.artifact_id is not None or args.expected_sha256 is not None or args.json:
        parser.error("--artifact-id, --expected-sha256 and --json require --archive")

    try:
        if args.self_test:
            self_test()
            return 0
        if args.archive is not None:
            report = scan_release_archive(args.archive, args.artifact_id, args.expected_sha256)
            checked, findings = report["machOFiles"], report["findings"]
        else:
            checked, findings = 1, scan(args.binary)
    except subprocess.CalledProcessError as error:
        detail = error.stderr.decode(errors="replace").strip()
        print(f"test-runtime artifact check: {error.cmd[0]} failed ({error.returncode}): {detail}", file=sys.stderr)
        return 1
    except (OSError, ValueError, BadZipFile) as error:
        print(f"test-runtime artifact check: {error}", file=sys.stderr)
        return 1

    artifact = args.archive if args.archive is not None else args.binary
    if args.json:
        print(json.dumps(report, sort_keys=True))
        return 1 if findings else 0
    if findings:
        print(f"test-runtime artifact check failed for {artifact}: found {', '.join(findings)}", file=sys.stderr)
        return 1
    print(f"test-runtime artifact check passed for {artifact} ({checked} Mach-O file(s))")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
