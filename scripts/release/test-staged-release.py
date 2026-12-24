#!/usr/bin/env python3
import argparse
import contextlib
import copy
import io
from unittest import mock
import importlib.util
import json
import os
import pathlib
import shutil
import re
import tempfile
import textwrap
import subprocess
import sys
import unittest
spec = importlib.util.spec_from_file_location('stage', pathlib.Path(__file__).with_name('staged-release.py'))
stage = importlib.util.module_from_spec(spec)
spec.loader.exec_module(stage)
FIXTURE_VERSION = stage.RELEASE_LINE.target().removeprefix('v')
retain_spec = importlib.util.spec_from_file_location('retain', pathlib.Path(__file__).with_name('retain-evidence.py'))
retention = importlib.util.module_from_spec(retain_spec)
retain_spec.loader.exec_module(retention)

def source_fixture(root,commit='a'*40,version=FIXTURE_VERSION):
    source=root/'source';source.mkdir()
    manifest=dict(kind='hostwright.corresponding-source.v1',schemaVersion=1,releaseSourceRevision=commit,version=version,status='prepared-not-release-qualified',publicationRoute='same-github-release-alongside-binaries',upstreamSignatureVerified=True,preparedSourceState=dict(head=commit,clean=True,gitStatusSHA256=stage.source_stage.EMPTY_STATUS_SHA256))
    name=stage.source_stage.archive_name(commit,version);(source/name).write_bytes(b'structural stage fixture; cryptographic verifier tested separately')
    (source/'source-manifest.json').write_bytes(stage.source_stage.canonical(manifest))
    (source/'SOURCE_SHA256SUMS').write_text(stage.digest(source/name)+'  '+name+'\n'+stage.digest(source/'source-manifest.json')+'  source-manifest.json\n')
    return stage.source_stage.descriptor(root,commit,version)

def release_bundle(root, version):
    (root / 'release').mkdir(); (root / 'Formula').mkdir()
    manifest = dict(artifactID='fixture', sourceCommit='a'*40, packageVersion=version, releaseTag='v'+version,
                    payloadFiles=[dict(path='bin/hostwrightd', sha256='c'*64)])
    for key, name in [('archive','artifact.zip'), ('package','artifact.pkg'), ('archiveSBOM','artifact.archive.spdx.json'), ('packageSBOM','artifact.pkg.spdx.json')]:
        path = root / 'release' / name; path.write_bytes(key.encode()); manifest[key] = dict(fileName=name, sha256=stage.digest(path))
    for name in ('release-manifest.json.cms','SHA256SUMS','SHA256SUMS.cms','provenance.intoto.json','provenance.intoto.json.cms','release-evidence.json','release-evidence.json.cms'):
        (root / 'release' / name).write_text('test')
    (root / 'release/release-manifest.json').write_text(json.dumps(manifest)); (root / 'Formula/hostwright.rb').write_text('formula')
    source_fixture(root, version=version)

def runtime_scan_fixture(root):
    manifest = stage.load(root / 'release/release-manifest.json')
    return dict(schemaVersion=1, kind='hostwright-test-runtime-artifact-scan', artifactID=manifest['artifactID'],
                archiveSHA256=manifest['archive']['sha256'], daemonSHA256=manifest['payloadFiles'][0]['sha256'],
                machOFiles=2, status='passed', findings=[])

accept_spec=importlib.util.spec_from_file_location('acceptance',pathlib.Path(__file__).with_name('accept-qualification.py'))
acceptance=importlib.util.module_from_spec(accept_spec);accept_spec.loader.exec_module(acceptance)

def gate_fixture(name, raw_hash, inventory_hash, source_binding):
    return dict(qualificationPolicy=stage.QUALIFICATION_POLICY,
                sourceCommit='a'*40, version=FIXTURE_VERSION, status='passed', executionMode='real',
                sourceCleanBefore=True, sourceCleanAfter=True, blockers=[], failures=[],
                attachments={'raw.log':raw_hash}, cleanupStatus='passed', unresolvedP0P1=0,
                inventorySHA256=inventory_hash, passedChecks=sorted(acceptance.REQUIRED_CHECKS[name]),
                providerChecks={p:sorted(acceptance.PROVIDER_CHECKS) for p in acceptance.PROVIDERS},
                passedWebsiteChecks=sorted(acceptance.WEBSITE_CHECKS),
                websiteCommit='c'*40, websiteSourceClean=True, correspondingSource=source_binding,
                runtimeSourceLicenseStatus='qualified', independentlyVerifiedKernelSignature=True)

class StagingTests(unittest.TestCase):
    def test_retention_copies_only_exact_complete_export(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary); evidence = root/'evidence'; evidence.mkdir()
            (evidence/'raw.log').write_text('retained raw evidence')
            for name in stage.REQUIRED_GATES:
                (evidence/(name+'.json')).write_text(json.dumps({'sourceCommit':'a'*40, 'version':FIXTURE_VERSION}))
            files={p.name:stage.digest(p) for p in evidence.iterdir()}
            inventory=evidence/'evidence-inventory.json'
            inventory.write_text(json.dumps(dict(kind='hostwright.qualification-export.v1', sourceCommit='a'*40, version=FIXTURE_VERSION, files=files)))
            expected=stage.digest(inventory)
            retention.retain(evidence, root/'copied', expected, 'a'*40, FIXTURE_VERSION)
            self.assertEqual(stage.digest(root/'copied/raw.log'), files['raw.log'])
            with self.assertRaises(ValueError): retention.retain(evidence, root/'wrong-source', expected, 'b'*40, FIXTURE_VERSION)
            with self.assertRaises(ValueError): retention.retain(evidence, root/'wrong-version', expected, 'a'*40, FIXTURE_VERSION + '-rc.1')
            (evidence/'extra').write_text('unlisted')
            with self.assertRaises(ValueError): retention.retain(evidence, root/'extra-output', expected, 'a'*40, FIXTURE_VERSION)
            (evidence/'extra').unlink(); (evidence/'raw.log').write_text('changed')
            with self.assertRaises(ValueError): retention.retain(evidence, root/'tampered-output', expected, 'a'*40, FIXTURE_VERSION)
            self.assertFalse((root/'tampered-output').exists())

    def test_proof_candidate_matches_only_the_rehearsed_stable_stage(self):
        checker = load_script('proof_candidate', 'proof-candidate.py')
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            bundle = root / 'stage'
            bundle.mkdir()
            release_bundle(bundle, FIXTURE_VERSION)
            scan = runtime_scan_fixture(bundle)
            inventory = stage.inventory(bundle, 'a'*40, FIXTURE_VERSION, '123', '1', runtime_scan=scan)
            path = bundle / 'stage-inventory.json'
            path.write_text(json.dumps(inventory))
            args = argparse.Namespace(stage=bundle, commit='a'*40, run='123', attempt='1',
                inventory_sha256=stage.digest(path), pair=root / 'pair.json', artifact=root / 'transfer.zip')
            shutil.copyfile(bundle / 'release/artifact.zip', args.artifact)
            pair = dict(kind='hostwright-cluster-rehearsal-pair', schemaVersion=1, tier='T3', status='verified',
                artifactSHA256=scan['archiveSHA256'], runLog=dict(attempts=[3, 4]),
                verifiedRelease=dict(sourceCommit=args.commit, packageVersion=FIXTURE_VERSION,
                    releaseTag='v'+FIXTURE_VERSION, artifactKind='archive', daemonSHA256='c'*64),
                runs=[dict(bundleSHA256=d*64, controlNodeUUID=f'00000000-0000-0000-0000-0000000000{d}1',
                           workerNodeUUIDs=[f'00000000-0000-0000-0000-0000000000{d}2']) for d in ('a', 'b')],
                scenarios={f'S{i}': 'passed' for i in range(1, 15)})
            pair['scenarios']['S15'] = 'unproved-two-node-topology'

            def pin(value):
                args.pair.write_text(json.dumps(value))
                args.pair_sha256 = stage.digest(args.pair)

            pin(pair)
            self.assertEqual(checker.check(args), scan['archiveSHA256'])
            reused = copy.deepcopy(pair['runs'])
            reused[1]['workerNodeUUIDs'] = [reused[0]['controlNodeUUID']]
            for key, value in [('runs', reused), ('tier', 'T4'), ('status', 'failed'), ('artifactSHA256', 'e'*64),
                               ('runs', pair['runs'][:1]*2), ('runLog', dict(attempts=[1, 3])),
                               ('scenarios', dict(pair['scenarios'], S15='passed')),
                               ('verifiedRelease', dict(pair['verifiedRelease'], packageVersion=FIXTURE_VERSION+'-dev.1')),
                               ('verifiedRelease', dict(pair['verifiedRelease'], sourceCommit='b'*40)),
                               ('verifiedRelease', dict(pair['verifiedRelease'], artifactKind='package'))]:
                pin(dict(pair, **{key: value}))
                with self.subTest(key=key), self.assertRaises(ValueError):
                    checker.check(args)
            pin(pair)
            for key in ('inventory_sha256', 'pair_sha256'):
                with mock.patch.object(args, key, 'f'*64), self.assertRaises(ValueError):
                    checker.check(args)
            args.artifact.write_bytes(b'different transfer bytes')
            with self.assertRaisesRegex(ValueError, 'transfer input'):
                checker.check(args)

    def test_explicit_channel_bounds(self):
        for suffix in ('-dev.1', '-dev.999', '-rc.1', '-rc.99', ''):
            version = FIXTURE_VERSION + suffix
            self.assertEqual(stage.version(version), version)
        for suffix in ('-dev.0', '-dev.1000', '-dev.01', '-rc.0', '-rc.100', '+meta'):
            with self.assertRaises(ValueError): stage.version(FIXTURE_VERSION + suffix)
        other_version = '0.0.2' if FIXTURE_VERSION != '0.0.2' else '0.0.3'
        with self.assertRaises(ValueError): stage.version(other_version)
    def test_duplicate_json_and_symlink_refused(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            path = root / 'receipt.json'
            path.write_text('{"status":"failed","status":"passed"}')
            with self.assertRaises(ValueError): stage.load(path)
            link = root / 'link'; link.symlink_to(path)
            with self.assertRaises(ValueError): stage.digest(link)
            outside = root / 'outside'; outside.mkdir(); (outside / 'raw.log').write_text('raw')
            evidence = root / 'evidence'; evidence.mkdir(); (evidence / 'linked').symlink_to(outside, target_is_directory=True)
            with self.assertRaises(ValueError): stage.contained_digest(evidence, 'linked/raw.log')
            with self.assertRaises(ValueError): stage.contained_digest(evidence, '../outside/raw.log')
            (evidence / 'raw.log').write_text('raw')
            self.assertEqual(stage.contained_digest(evidence, 'raw.log'), stage.digest(evidence / 'raw.log'))
    def test_exact_inventory_source_version_assets(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            release_bundle(root, FIXTURE_VERSION)
            scan = runtime_scan_fixture(root)
            inventory = stage.inventory(root, 'a'*40, FIXTURE_VERSION, '123', '1', runtime_scan=scan)
            self.assertEqual(len(inventory['files']), 16)
            for commit, version in [('b'*40,FIXTURE_VERSION), ('a'*40,FIXTURE_VERSION + '-rc.1')]:
                with self.assertRaises(ValueError):
                    stage.inventory(root, commit, version, '123', '1', runtime_scan=scan)
            (root/'release/unexpected').write_text('extra')
            with self.assertRaises(ValueError):
                stage.inventory(root, 'a'*40, FIXTURE_VERSION, '123', '1', runtime_scan=scan)

    def test_stage_retains_a_passing_runtime_scan_bound_to_the_archive(self):
        with tempfile.TemporaryDirectory() as temporary:
            parent = pathlib.Path(temporary)
            root = parent / 'bundle'
            root.mkdir()
            release_bundle(root, FIXTURE_VERSION)
            report = runtime_scan_fixture(root)
            scan = parent / 'runtime-scan.json'
            scan.write_text(json.dumps(report))
            options = ['--root', str(root), '--commit', 'a'*40, '--version', FIXTURE_VERSION, '--run', '123', '--attempt', '1']
            missing = subprocess.run([sys.executable, stage.__file__, 'stage', *options], capture_output=True, text=True)
            self.assertNotEqual(missing.returncode, 0)
            self.assertIn('requires a recording runtime scan receipt', missing.stderr)
            subprocess.run([sys.executable, stage.__file__, 'stage', *options, '--runtime-scan', str(scan)], check=True)
            path = root / 'stage-inventory.json'
            recorded = stage.load(path)
            self.assertEqual(recorded['recordingRuntimeScan'], report)
            subprocess.run([sys.executable, stage.__file__, 'verify', *options], check=True)
            for change in ({'archiveSHA256': 'b'*64}, {'daemonSHA256': 'b'*64}, {'daemonSHA256': 'C'*64},
                           {'artifactID': 'different'}, {'machOFiles': True},
                           {'status': 'failed'}, {'findings': ['recording marker']}):
                with self.subTest(change=change):
                    path.write_text(json.dumps({**recorded, 'recordingRuntimeScan': {**report, **change}}))
                    with self.assertRaisesRegex(ValueError, 'scan must pass for the exact staged archive'):
                        stage.verified_inventory(root, 'a'*40, FIXTURE_VERSION, '123', '1')
            manifest_path = root / 'release/release-manifest.json'
            manifest = stage.load(manifest_path)
            for payload in ([], manifest['payloadFiles'] * 2, [dict(path='bin/hostwrightd', sha256='d'*64)]):
                manifest_path.write_text(json.dumps({**manifest, 'payloadFiles': payload}))
                with self.assertRaisesRegex(ValueError, 'scan must pass for the exact staged archive'):
                    stage.inventory(root, 'a'*40, FIXTURE_VERSION, '123', '1', runtime_scan=report)
            manifest_path.write_text(json.dumps(manifest))
            path.write_text(json.dumps({key: value for key, value in recorded.items() if key != 'recordingRuntimeScan'}))
            with self.assertRaisesRegex(ValueError, 'requires a recording runtime scan receipt'):
                stage.verified_inventory(root, 'a'*40, FIXTURE_VERSION, '123', '1')

    def test_historical_release_line_still_accepts_its_retained_inventory(self):
        with tempfile.TemporaryDirectory() as temporary, mock.patch.object(stage.RELEASE_LINE, 'target', return_value='v0.0.2'):
            root = pathlib.Path(temporary)
            release_bundle(root, '0.0.2')
            inventory = stage.inventory(root, 'a'*40, '0.0.2', '123', '1')
            (root / 'stage-inventory.json').write_text(json.dumps(inventory))
            self.assertEqual(stage.verified_inventory(root, 'a'*40, '0.0.2', '123', '1')[0], inventory)


class QualificationGateTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = pathlib.Path(self.temporary.name)
        (self.root / 'raw.log').write_text('command exit=0; actual observations retained')
        self.raw_hash = stage.digest(self.root / 'raw.log')

    def validate(self, name, gate):
        acceptance.validate_gate(name, gate, self.root, 'a'*40, FIXTURE_VERSION, 'b'*64, {})

    def gate(self, name):
        return gate_fixture(name, self.raw_hash, 'b'*64, {})

    def test_each_group_requires_its_checks_without_duplicates(self):
        for name in stage.REQUIRED_GATES:
            original = self.gate(name)
            self.validate(name, original)
            for outcome in original['passedChecks']:
                changed = copy.deepcopy(original); changed['passedChecks'].remove(outcome)
                with self.subTest(name=name, missing=outcome), self.assertRaises(ValueError):
                    self.validate(name, changed)
            changed = copy.deepcopy(original); changed['passedChecks'].append(changed['passedChecks'][0])
            with self.assertRaises(ValueError): self.validate(name, changed)

    def test_failed_cleanup_wrong_source_and_artifact_cannot_pass(self):
        for name in stage.REQUIRED_GATES:
            fields = [('executionMode','fixture'), ('status','blocked'), ('sourceCleanBefore',False),
                      ('sourceCleanAfter',False), ('blockers',['unavailable']), ('failures',['failed']),
                      ('sourceCommit','c'*40), ('version',FIXTURE_VERSION + '-rc.2'), ('qualificationPolicy','old')]
            if name != 'source': fields.append(('inventorySHA256','d'*64))
            if name in {'installation','working-product','documentation'}: fields.append(('cleanupStatus','failed'))
            for field, value in fields:
                changed = self.gate(name); changed[field] = value
                with self.subTest(name=name, field=field), self.assertRaises(ValueError):
                    self.validate(name, changed)

    def test_every_provider_requires_stats_logs_and_one_lifecycle(self):
        for provider in acceptance.PROVIDERS:
            for operation in acceptance.PROVIDER_CHECKS:
                changed = self.gate('working-product'); changed['providerChecks'][provider].remove(operation)
                with self.subTest(provider=provider, operation=operation), self.assertRaises(ValueError):
                    self.validate('working-product', changed)
        changed = self.gate('working-product'); changed['providerChecks'].pop(next(iter(acceptance.PROVIDERS)))
        with self.assertRaises(ValueError): self.validate('working-product', changed)

    def test_content_findings_and_tampered_evidence_are_rejected(self):
        for field, value in [('unresolvedP0P1',1), ('unresolvedP0P1',False),
                             ('correspondingSource',{'wrong':True}), ('runtimeSourceLicenseStatus','pending'),
                             ('independentlyVerifiedKernelSignature',False)]:
            changed=self.gate('artifact-integrity'); changed[field]=value
            with self.subTest(field=field), self.assertRaises(ValueError): self.validate('artifact-integrity',changed)
        (self.root/'raw.log').write_text('tampered')
        with self.assertRaises(ValueError): self.validate('source',self.gate('source'))

    def test_website_checks_remain_bound_to_a_clean_commit(self):
        for field,value in [('websiteCommit','main'),('websiteCommit','0'*40),('websiteSourceClean',False),('passedWebsiteChecks',[])]:
            changed=self.gate('documentation'); changed[field]=value
            with self.subTest(field=field), self.assertRaises(ValueError): self.validate('documentation',changed)
        path=self.root/'nan.json'; path.write_text('{"duration":NaN}')
        with self.assertRaises(ValueError): stage.load(path)


def load_script(name, filename, directory=pathlib.Path(__file__).parent):
    script_spec = importlib.util.spec_from_file_location(name, directory / filename)
    module = importlib.util.module_from_spec(script_spec)
    script_spec.loader.exec_module(module)
    return module


def published_fixture(version, prerelease, commit='a'*40, run='42'):
    files = {f'release/asset-{index}.bin': f'{index:064x}' for index in range(16)}
    receipt = dict(kind='hostwright.promotion-receipt.v3', qualificationPolicy=stage.QUALIFICATION_POLICY,
                   acceptanceRunID=run, sourceCommit=commit, version=version, files=files)
    if stage.requires_cluster(version):
        receipt['clusterProof'] = dict(tier='T4', workerCount=2, artifactKind='archive',
            artifactSHA256=files['release/asset-1.bin'], bundleSHA256='b'*64,
            proofManifestSHA256='c'*64, verificationSHA256='d'*64,
            scenarios={f'S{i}': 'passed' for i in range(1, 16)})
    tag = 'v' + version
    release = dict(tag_name=tag, target_commitish=commit, draft=False, published_at='2026-11-23T00:00:00Z',
                   prerelease=prerelease,
                   assets=[dict(name=pathlib.PurePosixPath(path).name, digest='sha256:' + sha, state='uploaded')
                           for path, sha in files.items()])
    tag_ref = dict(ref='refs/tags/' + tag, object=dict(type='tag', sha='c'*40))
    tag_object = dict(sha='c'*40, tag=tag, object=dict(type='commit', sha=commit))
    return receipt, release, tag_ref, tag_object, commit, version, run


class NextReleaseLineFixtureTests(unittest.TestCase):
    """Exercise dispatch, artifact staging and publication metadata with a stable v0.0.3 identity."""

    REPO = pathlib.Path(__file__).resolve().parents[2]

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.directory.name)
        identity = self.root / 'Sources/HostwrightCore/HostwrightIdentity.swift'
        identity.parent.mkdir(parents=True)
        identity.write_text('public enum HostwrightIdentity {\n'
                            '    public static let version = "0.0.3"\n'
                            '    public static let releaseTarget = "v0.0.3"\n}\n')
        contracts = self.root / 'contracts/v0.0.3'
        contracts.mkdir(parents=True)
        (contracts / 'versions.json').write_text(json.dumps(dict(productVersion='0.0.3', releaseTarget='v0.0.3')))
        self.line = load_script('hostwright_release_line', 'release_line.py')
        sys.modules['hostwright_release_line'] = self.line
        self.patch = mock.patch.object(self.line, 'REPO_ROOT', self.root)
        self.patch.start()

    def tearDown(self):
        self.patch.stop()
        sys.modules.pop('hostwright_release_line', None)
        self.directory.cleanup()

    def dispatch_accepts(self, version):
        workflow = (self.REPO / '.github/workflows/trusted-release.yml').read_text()
        pattern = next(line.split('=~ ', 1)[1].split(' ]]', 1)[0] for line in workflow.splitlines()
                       if 'VALIDATION_VERSION" =~' in line)
        result = subprocess.run(['bash', '-c', f'[[ "$1" =~ {pattern} ]]', 'dispatch', version])
        return result.returncode == 0

    def test_dispatch_shape_accepts_the_next_line_before_checkout(self):
        for version in ('0.0.3', '0.0.3-dev.1', '0.0.3-rc.99', '0.0.2', '1.0.0'):
            self.assertTrue(self.dispatch_accepts(version), version)
        for version in ('0.0.3-rc.100', '0.0.3-dev.0', '00.0.3', '0.0.3+meta', '0.0.3-beta.1', ''):
            self.assertFalse(self.dispatch_accepts(version), version)

    def test_release_checkout_only_switches_to_the_protected_dispatch_history(self):
        workflow = (self.REPO / '.github/workflows/trusted-release.yml').read_text()
        refs = re.findall(r'^          ref: (.+)$', workflow, re.M)
        self.assertEqual(refs, ['${{ github.sha }}', '${{ github.sha }}'])
        steps = re.findall(
            r'^      - name: Select the reviewed release revision\n.*?^        run: \|\n((?:^          [^\n]*\n)+)',
            workflow, re.M | re.S,
        )
        self.assertEqual(len(steps), 2)

        source = self.root / 'checkout-test'
        source.mkdir()
        git_env = {**os.environ, 'GIT_CONFIG_GLOBAL': os.devnull, 'GIT_CONFIG_NOSYSTEM': '1'}

        def git(*args):
            return subprocess.check_output(
                ['git', '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', *args],
                cwd=source, env=git_env, stderr=subprocess.DEVNULL, text=True,
            ).strip()

        def commit(marker):
            (source / 'release-source').write_text(marker)
            git('add', 'release-source')
            git('commit', '-m', marker)
            return git('rev-parse', 'HEAD')

        git('init', '-b', 'main')
        reviewed = commit('reviewed ancestor')
        anchor = commit('protected dispatch')
        git('checkout', '--detach', reviewed)
        unreviewed = commit('not in main')

        for index, step in enumerate(steps):
            for candidate, actual_head, expected in (
                (reviewed, anchor, reviewed),
                (anchor, anchor, anchor),
                (unreviewed, anchor, None),
                (reviewed, unreviewed, None),
            ):
                with self.subTest(step=index, candidate=candidate, actual_head=actual_head):
                    git('checkout', '--detach', actual_head)
                    run = subprocess.run(
                        ['bash'], input=textwrap.dedent(step), cwd=source, capture_output=True, text=True,
                        env={**git_env, 'GITHUB_REPOSITORY': 'hostwright/hostwright', 'GITHUB_REF': 'refs/heads/main',
                             'GITHUB_SHA': anchor, 'REVIEWED_COMMIT': candidate},
                    )
                    self.assertEqual(run.returncode == 0, expected is not None, run.stderr)
                    self.assertEqual(git('rev-parse', 'HEAD'), expected or actual_head)

    def test_current_roadmap_and_index_follow_the_stable_next_release(self):
        for relative in (
            "scripts/release/release_line.py",
            "scripts/roadmap-governance.py",
            "scripts/render-roadmap-index.py",
            "docs/roadmap/v0.0.3/issues.json",
            "docs/roadmap/v0.0.3/WORKSTREAM_INDEX.md",
        ):
            target = self.root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(self.REPO / relative, target)

        def run(script, action):
            return subprocess.run(
                [sys.executable, str(self.root / "scripts" / script), action],
                cwd=self.root, capture_output=True, text=True,
            )

        governance = run("roadmap-governance.py", "validate")
        self.assertEqual(governance.returncode, 0, governance.stderr)
        self.assertIn("v0.0.3 issues", governance.stdout)
        self.assertEqual(run("roadmap-governance.py", "self-test").returncode, 0)
        self.assertEqual(run("render-roadmap-index.py", "check").returncode, 0)

        ledger = self.root / "docs/roadmap/v0.0.3/issues.json"
        work_plan = json.loads(ledger.read_text())
        work_plan["issues"].append(work_plan["issues"][0])
        ledger.write_text(json.dumps(work_plan))
        rejected = run("roadmap-governance.py", "validate")
        self.assertEqual(rejected.returncode, 1)
        self.assertIn("positive and unique", rejected.stderr)

    def test_release_authority_paths_follow_the_identity(self):
        self.assertEqual(self.line.target(), 'v0.0.3')
        self.assertEqual(self.line.contracts_dir(), self.root / 'contracts/v0.0.3')
        result = subprocess.run([sys.executable, str(self.REPO / 'scripts/release/release_line.py'),
                                 'contracts-dir', '--root', str(self.root)], capture_output=True, text=True, check=True)
        self.assertEqual(result.stdout.strip(), 'contracts/v0.0.3')

    def test_staging_source_and_provenance_accept_only_the_current_line(self):
        staging = load_script('next_stage', 'staged-release.py')
        provenance = load_script('next_provenance', 'assemble-runtime-provenance.py')
        for version in ('0.0.3', '0.0.3-dev.999', '0.0.3-rc.1'):
            self.assertEqual(staging.version(version), version)
            self.assertEqual(provenance.runtime_version(version), version)
            self.assertTrue(staging.source_stage.archive_name('a'*40, version).startswith('hostwright-' + version + '-'))
        for version in ('0.0.2', '0.0.2-rc.13', '0.0.4', '0.0.3-dev.1000'):
            with self.assertRaises(ValueError): staging.version(version)
            with self.assertRaises(ValueError): provenance.runtime_version(version)

    def test_exact_build_version_rejects_drift_before_signing(self):
        staging = load_script('next_stage', 'staged-release.py')
        self.assertEqual(staging.exact_build_version('0.0.3'), '0.0.3')
        self.assertEqual(staging.version('0.0.3-rc.1'), '0.0.3-rc.1')
        with self.assertRaisesRegex(ValueError, 'differs from HostwrightIdentity'):
            staging.exact_build_version('0.0.3-rc.1')
        contract = self.root / 'contracts/v0.0.3/versions.json'
        contract.write_text(json.dumps(dict(productVersion='0.0.3-rc.1', releaseTarget='v0.0.3')))
        with self.assertRaisesRegex(ValueError, 'differs from the checked-in product'):
            staging.exact_build_version('0.0.3')

    def test_source_attestations_use_step_scoped_read_credentials(self):
        workflow = (self.REPO / '.github/workflows/trusted-release.yml').read_text()
        job = workflow.split('  build-sign-notarize:', 1)[1].split('  attest:', 1)[0]
        settings, *steps = job.split('      - name: ')
        self.assertIn('      attestations: read\n', settings)
        self.assertNotRegex(settings, r'(?m)^ +(?:GH_TOKEN|GITHUB_TOKEN):')
        for command in ('corresponding-source.py prepare', 'stage-corresponding-source.py install'):
            with self.subTest(command=command):
                matches = [step for step in steps if 'scripts/release/' + command in step]
                self.assertEqual(len(matches), 1)
                env = matches[0].split('        run: |', 1)[0].split('        env:\n', 1)[1]
                self.assertIn('          GH_TOKEN: ${{ github.token }}', env.splitlines())
        for step in steps:
            if 'swift run' in step or 'scripts/test.sh' in step:
                self.assertNotRegex(step, r'(?m)^ +(?:GH_TOKEN|GITHUB_TOKEN):')

    def test_trusted_stage_checks_exact_version_in_both_jobs(self):
        workflow = (self.REPO / '.github/workflows/trusted-release.yml').read_text()
        steps = re.findall(
            r'^          version_check=\(version --version "\$(VALIDATION_VERSION|RELEASE_VERSION)"\)\n'
            r'((?:^          [^\n]*\n){4})', workflow, re.MULTILINE,
        )
        self.assertEqual([name for name, _ in steps], ['VALIDATION_VERSION', 'RELEASE_VERSION'])
        for _, block in steps:
            self.assertIn("if grep -Fq -- '--exact-build' scripts/release/staged-release.py; then", block)
            self.assertIn('version_check+=(--exact-build)', block)
            self.assertIn('staged-release.py "${version_check[@]}"', block)
        self.assertIn('hostwright --version)" = "$RELEASE_VERSION"', workflow)

    def test_stable_next_line_stages_the_complete_inventory(self):
        staging = load_script('next_stage', 'staged-release.py')
        bundle = self.root / 'bundle'; bundle.mkdir()
        release_bundle(bundle, '0.0.3')
        scan = runtime_scan_fixture(bundle)
        self.assertEqual(len(staging.inventory(bundle, 'a'*40, '0.0.3', '123', '1', runtime_scan=scan)['files']), 16)
        with self.assertRaises(ValueError): staging.inventory(bundle, 'a'*40, '0.0.2', '123', '1')

    def publish_flags(self, version):
        workflow = (self.REPO / '.github/workflows/promote-release.yml').read_text().splitlines()
        start = next(i for i, line in enumerate(workflow) if line.strip() == 'channel_flags=()')
        end = next(i for i in range(start, len(workflow)) if workflow[i].strip() == 'esac')
        script = '\n'.join(line.strip() for line in workflow[start:end + 1])
        script = 'set -euo pipefail\n' + script + '\nprintf "%s\\n" ${channel_flags[@]+"${channel_flags[@]}"}'
        result = subprocess.run(['bash', '-c', script], cwd=self.REPO, env=dict(os.environ, RELEASE_VERSION=version),
                                capture_output=True, text=True, check=True)
        return [flag for flag in result.stdout.splitlines() if flag]

    def test_publisher_step_passes_prerelease_only_for_dev_and_rc(self):
        self.assertEqual(self.publish_flags('0.0.3'), [])
        self.assertEqual(self.publish_flags('0.0.2'), [])
        self.assertEqual(self.publish_flags('0.0.3-rc.1'), ['--prerelease'])
        self.assertEqual(self.publish_flags('0.0.3-dev.4'), ['--prerelease'])

    def test_truth_check_passes_a_next_line_tree_with_a_new_schema(self):
        truth = load_script('next_truth_tree', 'check-current-truth.py', self.REPO / 'scripts')
        tracked = subprocess.check_output(['git', '-C', str(self.REPO), 'ls-files', '-z'], text=True).split('\0')
        immutable = json.loads((self.REPO / 'docs/release/IMMUTABLE_RELEASES.json').read_text())
        needed = {'Sources/HostwrightCore/HostwrightIdentity.swift', 'Sources/HostwrightCore/ContractVersions.swift',
                  'Sources/HostwrightCore/EvidenceModels.swift', 'schemas/hostwright-yaml.schema.json',
                  'schemas/hostwright-evidence.schema.json', 'docs/roadmap/v0.0.2/issues.json',
                  'docs/release/IMMUTABLE_RELEASES.json', *(record['path'] for record in immutable['files']),
                  *(path for path in tracked if path.startswith('examples/') and path.endswith('/hostwright.yaml'))}
        files = {path: (self.REPO / path).read_bytes() for path in needed}
        files['Sources/HostwrightCore/HostwrightIdentity.swift'] = (self.root / 'Sources/HostwrightCore/HostwrightIdentity.swift').read_bytes()
        contracts = files['Sources/HostwrightCore/ContractVersions.swift'].decode()
        contracts = re.sub(r'stateSchema = \d+', 'stateSchema = 25', contracts, count=1)
        files['Sources/HostwrightCore/ContractVersions.swift'] = contracts.encode()
        golden = dict(truth.contract_versions(contracts), productVersion='0.0.3', releaseTarget='v0.0.3')
        files['contracts/v0.0.3/versions.json'] = json.dumps(golden).encode()
        with mock.patch.object(truth, 'PINNED_FILES', files), mock.patch.object(truth, 'PINNED_ENTRIES', {}), \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(truth.main(), 0)
            files['contracts/v0.0.3/versions.json'] = json.dumps(dict(golden, stateSchema=24)).encode()
            self.assertEqual(truth.main(), 1)

    def test_stable_next_line_publishes_without_the_prerelease_flag(self):
        staging = load_script('next_stage', 'staged-release.py')
        self.assertEqual(staging.channel('0.0.3'), 'stable')
        self.assertEqual(staging.channel('0.0.3-rc.2'), 'prerelease')
        self.assertEqual(staging.verify_published(*published_fixture('0.0.3', prerelease=False)), 16)
        with self.assertRaises(ValueError): staging.verify_published(*published_fixture('0.0.3', prerelease=True))
        self.assertEqual(staging.verify_published(*published_fixture('0.0.3-rc.1', prerelease=True)), 16)
        workflow = (self.REPO / '.github/workflows/promote-release.yml').read_text()
        self.assertIn('staged-release.py channel --version "$RELEASE_VERSION"', workflow)
        self.assertFalse('!= 0.0.2' in workflow)

    def test_historical_v002_publication_still_verifies_after_the_line_moves(self):
        staging = load_script('next_stage', 'staged-release.py')
        self.assertEqual(staging.verify_published(*published_fixture('0.0.2', prerelease=False)), 16)
        self.assertEqual(staging.verify_published(*published_fixture('0.0.2-rc.13', prerelease=True)), 16)
        with self.assertRaises(ValueError): staging.verify_published(*published_fixture('0.0.2', prerelease=True))

    def test_official_cask_accepts_the_stable_next_line(self):
        cask = load_script('next_cask', 'render-homebrew-cask.py')
        self.assertTrue(cask.official_channel('0.0.3', allow_prerelease=False))
        self.assertFalse(cask.official_channel('0.0.3-rc.1', allow_prerelease=False))
        self.assertTrue(cask.official_channel('0.0.3-rc.1', allow_prerelease=True))
        self.assertFalse(cask.official_channel('0.0.3-dev.1', allow_prerelease=True))

    def test_truth_check_reads_the_contract_golden_of_the_current_line(self):
        truth = load_script('next_truth', 'check-current-truth.py', self.REPO / 'scripts')
        identity = (self.root / 'Sources/HostwrightCore/HostwrightIdentity.swift').read_text()
        self.assertEqual(truth.release_contract(identity), ('0.0.3', 'v0.0.3', 'contracts/v0.0.3/versions.json'))
        self.assertIsNone(truth.release_contract(identity.replace('"v0.0.3"', '"v0.0.4"')))

    def test_release_workflows_read_contracts_through_the_authority(self):
        for name in ('trusted-release.yml', 'runtime-ingredients.yml'):
            workflow = (self.REPO / '.github/workflows' / name).read_text()
            self.assertFalse('contracts/v0.0.2' in workflow, name)
            self.assertIn('scripts/release/release_line.py contracts-dir', workflow, name)


if __name__ == '__main__': unittest.main()
