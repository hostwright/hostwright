#!/usr/bin/env python3
"""Exact staged inventory and aggregate receipt boundary (authentication is external)."""
import argparse
import importlib.util
import sys
import hashlib
import json
import pathlib
import re

def shared_module(name, filename):
    module = sys.modules.get(name)
    if module is None:
        spec = importlib.util.spec_from_file_location(name, pathlib.Path(__file__).with_name(filename))
        module = importlib.util.module_from_spec(spec)
        sys.modules[name] = module
        spec.loader.exec_module(module)
    return module

RELEASE_LINE = shared_module('hostwright_release_line', 'release_line.py')
source_spec=importlib.util.spec_from_file_location('hostwright_source_stage',pathlib.Path(__file__).with_name('stage-corresponding-source.py'))
source_stage=sys.modules.get('hostwright_source_stage')
if source_stage is None:
    source_stage=importlib.util.module_from_spec(source_spec)
    sys.modules['hostwright_source_stage']=source_stage
    source_spec.loader.exec_module(source_stage)

QUALIFICATION_POLICY = 'hostwright.v0.0.2.focused.v1'
REQUIRED_GATES = {'source', 'artifact-integrity', 'installation', 'working-product', 'documentation'}

def digest(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f'unsafe input: {path}')
    result = hashlib.sha256()
    with path.open('rb') as handle:
        for chunk in iter(lambda: handle.read(1048576), b''):
            result.update(chunk)
    return result.hexdigest()

def contained_digest(root, relative):
    relative = pathlib.PurePosixPath(relative)
    if relative.is_absolute() or not relative.parts or '..' in relative.parts:
        raise ValueError('attachment must remain inside evidence directory')
    path = root
    if root.is_symlink() or not root.is_dir():
        raise ValueError('unsafe evidence directory')
    for part in relative.parts:
        path = path / part
        if path.is_symlink():
            raise ValueError('symlink in evidence attachment path')
    if not path.resolve().is_relative_to(root.resolve()):
        raise ValueError('attachment escapes evidence directory')
    return digest(path)

def load(path, expected_sha256=None):
    def pairs(items):
        result = {}
        for key, value in items:
            if key in result:
                raise ValueError(f'duplicate JSON key: {key}')
            result[key] = value
        return result
    digest(path)
    data = path.read_bytes()
    if expected_sha256 is not None and hashlib.sha256(data).hexdigest() != expected_sha256:
        raise ValueError('JSON changed between binding and parsing')
    def invalid_constant(value):
        raise ValueError('non-finite JSON value: ' + value)
    return json.loads(data.decode('utf-8'), object_pairs_hook=pairs, parse_constant=invalid_constant)

def version(value):
    return RELEASE_LINE.require_current(value)

def exact_build_version(value):
    version(value)
    declared = re.findall(r'^[ \t]*public static let version = "([^"]+)"[ \t]*$',
                          RELEASE_LINE.identity_text(), re.MULTILINE)
    if declared != [value]:
        raise ValueError("requested release version differs from HostwrightIdentity.version")
    contract = load(RELEASE_LINE.contracts_dir() / "versions.json")
    if not isinstance(contract, dict) or contract.get("productVersion") != value:
        raise ValueError("requested release version differs from the checked-in product version")
    return value

def channel(value):
    return 'stable' if RELEASE_LINE.is_stable(value) else 'prerelease'

def require_recording_runtime_scan(report, manifest, archive_digest):
    payload_files = manifest.get('payloadFiles')
    daemon_digests = [
        record.get('sha256') for record in payload_files
        if isinstance(record, dict) and record.get('path') == 'bin/hostwrightd'
    ] if isinstance(payload_files, list) else []
    if (not isinstance(report, dict) or set(report) != {
            'schemaVersion', 'kind', 'artifactID', 'archiveSHA256', 'daemonSHA256', 'machOFiles', 'status', 'findings'}
            or type(report['schemaVersion']) is not int or report['schemaVersion'] != 1
            or report['kind'] != 'hostwright-test-runtime-artifact-scan'
            or not isinstance(report['artifactID'], str) or not report['artifactID']
            or report['artifactID'] != manifest.get('artifactID')
            or report['archiveSHA256'] != archive_digest
            or not isinstance(report['daemonSHA256'], str)
            or re.fullmatch(r'[0-9a-f]{64}', report['daemonSHA256']) is None
            or daemon_digests != [report['daemonSHA256']]
            or type(report['machOFiles']) is not int or report['machOFiles'] < 1
            or report['status'] != 'passed' or report['findings'] != []):
        raise ValueError('recording runtime scan must pass for the exact staged archive')

def inventory(root, commit, release_version, run, attempt, runtime_scan=None):
    if not re.fullmatch('[a-f0-9]{40}', commit) or commit == '0' * 40:
        raise ValueError('invalid source commit')
    version(release_version)
    line, _ = RELEASE_LINE.shape(release_version)
    if runtime_scan is None and tuple(map(int, line.split('.'))) >= (0, 0, 3):
        raise ValueError('staged release requires a recording runtime scan receipt')
    if not re.fullmatch('[1-9][0-9]*', run) or not re.fullmatch('[1-9][0-9]*', attempt):
        raise ValueError('invalid build run identity')
    manifest = load(root / 'release/release-manifest.json')
    if (manifest['sourceCommit'], manifest['packageVersion'], manifest['releaseTag']) != (commit, release_version, 'v' + release_version):
        raise ValueError('staged manifest source/version/tag mismatch')
    files = {}
    for path in sorted(root.rglob('*')):
        if path.is_symlink():
            raise ValueError('symlink in staged inventory')
        if path.is_dir() and str(path.relative_to(root)) not in {'release', 'Formula', 'source'}:
            raise ValueError('unexpected directory in staged inventory')
        if path.is_file() and path != root / 'stage-inventory.json':
            files[str(path.relative_to(root))] = digest(path)
        elif not path.is_dir() and not path.is_file():
            raise ValueError('special file in staged inventory')
    expected = {'release/' + name for name in (
        'release-manifest.json', 'release-manifest.json.cms', 'SHA256SUMS', 'SHA256SUMS.cms',
        'provenance.intoto.json', 'provenance.intoto.json.cms', 'release-evidence.json',
        'release-evidence.json.cms',
    )} | {'release/' + manifest[key]['fileName'] for key in ('archive', 'package', 'archiveSBOM', 'packageSBOM')} | {'Formula/hostwright.rb'}
    source=source_stage.descriptor(root,commit,release_version)
    expected|={'source/'+source[key]['fileName'] for key in ('archive','manifest','checksums')}
    if set(files) != expected:
        raise ValueError('unexpected staged asset inventory')
    for key in ('archive', 'package', 'archiveSBOM', 'packageSBOM'):
        item = manifest[key]
        if files['release/' + item['fileName']] != item['sha256']:
            raise ValueError('manifest asset digest mismatch')
    result = dict(kind='hostwright.stage-inventory.v2', sourceCommit=commit, version=release_version,
                  buildRunID=run, buildRunAttempt=attempt, files=files, correspondingSource=source)
    if runtime_scan is not None:
        require_recording_runtime_scan(runtime_scan, manifest, files['release/' + manifest['archive']['fileName']])
        result['recordingRuntimeScan'] = runtime_scan
    return result

def verified_inventory(root, commit, release_version, run, attempt):
    path = root / 'stage-inventory.json'
    checksum = digest(path)
    recorded = load(path, expected_sha256=checksum)
    if not isinstance(recorded, dict):
        raise ValueError('expected a staged inventory object')
    actual = inventory(root, commit, release_version, run, attempt, runtime_scan=recorded.get('recordingRuntimeScan'))
    if recorded != actual:
        raise ValueError('retained staged bytes differ from immutable inventory')
    return actual, checksum

def requires_cluster(release_version):
    line, _ = RELEASE_LINE.shape(release_version)
    return tuple(map(int, line.split('.'))) >= (0, 0, 3)


def validate_cluster_summary(summary, files, manifest=None):
    if (not isinstance(summary, dict) or set(summary) != {
            'tier', 'workerCount', 'scenarios', 'artifactKind', 'artifactSHA256',
            'bundleSHA256', 'verificationSHA256', 'proofManifestSHA256'}
            or summary['tier'] != 'T4' or type(summary['workerCount']) is not int
            or summary['workerCount'] not in (1, 2) or summary['artifactKind'] not in ('archive', 'package')):
        raise ValueError('live cluster topology required')
    for field in ('artifactSHA256', 'bundleSHA256', 'verificationSHA256', 'proofManifestSHA256'):
        value = summary[field]
        if not isinstance(value, str) or not re.fullmatch('[0-9a-f]{64}', value) or value == '0' * 64:
            raise ValueError('invalid cluster digest: ' + field)
    expected = {f'S{number}': 'passed' for number in range(1, 16)}
    if summary['workerCount'] == 1:
        expected['S15'] = 'unproved-two-node-topology'
    if summary['scenarios'] != expected:
        raise ValueError('cluster outcomes differ from required live topology')
    if manifest is not None:
        artifact = manifest[summary['artifactKind']]
        if (artifact['sha256'] != summary['artifactSHA256']
                or files.get('release/' + artifact['fileName']) != summary['artifactSHA256']):
            raise ValueError('cluster evidence differs from staged artifact')
    elif not any(path.startswith('release/') and sha == summary['artifactSHA256'] for path, sha in files.items()):
        raise ValueError('cluster artifact absent from accepted release')


def verify_published(receipt, release, tag_ref, tag_object, commit, release_version, qualification_run):
    RELEASE_LINE.shape(release_version)
    tag = 'v' + release_version
    if not re.fullmatch('[a-f0-9]{40}', commit) or commit == '0' * 40:
        raise ValueError('invalid source commit')
    if not re.fullmatch('[1-9][0-9]*', qualification_run):
        raise ValueError('invalid qualification run ID')
    binding = dict(kind='hostwright.promotion-receipt.v3', qualificationPolicy=QUALIFICATION_POLICY,
                   acceptanceRunID=qualification_run, sourceCommit=commit, version=release_version)
    if any(receipt.get(key) != value for key, value in binding.items()):
        raise ValueError('accepted inventory does not match the selected release')

    if requires_cluster(release_version):
        validate_cluster_summary(receipt.get('clusterProof'), receipt['files'])
    ref = tag_ref['object']
    target = tag_object['object']
    if (tag_ref['ref'] != 'refs/tags/' + tag or ref['type'] != 'tag'
            or ref['sha'] != tag_object['sha'] or tag_object['tag'] != tag
            or target['type'] != 'commit' or target['sha'] != commit):
        raise ValueError('annotated version tag does not resolve to the accepted source')
    if (release['tag_name'] != tag or release['target_commitish'] != commit
            or release['draft'] is not False or not release['published_at']
            or release['prerelease'] is not (channel(release_version) == 'prerelease')):
        raise ValueError('public release identity or channel differs')

    expected = {}
    for relative, sha256 in receipt['files'].items():
        if (not re.fullmatch(r'(?:release|Formula|source)/[A-Za-z0-9_.-]+', relative)
                or not re.fullmatch('[a-f0-9]{64}', sha256)):
            raise ValueError('invalid file in accepted inventory')
        name = pathlib.PurePosixPath(relative).name
        if name in expected:
            raise ValueError(f'duplicate public asset name in accepted inventory: {name}')
        expected[name] = 'sha256:' + sha256
    assets = release['assets']
    actual = {asset['name']: asset['digest'] for asset in assets if asset['state'] == 'uploaded'}
    if len(expected) != 16 or len(assets) != len(actual) or actual != expected:
        raise ValueError('public asset list or digests differ from the accepted inventory')
    return len(actual)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('mode', choices=['version', 'channel', 'stage', 'verify', 'receipt', 'published'])
    parser.add_argument('--root', type=pathlib.Path)
    parser.add_argument('--commit')
    parser.add_argument('--version', required=True)
    parser.add_argument('--run')
    parser.add_argument('--attempt')
    parser.add_argument('--receipt', type=pathlib.Path)
    parser.add_argument('--runtime-scan', type=pathlib.Path)
    parser.add_argument('--qualification-run')
    parser.add_argument('--release', type=pathlib.Path)
    parser.add_argument('--tag-ref', type=pathlib.Path)
    parser.add_argument('--tag-object', type=pathlib.Path)
    version_checks = parser.add_mutually_exclusive_group()
    version_checks.add_argument('--any-line', action='store_true', help='check only the version shape, for published history')
    version_checks.add_argument('--exact-build', action='store_true', help='check the checked-in binary and contract version')
    args = parser.parse_args()
    if (args.any_line or args.exact_build) and args.mode != "version":
        parser.error("--any-line and --exact-build apply only to the version check")
    if args.runtime_scan is not None and args.mode != 'stage':
        parser.error('--runtime-scan applies only when staging a build')
    if args.mode == 'channel':
        print(channel(args.version))
        return
    if args.mode == 'version':
        if args.exact_build:
            exact_build_version(args.version)
        elif args.any_line:
            RELEASE_LINE.shape(args.version)
        else:
            version(args.version)
        return
    if args.mode == 'published':
        RELEASE_LINE.shape(args.version)
    else:
        version(args.version)
    if args.mode == 'published':
        if not all((args.commit, args.qualification_run, args.receipt, args.release, args.tag_ref, args.tag_object)):
            parser.error('published verification requires source, qualification run, receipt, release, and both tag objects')
        count = verify_published(load(args.receipt), load(args.release), load(args.tag_ref), load(args.tag_object),
                                 args.commit, args.version, args.qualification_run)
        print(f'v{args.version} is published with {count} asset digests matching acceptance run {args.qualification_run}.')
        return
    inventory_path = args.root / 'stage-inventory.json'
    if args.mode == 'stage':
        runtime_scan = None
        if args.runtime_scan is not None:
            runtime_scan = load(args.runtime_scan)
            if not isinstance(runtime_scan, dict):
                raise ValueError('expected a recording runtime scan object')
        actual = inventory(args.root, args.commit, args.version, args.run, args.attempt, runtime_scan=runtime_scan)
        with inventory_path.open('x') as handle:
            json.dump(actual, handle, sort_keys=True, separators=(',', ':'))
            handle.write('\n')
        return
    actual, inventory_sha256 = verified_inventory(args.root, args.commit, args.version, args.run, args.attempt)
    if args.mode == 'receipt':
        receipt = load(args.receipt)
        expected = dict(kind='hostwright.promotion-receipt.v3', qualificationPolicy=QUALIFICATION_POLICY, sourceCommit=args.commit,
                        version=args.version, buildRunID=args.run, buildRunAttempt=args.attempt,
                        inventorySHA256=inventory_sha256, files=actual['files'], correspondingSource=actual['correspondingSource'])
        if any(receipt.get(key) != value for key, value in expected.items()):
            raise ValueError('aggregate receipt binding mismatch')
        if requires_cluster(args.version):
            manifest = load(args.root / 'release/release-manifest.json', actual['files']['release/release-manifest.json'])
            validate_cluster_summary(receipt.get('clusterProof'), actual['files'], manifest)
        gates = receipt.get('gates', {})
        if set(gates) != REQUIRED_GATES:
            raise ValueError('aggregate receipt has missing or unexpected gates')
        for key, gate in gates.items():
            if (gate.get('status') != 'passed' or gate.get('sourceCommit') != args.commit
                    or gate.get('version') != args.version
                    or not re.fullmatch('[a-f0-9]{64}', gate.get('receiptSHA256', ''))):
                raise ValueError(f'invalid gate binding: {key}')

if __name__ == '__main__':
    main()
