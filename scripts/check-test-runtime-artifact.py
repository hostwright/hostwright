#!/usr/bin/env python3
"""Reject recording runtime markers in a Mach-O binary or release archive."""

import argparse
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import BadZipFile, ZipFile, ZipInfo


LITERAL_MARKERS = ("hostwright-test-recording-v1", "test-recording-runtime-ledger")
SYMBOL_MARKERS = ("HostwrightTestRecordingRuntime", "HostwrightTestRuntimeCommand", "HostwrightTestRuntimeKeychain")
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



def scan_archive(archive: Path, artifact_id: str) -> tuple[int, list[str]]:
    daemon = artifact_id + "/bin/hostwrightd"
    scanned = 0
    findings = []
    seen = set()
    daemon_scanned = False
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
            daemon_scanned |= member.filename == daemon
            findings.extend(f"{member.filename}: {marker}" for marker in scan(binary))
    if not daemon_scanned:
        raise ValueError("archive does not contain a regular Mach-O daemon at the declared artifact path")
    return scanned, findings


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
        if scan_archive(archive, "fixture") != (3, expected):
            raise ValueError("archive fixture did not identify both recording companions")
        with ZipFile(archive, "w") as package:
            package.write(Path(directory) / "clean", "fixture/bin/hostwrightd")
            package.write(Path(directory) / "clean", "fixture/bin/hostwright-control")
        if scan_archive(archive, "fixture") != (2, []):
            raise ValueError("archive fixture rejected a clean release")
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
    args = parser.parse_args()
    if args.archive is not None:
        if not args.artifact_id or not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._+-]*", args.artifact_id):
            parser.error("--archive requires the release manifest's --artifact-id")
    elif args.artifact_id is not None:
        parser.error("--artifact-id requires --archive")

    try:
        if args.self_test:
            self_test()
            return 0
        if args.archive is not None:
            checked, findings = scan_archive(args.archive, args.artifact_id)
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
    if findings:
        print(f"test-runtime artifact check failed for {artifact}: found {', '.join(findings)}", file=sys.stderr)
        return 1
    print(f"test-runtime artifact check passed for {artifact} ({checked} Mach-O file(s))")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
