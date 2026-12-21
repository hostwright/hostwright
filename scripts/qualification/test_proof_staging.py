import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
import uuid

SPEC = importlib.util.spec_from_file_location("proof_staging", Path(__file__).with_name("proof_staging.py"))
stage = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(stage)


class ProofStagingTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.source = self.root / "source"
        self.trust = self.root / "trust fixture"
        self.output = self.root / "bound"
        self.nodes = [str(uuid.uuid4()) for _ in range(4)]
        self.network = "manifest-index/probe.json"
        self.manifests = {
            self.network: stage.encode({"services": {"probe": {"command": ["serve", "--node", self.nodes[1]]}}}),
            "manifest-index/shared.yaml": b"version: 3\n",
        }
        self.trust_files = {
            "trusted-root.json": b"{}",
            "signed.yaml": b"imageTrust:\n  trustedRoot: /old/trusted-root.json\n",
            "unsigned.yaml": b"imageTrust:\n  trustedRoot: /old/trusted-root.json\n",
        }
        self.binding = {
            "nodes": dict(zip(("control", "worker"), self.nodes)),
            "pins": {"network": {"file": "probe.json", "digest": stage.digest(self.manifests[self.network])}},
        }
        self.manifest_pin = self.write_files(self.source, self.manifests)
        self.trust_pin = self.write_files(self.trust, self.trust_files)
        (self.source / "binding.json").write_bytes(stage.encode(self.binding))

    def write_files(self, root, files):
        for name, value in files.items():
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_bytes(value)
        sums = stage.checksums(files)
        (root / "SHA256SUMS").write_bytes(sums)
        return stage.digest(sums)

    def bind(self, worker=None):
        return stage.bind(self.source, self.trust, self.nodes[2], worker or self.nodes[3],
                          self.output, self.manifest_pin, self.trust_pin, stage.digest(stage.encode(self.binding)))

    def test_fresh_roster_and_relocated_trust(self):
        sums = stage.inventory(self.output, self.bind())
        for name, pin in sums.items():
            stage.checked(self.output / name, pin)
        pins = json.loads((self.output / "approved-index.json").read_bytes())
        self.assertEqual(sums[self.network], pins["network"]["digest"])
        self.assertIn(self.nodes[3], (self.output / self.network).read_text())
        for name in ("s6-signed.yaml", "s6-unsigned.yaml"):
            path = self.output / "manifest-index" / name
            self.assertIn(json.dumps(str(self.trust.resolve() / "trusted-root.json")), path.read_text())
        self.assertEqual((self.source / self.network).read_bytes(), self.manifests[self.network])
        with self.assertRaises(FileExistsError):
            self.bind()

    def test_stale_duplicate_or_invalid_node(self):
        for worker in self.nodes[:3] + ["invalid", str(uuid.UUID(int=0))]:
            with self.subTest(worker=worker), self.assertRaises(ValueError):
                self.bind(worker)
        self.assertFalse(self.output.exists())

    def test_stale_reference_outside_probe(self):
        self.manifests["manifest-index/shared.yaml"] = self.nodes[0].encode()
        self.manifest_pin = self.write_files(self.source, self.manifests)
        with self.assertRaisesRegex(ValueError, "Stale"):
            self.bind()
        self.assertFalse(self.output.exists())

    def test_changed_trust_root_or_checksum_list(self):
        (self.trust / "trusted-root.json").write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "Digest"):
            self.bind()
        self.write_files(self.trust, self.trust_files)
        (self.source / "SHA256SUMS").write_bytes(b"")
        with self.assertRaisesRegex(ValueError, "Digest"):
            self.bind()
        self.assertFalse(self.output.exists())

    def test_reject_unexpected_probe_command(self):
        self.manifests[self.network] = self.manifests[self.network].replace(b"--node", b"--other")
        self.manifest_pin = self.write_files(self.source, self.manifests)
        self.binding["pins"]["network"]["digest"] = stage.digest(self.manifests[self.network])
        (self.source / "binding.json").write_bytes(stage.encode(self.binding))
        with self.assertRaisesRegex(ValueError, "probe identity"):
            self.bind()

    def test_pack_only_reviewed_inputs_and_run_transferred_tool(self):
        files = {"images/" + name: name.encode() for name in stage.IMAGES}
        files["private.txt"] = b"excluded"
        pin = self.write_files(self.root, files)
        archive = self.root / "extra.tar"
        self.assertEqual(stage.pack(self.root, pin, archive), stage.digest(archive.read_bytes()))
        with tarfile.open(archive) as bundle:
            self.assertEqual(set(bundle.getnames()), {"extra.sha256"}
                             | {"images/" + name for name in stage.IMAGES}
                             | {"scripts/qualification/" + name for name in stage.TOOLS})
            for entry in bundle:
                self.assertTrue(entry.isfile())
                self.assertEqual(entry.mode, 0o600)
                if entry.name.startswith("scripts/qualification/"):
                    (self.root / Path(entry.name).name).write_bytes(bundle.extractfile(entry).read())
        for tool in stage.TOOLS:
            if tool == "sdk_qualification_observer.py":
                continue
            with self.subTest(tool=tool):
                subprocess.run([sys.executable, "-E", "-B", self.root / tool, "--help"],
                               cwd=self.root, check=True, capture_output=True)
        with self.assertRaises(FileExistsError):
            stage.pack(self.root, pin, archive)

    def test_refuse_changed_binding_and_ambiguous_trust_path(self):
        path = self.source / "binding.json"
        path.write_bytes(b"{}")
        with self.assertRaisesRegex(ValueError, "Digest"):
            self.bind()
        path.write_bytes(stage.encode(self.binding))
        self.trust_files["unsigned.yaml"] *= 2
        self.trust_pin = self.write_files(self.trust, self.trust_files)
        with self.assertRaisesRegex(ValueError, "trust root"):
            self.bind()
        self.assertFalse(self.output.exists())

    def test_changed_image_never_published(self):
        files = {"images/" + name: b"approved" for name in stage.IMAGES}
        pin = self.write_files(self.root, files)
        (self.root / "images" / stage.IMAGES[-1]).write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "Digest"):
            stage.pack(self.root, pin, self.output)
        self.assertFalse(self.output.exists())
