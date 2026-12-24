#!/usr/bin/env python3
import argparse
import copy
import importlib.util
import json
import pathlib
import tempfile
import subprocess
import sys
import unittest
from unittest import mock


def module(name, filename):
    spec = importlib.util.spec_from_file_location(name, pathlib.Path(__file__).with_name(filename))
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


assembler = module('assembler', 'assemble-qualification.py')
fixtures = module('fixtures', 'test-staged-release.py')
stage = assembler.staged
FIXTURE_VERSION = fixtures.FIXTURE_VERSION


class AssemblyTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = pathlib.Path(self.temporary.name)
        self.bundle = self.root / 'stage'
        self.raw = self.root / 'input'
        self.raw.mkdir()
        (self.bundle / 'release').mkdir(parents=True)
        (self.bundle / 'Formula').mkdir()
        manifest = dict(artifactID='fixture', sourceCommit='a'*40, packageVersion=FIXTURE_VERSION,
                        releaseTag='v' + FIXTURE_VERSION, payloadFiles=[dict(path='bin/hostwrightd', sha256='c'*64)])
        for key, name in [('archive','artifact.zip'), ('package','artifact.pkg'),
                          ('archiveSBOM','archive.spdx.json'), ('packageSBOM','pkg.spdx.json')]:
            path = self.bundle / 'release' / name
            path.write_bytes(key.encode())
            manifest[key] = dict(fileName=name, sha256=stage.digest(path))
        for name in ('release-manifest.json.cms','SHA256SUMS','SHA256SUMS.cms',
                     'provenance.intoto.json','provenance.intoto.json.cms',
                     'release-evidence.json','release-evidence.json.cms'):
            (self.bundle / 'release' / name).write_text('cryptographic fixture')
        (self.bundle / 'release/release-manifest.json').write_text(json.dumps(manifest))
        (self.bundle / 'Formula/hostwright.rb').write_text('formula')
        self.binding = fixtures.source_fixture(self.bundle)
        runtime_scan = fixtures.runtime_scan_fixture(self.bundle)
        inventory = stage.inventory(self.bundle, 'a'*40, FIXTURE_VERSION, '123', '1', runtime_scan=runtime_scan)
        (self.bundle / 'stage-inventory.json').write_text(json.dumps(inventory))
        inventory_hash = stage.digest(self.bundle / 'stage-inventory.json')
        self.inputs = dict(kind='hostwright.qualification-inputs.v1', gates={})
        self.reports = {}
        for name in stage.REQUIRED_GATES:
            lane = self.raw / name
            lane.mkdir()
            (lane / 'raw.log').write_text('retained command output; exit=0')
            raw_hash = stage.digest(lane / 'raw.log')
            self.review_hash = raw_hash
            gate = fixtures.gate_fixture(name, raw_hash, inventory_hash, self.binding)
            if name == 'working-product':
                self.proof = dict(kind='hostwright.cluster-verification.v1', tier='T4', mode='live',
                    controlNodeUUID='11111111-1111-1111-1111-111111111111',
                    workerNodeUUIDs=['22222222-2222-2222-2222-222222222222'],
                    verifiedRelease=dict(artifactKind='archive', packageVersion=FIXTURE_VERSION,
                        releaseTag='v'+FIXTURE_VERSION, sourceCommit='a'*40, daemonSHA256='c'*64),
                    artifactSHA256=manifest['archive']['sha256'], bundleSHA256='d'*64,
                    proofManifestSHA256='e'*64, scenarios={f'S{i}': 'passed' for i in range(1, 15)})
                self.proof['scenarios']['S15'] = 'unproved-two-node-topology'
                self.write_proof(self.proof, gate)
            path = lane / 'complete.json'
            path.write_text(json.dumps(gate))
            self.reports[name] = gate
            self.inputs['gates'][name] = f'{name}/complete.json'
        self.input_path = self.raw / 'qualification-inputs.json'
        self.input_path.write_text(json.dumps(self.inputs))
        self.args = argparse.Namespace(commit='a'*40, version=FIXTURE_VERSION, run='123', attempt='1',
            stage=self.bundle,
            input_root=self.raw, inputs='qualification-inputs.json', output=self.root / 'export')

    def write_proof(self, proof, gate):
        path = self.raw / 'working-product/cluster-verification.json'
        path.write_text(json.dumps(proof))
        gate['attachments'][path.name] = stage.digest(path)
        (path.parent / 'complete.json').write_text(json.dumps(gate))

    def test_live_proof_refusals_even_when_attachment_hash_matches(self):
        gate = copy.deepcopy(self.reports['working-product'])
        del gate['attachments']['cluster-verification.json']
        (self.raw / 'working-product/complete.json').write_text(json.dumps(gate))
        with self.assertRaisesRegex(ValueError, 'cluster-verification'):
            self.assemble()
        for key, value in [('kind', None), ('tier', 'T3'), ('mode', 'rehearsal'),
                           ('workerNodeUUIDs', [self.proof['controlNodeUUID']]),
                           ('workerNodeUUIDs', []), ('controlNodeUUID', 'bad'),
                           ('recordingWorkerDaemonSHA256', 'f'*64), ('bundleSHA256', None),
                           ('artifactSHA256', 'a'*64), ('proofManifestSHA256', '0'*64),
                           ('verifiedRelease', dict(self.proof['verifiedRelease'], sourceCommit='b'*40)),
                           ('verifiedRelease', dict(self.proof['verifiedRelease'], artifactKind='package')),
                           ('verifiedRelease', dict(self.proof['verifiedRelease'], daemonSHA256='b'*64)),
                           ('scenarios', {}), ('scenarios', dict(self.proof['scenarios'], S15='passed')),
                           ('scenarios', dict(self.proof['scenarios'], S9='failed')),
                           ('scenarios', dict(self.proof['scenarios'], S16='passed'))]:
            changed = dict(self.proof, **{key: value})
            self.write_proof(changed, gate)
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                self.assemble()
            self.assertFalse(self.args.output.exists())

    def test_three_nodes_must_prove_relay(self):
        self.proof['workerNodeUUIDs'].append('33333333-3333-3333-3333-333333333333')
        self.write_proof(self.proof, self.reports['working-product'])
        with self.assertRaisesRegex(ValueError, 'outcomes'):
            self.assemble()
        self.proof['scenarios']['S15'] = 'passed'
        self.write_proof(self.proof, self.reports['working-product'])
        self.assemble()

    def assemble(self):
        with mock.patch.object(stage.source_stage, 'verify_contract', return_value=self.binding):
            return assembler.assemble(self.args)

    def test_real_receipt_export_roundtrips_retention_and_acceptance(self):
        digest = self.assemble()
        output = self.args.output
        inventory = stage.load(output / 'evidence-inventory.json')
        self.assertEqual(digest, stage.digest(output / 'evidence-inventory.json'))
        self.assertEqual(set(inventory['files']), {p.relative_to(output).as_posix()
            for p in output.rglob('*') if p.is_file() and p.name != 'evidence-inventory.json'})
        fixtures.retention.retain(output, self.root / 'retained', digest, 'a'*40, FIXTURE_VERSION)
        args = argparse.Namespace(**vars(self.args), evidence=output, producer='maintainer', acceptance_run='456')
        args.output = self.root / 'accepted.json'
        with mock.patch.object(stage.source_stage, 'verify_contract', return_value=self.binding):
            assembler.acceptance.accept(args)
        self.assertEqual(set(stage.load(args.output)['gates']), stage.REQUIRED_GATES)
        receipt = stage.load(args.output)
        command = [sys.executable, str(pathlib.Path(__file__).with_name('staged-release.py')),
                   'receipt', '--root', str(self.bundle), '--commit', 'a'*40, '--version', FIXTURE_VERSION,
                   '--run', '123', '--attempt', '1', '--receipt', str(args.output)]
        self.assertEqual(subprocess.run(command, capture_output=True).returncode, 0)
        self.assertEqual(receipt['clusterProof']['scenarios'], self.proof['scenarios'])
        self.assertEqual(receipt['clusterProof']['workerCount'], 1)
        self.assertNotIn(self.proof['controlNodeUUID'], args.output.read_text())
        for field, value in [('clusterProof', None), ('gates', {}), ('qualificationPolicy', 'old'), ('inventorySHA256', 'f'*64)]:
            changed = copy.deepcopy(receipt); changed[field] = value
            args.output.write_text(json.dumps(changed))
            with self.subTest(field=field):
                self.assertNotEqual(subprocess.run(command, capture_output=True).returncode, 0)
        args.output.write_text(json.dumps(receipt))

        raw = output / 'raw/source/complete.json'
        self.assertEqual(raw.read_bytes(), (self.raw / 'source/complete.json').read_bytes())
        with self.assertRaises(ValueError): self.assemble()

    def test_invalid_lane_never_creates_an_export(self):
        path = self.raw / 'working-product/complete.json'
        original = self.reports['working-product']
        changes = [('sourceCommit','b'*40), ('version',f'{FIXTURE_VERSION}-rc.2'), ('status','blocked'),
                   ('executionMode','mock'), ('sourceCleanAfter',False),
                   ('cleanupStatus','failed'), ('inventorySHA256','f'*64),
                   ('passedChecks',[]), ('attachments',{}), ('blockers',['unsupported'])]
        for field, value in changes:
            changed = copy.deepcopy(original); changed[field] = value
            path.write_text(json.dumps(changed))
            with self.subTest(field=field), self.assertRaises(ValueError): self.assemble()
            self.assertFalse(self.args.output.exists())
        path.write_text('[]')
        with self.assertRaisesRegex(ValueError, 'must be an object'): self.assemble()
        self.assertFalse(self.args.output.exists())
        path.write_text(json.dumps(original))
        (self.raw / 'working-product/raw.log').write_text('tampered output')
        with self.assertRaises(ValueError): self.assemble()
        self.assertFalse(self.args.output.exists())

    def test_missing_gate_and_unsafe_raw_paths_are_rejected(self):
        changed=copy.deepcopy(self.inputs); changed['gates'].pop('documentation')
        self.input_path.write_text(json.dumps(changed))
        with self.assertRaises(ValueError): self.assemble()
        self.input_path.write_text(json.dumps(self.inputs))
        report=self.raw/'documentation/complete.json'
        raw=report.read_bytes(); report.unlink()
        outside=self.root/'outside.json'; outside.write_bytes(raw); report.symlink_to(outside)
        with self.assertRaises(ValueError): self.assemble()
        report.unlink(); report.write_bytes(raw)
        changed=copy.deepcopy(self.reports['documentation'])
        changed['attachments']={'../source/raw.log':self.review_hash}
        report.write_text(json.dumps(changed))
        with self.assertRaises(ValueError): self.assemble()
        self.assertFalse(self.args.output.exists())

    def test_changed_json_cannot_be_parsed_under_an_older_digest(self):
        original_load = stage.load
        targets = [self.bundle / 'stage-inventory.json', self.input_path,
                   self.raw / 'documentation/complete.json']
        for target in targets:
            original = target.read_bytes()
            def swap_before_parse(path, expected_sha256=None):
                if path == target:
                    target.write_bytes(original + b'\n')
                    try:
                        return original_load(path, expected_sha256=expected_sha256)
                    finally:
                        target.write_bytes(original)
                return original_load(path, expected_sha256=expected_sha256)
            with self.subTest(path=target.name), mock.patch.object(stage, 'load', side_effect=swap_before_parse):
                with self.assertRaisesRegex(ValueError, 'between binding and parsing'):
                    self.assemble()
            self.assertFalse(self.args.output.exists())

    def test_acceptance_binds_parsed_gate_and_inventory_bytes(self):
        self.assemble()
        args = argparse.Namespace(**vars(self.args), evidence=self.args.output,
                                  producer='maintainer', acceptance_run='456')
        args.output = self.root / 'accepted.json'
        original_load = stage.load
        for target in (self.bundle / 'stage-inventory.json',
                       args.evidence / 'documentation.json'):
            original = target.read_bytes()
            for timing in ('before-parse', 'after-parse'):
                def replace_during_read(path, expected_sha256=None):
                    if path == target:
                        if timing == 'before-parse':
                            target.write_bytes(original + b'\n')
                        value = original_load(path, expected_sha256=expected_sha256)
                        if timing == 'after-parse':
                            target.write_bytes(original + b'\n')
                        return value
                    return original_load(path, expected_sha256=expected_sha256)
                try:
                    with self.subTest(path=target.name, timing=timing), \
                         mock.patch.object(stage, 'load', side_effect=replace_during_read), \
                         mock.patch.object(stage.source_stage, 'verify_contract', return_value=self.binding):
                        with self.assertRaises(ValueError):
                            assembler.acceptance.accept(args)
                    self.assertFalse(args.output.exists())
                finally:
                    target.write_bytes(original)


if __name__ == '__main__':
    unittest.main()
