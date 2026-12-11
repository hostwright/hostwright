#!/usr/bin/env python3
import importlib.util
import gzip
import hashlib
import io
import json
import pathlib
import subprocess
import tarfile
import tempfile
import unittest
from unittest import mock


HERE = pathlib.Path(__file__).resolve().parent


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, HERE / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


ASSEMBLER = load("runtime_assembler", "assemble-runtime-provenance.py")
VERIFIER_TEST = load("runtime_verifier_tests", "test-runtime-provenance.py")
CORRESPONDING_SOURCE = load("corresponding_source", "corresponding-source.py")


class RuntimeProvenanceAssemblerTests(unittest.TestCase):
    """Exercise archive closure only; synthetic bytes are not producer evidence."""

    def test_kernel_receipts_match_signed_inputs_across_verifier_environments(self):
        canonical = VERIFIER_TEST.v.canonical
        fingerprint = ASSEMBLER.KERNEL_SIGNATURE.FINGERPRINT
        status = f"[GNUPG:] VALIDSIG {fingerprint} 2026-01-01 1767225600 0 4 0 1 10 00 {fingerprint}\n"
        retained = dict(
            kind="hostwright.kernel-source-signature.v1",
            archiveSHA256=ASSEMBLER.KERNEL_SIGNATURE.SOURCE_PINS["6.18.55"],
            signatureSHA256="a" * 64,
            publicKeySHA256="b" * 64,
            fingerprint=fingerprint,
            identitySource="https://www.kernel.org/signature.html",
            signatureVerified=True,
            exitStatus=0,
            status=status,
            diagnostics="producer diagnostics",
            verificationExecutable="/usr/bin/gpg",
            verificationExecutableSHA256="c" * 64,
        )
        independent = dict(
            retained,
            status=status + "[GNUPG:] TRUST_UNDEFINED 0 pgp\n",
            diagnostics="independent diagnostics",
            verificationExecutable="/opt/homebrew/bin/gpg",
            verificationExecutableSHA256="d" * 64,
        )
        self.assertNotEqual(canonical(retained), canonical(independent))
        ASSEMBLER.verify_kernel_receipts(canonical(retained), canonical(independent))

        replacements = {
            "archiveSHA256": "e" * 64,
            "signatureSHA256": "e" * 64,
            "publicKeySHA256": "e" * 64,
            "fingerprint": "A" * 40,
            "signatureVerified": False,
            "exitStatus": 1,
            "status": status + "[GNUPG:] BADSIG fabricated\n",
        }
        for field, value in replacements.items():
            for changed_retained in (False, True):
                with self.subTest(field=field, changed_retained=changed_retained):
                    producer = dict(retained, **{field: value}) if changed_retained else retained
                    verifier = independent if changed_retained else dict(independent, **{field: value})
                    with self.assertRaises(ValueError):
                        ASSEMBLER.verify_kernel_receipts(canonical(producer), canonical(verifier))

    def test_streamed_archive_matches_legacy_bytes_with_bounded_file_io(self):
        evidence = {
            "payload/large": hashlib.shake_256(b"archive-streaming-fixture").digest(3 * 1024 * 1024 + 117),
            "licenses/" + "long-unicode-\u00e9/" * 20 + "LICENSE": b"retained license\n",
        }
        source_manifest = b'{"kind":"synthetic-source-manifest"}\n'
        legacy = io.BytesIO()
        with tarfile.open(fileobj=legacy, mode="w", format=tarfile.PAX_FORMAT) as archive:
            for name, data in [*sorted(evidence.items()), ("source-manifest.json", source_manifest)]:
                info = tarfile.TarInfo(name)
                info.size = len(data)
                info.mode = 0o644
                info.uid = info.gid = 0
                info.uname = info.gname = ""
                info.mtime = 0
                archive.addfile(info, io.BytesIO(data))
        expected = io.BytesIO()
        with gzip.GzipFile(filename="", mode="wb", fileobj=expected, mtime=0) as compressed:
            compressed.write(legacy.getvalue())

        class BoundedFile:
            def __init__(self, stream):
                self.stream = stream
            def __enter__(self):
                return self
            def __exit__(self, *args):
                return self.stream.__exit__(*args)
            def __getattr__(self, name):
                return getattr(self.stream, name)
            def write(self, data):
                if len(data) > 1024 * 1024:
                    raise AssertionError("archive-sized compressed write")
                return self.stream.write(data)
            def read(self, size=-1):
                if not 0 < size <= 1024 * 1024:
                    raise AssertionError("unbounded artifact read")
                return self.stream.read(size)

        class Output:
            def __init__(self, path):
                self.path = path
            def open(self, mode):
                return BoundedFile(self.path.open(mode))

        with tempfile.TemporaryDirectory() as temporary:
            path = pathlib.Path(temporary) / "streamed.tar.gz"
            actual_sha = ASSEMBLER.write_archive(Output(path), evidence, source_manifest)
            self.assertEqual(path.read_bytes(), expected.getvalue())
            self.assertEqual(actual_sha, hashlib.sha256(expected.getvalue()).hexdigest())

    def test_go_capture_retains_nested_tool_input_and_archive_records(self):
        files = {}
        def add(name, data):
            files["go/" + name] = data
            return dict(path=name, sha256=VERIFIER_TEST.v.digest(data), sizeBytes=len(data))
        archive = add("files/package", b"package bytes")
        source = add("files/source", b"source bytes")
        command = add("commands/compile.json", VERIFIER_TEST.v.canonical(dict(
            inputs=[dict(originalPath="/source.go", file=source)],
            outputs=[dict(originalPath="/package.a", file=archive)])))
        packages = add("packages.json", VERIFIER_TEST.v.canonical([dict(retainedSources=[dict(file=source)])]))
        capture = add("build.json", VERIFIER_TEST.v.canonical(dict(
            kind="hostwright.go-build-capture.v1", commands=[command], packages=packages)))
        manifest = dict(loader=dict(buildCapture=dict(capture, path="go/build.json")))
        closure = ASSEMBLER.evidence_records(manifest, files.__getitem__)
        self.assertEqual(set(closure), set(files))
        for name, record in closure.items():
            self.assertEqual(record["sha256"], VERIFIER_TEST.v.digest(files[name]))
        files["go/commands/compile.json"] += b"changed"
        with self.assertRaisesRegex(ValueError, "evidence bytes mismatch"):
            ASSEMBLER.evidence_records(manifest, files.__getitem__)

    def fixture(self, root):
        manifest, inventory, payloads, files = VERIFIER_TEST.fixture()
        files = dict(files)
        files["licenses/runtime-license-inventory.json"] = VERIFIER_TEST.v.canonical(inventory)
        files["runtime-provenance/manifest.json"] = VERIFIER_TEST.v.canonical(manifest)
        files.update({"runtime-provenance/payloads/" + name: data for name, data in payloads.items()})
        files["upstream/kernel-source-signature.json"] = VERIFIER_TEST.v.canonical({
            "kind": "hostwright.kernel-source-signature.v1",
            "archiveSHA256": "f410638061a165c12f42ab871d2f3fcd525515359b5faeee80969cff84524df9",
            "fingerprint": "647F28654894E3BD457199BE38DBBDC86092693E",
            "signatureVerified": True,
            "exitStatus": 0,
        })
        for name, data in files.items():
            target = root.joinpath(*name.split("/"))
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
        return manifest, inventory, payloads, files

    def assemble(self, source, output, manifest):
        state = {"head": manifest["sourceCommit"], "clean": True,
                 "gitStatusSHA256": VERIFIER_TEST.v.digest(b"")}
        receipt = (source / "upstream/kernel-source-signature.json").read_bytes()
        return ASSEMBLER.assemble(source, output, ASSEMBLER.RELEASE_LINE.target().removeprefix("v"), state, receipt)

    def test_compiler_input_sidecars_and_nested_records_survive_archive(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            source = root / "input"
            source.mkdir()
            manifest, _, payloads, files = self.fixture(source)
            record, _ = VERIFIER_TEST.compiler_inputs_fixture(manifest, files)
            files["runtime-provenance/manifest.json"] = VERIFIER_TEST.v.canonical(manifest)
            for name, data in files.items():
                destination = source / name
                destination.parent.mkdir(parents=True, exist_ok=True)
                destination.write_bytes(data)
            closure = ASSEMBLER.evidence_records(manifest, lambda name: (source / name).read_bytes())
            self.assertIn("proof/headers/copied.h", closure)
            self.assertIn("proof/headers/empty.h", closure)
            self.assertIn("proof/headers/main.d", closure)
            output = root / "source.tar.gz"
            self.assemble(source, output, manifest)
            with tarfile.open(output) as archive:
                for name in (record["compilerInputs"]["path"], "proof/headers/copied.h", "proof/headers/main.d"):
                    self.assertEqual(archive.extractfile(name).read(), files[name])
                with mock.patch.object(VERIFIER_TEST.v, "authenticate"):
                    VERIFIER_TEST.v.verify_source_bundle(archive, manifest["sourceCommit"], payloads)
            (source / "proof/headers/main.d").write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "evidence bytes mismatch"):
                self.assemble(source, root / "tampered.tar.gz", manifest)

    def test_assembly_is_deterministic_and_verifier_consumable(self):
        with tempfile.TemporaryDirectory() as temporary:
            temporary = pathlib.Path(temporary)
            source = temporary / "input"
            source.mkdir()
            manifest, _, payloads, files = self.fixture(source)
            first = temporary / "first.tar.gz"
            second = temporary / "second.tar.gz"
            first_sha = self.assemble(source, first, manifest)
            second_sha = self.assemble(source, second, manifest)
            self.assertEqual(first_sha, second_sha)
            self.assertEqual(first.read_bytes(), second.read_bytes())
            with tarfile.open(first, "r:gz") as archive:
                self.assertEqual(
                    archive.getnames(),
                    [*sorted(files), "source-manifest.json"],
                )
                with mock.patch.object(VERIFIER_TEST.v, "authenticate"):
                    result = VERIFIER_TEST.v.verify_source_bundle(
                        archive, manifest["sourceCommit"], payloads
                    )
            self.assertEqual(result["payloadCount"], len(payloads))
            producer = manifest["producer"]
            identity = "https://github.com/hostwright/hostwright/.github/workflows/runtime-ingredients.yml@refs/heads/main"
            invocation = "https://github.com/hostwright/hostwright/actions/runs/%d/attempts/%d" % (
                producer["runID"], producer["attempt"]
            )
            def authenticated(command, stdout, **_):
                subject = pathlib.Path(command[3])
                certificate = {
                    "issuer": "https://token.actions.githubusercontent.com",
                    "buildSignerURI": identity,
                    "buildSignerDigest": manifest["sourceCommit"],
                    "sourceRepositoryURI": "https://github.com/hostwright/hostwright",
                    "sourceRepositoryDigest": manifest["sourceCommit"],
                    "sourceRepositoryRef": "refs/heads/main",
                    "runnerEnvironment": "github-hosted",
                    "runInvocationURI": invocation,
                }
                value = [{"verificationResult": {"signature": {"certificate": certificate},
                          "verifiedTimestamps": ["fixture"], "statement": {"subject": [
                              {"digest": {"sha256": VERIFIER_TEST.v.digest(subject.read_bytes())}}
                          ]}}}]
                stdout.write(json.dumps(value).encode())
                return subprocess.CompletedProcess(command, 0)
            with mock.patch("subprocess.run", side_effect=authenticated):
                version = ASSEMBLER.RELEASE_LINE.target().removeprefix("v")
                consumed = CORRESPONDING_SOURCE.verify(
                    first, expected_source=manifest["sourceCommit"],
                    expected_version=version,
                )
                with self.assertRaisesRegex(ValueError, "differs from accepted source/version"):
                    CORRESPONDING_SOURCE.verify(
                        first, expected_source=manifest["sourceCommit"], expected_version=version + "-rc.1"
                    )
            self.assertEqual(consumed["releaseSourceRevision"], manifest["sourceCommit"])

    def test_missing_changed_extra_and_symlink_inputs_are_rejected(self):
        for change in ("missing", "changed", "extra", "symlink"):
            with self.subTest(change=change), tempfile.TemporaryDirectory() as temporary:
                temporary = pathlib.Path(temporary)
                source = temporary / "input"
                source.mkdir()
                _, _, _, files = self.fixture(source)
                evidence = next(
                    name for name in files if name.startswith("proof/")
                )
                target = source.joinpath(*evidence.split("/"))
                if change == "missing":
                    target.unlink()
                elif change == "changed":
                    target.write_bytes(target.read_bytes() + b"changed")
                elif change == "extra":
                    (source / "unbound.txt").write_text("extra")
                else:
                    target.unlink()
                    target.symlink_to(source / "runtime-provenance/manifest.json")
                with self.assertRaises(ValueError):
                    self.assemble(source, temporary / "out.tar.gz", VERIFIER_TEST.v.parse((source / "runtime-provenance/manifest.json").read_bytes()))

    def test_schema_valid_but_unqualified_inventory_is_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            temporary = pathlib.Path(temporary)
            source = temporary / "input"
            source.mkdir()
            manifest, inventory, _, _ = self.fixture(source)
            inventory["status"] = "blocked"
            inventory_data = VERIFIER_TEST.v.canonical(inventory)
            (source / "licenses/runtime-license-inventory.json").write_bytes(inventory_data)
            manifest["runtimeInventorySHA256"] = VERIFIER_TEST.v.digest(inventory_data)
            (source / "runtime-provenance/manifest.json").write_bytes(
                VERIFIER_TEST.v.canonical(manifest)
            )
            with self.assertRaisesRegex(ValueError, "unresolved runtime license evidence"):
                self.assemble(source, temporary / "out.tar.gz", manifest)

    def test_pre_attestation_validation_keeps_subject_and_producer_bindings(self):
        for change, message in (("payload", "evidence bytes mismatch"), ("producer", "invalid producer binding")):
            with self.subTest(change=change), tempfile.TemporaryDirectory() as temporary:
                temporary = pathlib.Path(temporary)
                source = temporary / "input"
                source.mkdir()
                manifest, _, _, _ = self.fixture(source)
                if change == "payload":
                    record = manifest["payloads"][0]
                    target = source / "runtime-provenance/payloads" / record["path"]
                    target.write_bytes(target.read_bytes() + b"changed")
                else:
                    manifest["producer"]["commit"] = "0" * 40
                    (source / "runtime-provenance/manifest.json").write_bytes(
                        VERIFIER_TEST.v.canonical(manifest)
                    )
                with self.assertRaisesRegex(ValueError, message):
                    self.assemble(source, temporary / "out.tar.gz", manifest)


if __name__ == "__main__":
    unittest.main()
