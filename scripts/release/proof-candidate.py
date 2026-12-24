#!/usr/bin/env python3
"""Before rental, match a verified T3 receipt to the authenticated stable stage."""
import argparse
import importlib.util
import pathlib
import re
import sys
import uuid

spec = importlib.util.spec_from_file_location('staged', pathlib.Path(__file__).with_name('staged-release.py'))
staged = importlib.util.module_from_spec(spec)
spec.loader.exec_module(staged)


def check(args):
    version = staged.RELEASE_LINE.target().removeprefix('v')
    staged.exact_build_version(version)
    if not re.fullmatch('[0-9a-f]{40}', args.commit) or args.commit == '0' * 40:
        raise ValueError('expected the approved source commit')
    pair = staged.load(args.pair, expected_sha256=args.pair_sha256)
    if (not isinstance(pair, dict) or pair.get('kind') != 'hostwright-cluster-rehearsal-pair'
            or type(pair.get('schemaVersion')) is not int or pair['schemaVersion'] != 1
            or pair.get('tier') != 'T3' or pair.get('status') != 'verified'):
        raise ValueError('expected a verified T3 rehearsal pair')
    release = pair.get('verifiedRelease')
    if (not isinstance(release, dict) or release.get('sourceCommit') != args.commit
            or release.get('packageVersion') != version or release.get('releaseTag') != 'v' + version
            or release.get('artifactKind') not in ('archive', 'package')):
        raise ValueError('rehearsals do not cover the stable release commit and version')
    runs = pair.get('runs')
    log = pair.get('runLog')
    attempts = log.get('attempts') if isinstance(log, dict) else None
    if (not isinstance(attempts, list) or len(attempts) != 2
            or any(type(n) is not int or n < 1 for n in attempts) or attempts[1] != attempts[0] + 1
            or not isinstance(runs, list) or len(runs) != 2 or not all(isinstance(r, dict) for r in runs)):
        raise ValueError('expected two consecutive rehearsals')
    bundles = [r.get('bundleSHA256') for r in runs]
    if (any(not isinstance(d, str) or not re.fullmatch('[0-9a-f]{64}', d) or d == '0' * 64 for d in bundles)
            or bundles[0] == bundles[1]):
        raise ValueError('expected distinct rehearsal bundles')
    expected = {f'S{i}': 'passed' for i in range(1, 15)}
    expected['S15'] = 'unproved-two-node-topology'
    if (pair.get('scenarios') != expected
            or any(not isinstance(r.get('workerNodeUUIDs'), list) or len(r['workerNodeUUIDs']) != 1 for r in runs)):
        raise ValueError('expected successful two-node rehearsal outcomes')
    nodes = [node for run in runs for node in (run.get('controlNodeUUID'), run['workerNodeUUIDs'][0])]
    if (any(not isinstance(node, str) or str(uuid.UUID(node)) != node or not uuid.UUID(node).int
            for node in nodes) or len(set(nodes)) != 4):
        raise ValueError('expected fresh, distinct T3 identities in both installations')
    actual, pin = staged.verified_inventory(args.stage, args.commit, version, args.run, args.attempt)
    if pin != args.inventory_sha256:
        raise ValueError('stage inventory differs from authenticated digest')
    manifest = staged.load(args.stage / 'release/release-manifest.json',
                           expected_sha256=actual['files']['release/release-manifest.json'])
    artifact = manifest[release['artifactKind']]
    if (pair.get('artifactSHA256') != artifact['sha256']
            or release.get('daemonSHA256') != actual['recordingRuntimeScan']['daemonSHA256']
            or staged.digest(args.artifact) != artifact['sha256']):
        raise ValueError('rehearsal, staged artifact and transfer input must match')
    return artifact['sha256']


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('stage', 'pair', 'artifact'):
        parser.add_argument('--' + name, required=True, type=pathlib.Path)
    for name in ('commit', 'run', 'attempt', 'inventory-sha256', 'pair-sha256'):
        parser.add_argument('--' + name, required=True)
    try:
        print(check(parser.parse_args()))
    except (OSError, ValueError, KeyError, TypeError) as error:
        sys.exit(f'Proof candidate refused: {error}')
