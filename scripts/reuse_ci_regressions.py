#!/usr/bin/env python3
"""Validate retained regression results from a protected, exact-source CI attempt."""

import argparse
import hashlib
import io
import json
from pathlib import Path
import re
import subprocess
import xml.etree.ElementTree as ET
import zipfile


REPO = 'hostwright/hostwright'
WORKFLOW = '.github/workflows/ci.yml'
SUCCESS = {'status': 'completed', 'conclusion': 'success'}
CASES = re.compile(
    r"^Test Case '-\[([\w.]+) (\w+)\]' (passed|failed|skipped) \(", re.M
)
SUITE = re.compile(
    r"^Test Suite 'Selected tests' (passed|failed)[^\n]*\n[ \t]*"
    r"Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?(\d+) failures?",
    re.M,
)
SWIFT = re.compile(r'Test run with (\d+) tests? in \d+ suites? (passed|failed) after')
PARALLEL = re.compile(r'^\[(\d+)/(\d+)\] Testing ([\w.]+/\w+)$', re.M)
MAX_ARCHIVE_BYTES = 64 * 1024 * 1024
OPTIONAL_FAST_XCTEST = {
    'HostwrightClusterTests.ManagedEtcdArtifactTests/'
    'testOfficialDarwinArchiveCanBeVerifiedInstalledAndCleanedWhenExplicitlyProvided',
    'HostwrightSchedulerTests.Phase10SchedulerQualificationTests/'
    'testPhase10SchedulerQualificationPerformanceCell',
    'HostwrightRegistryTests.RegistryAuthenticationTests/'
    'testLiveDockerHubBearerScopeWhenExplicitlyEnabled',
    'HostwrightNetworkHelperTests.ServiceTunnelTahoeVMHarnessTests/'
    'testExistingTahoeVMEchoesAuthenticatedFrame',
    'HostwrightNetworkHelperTests.ServiceTunnelTahoeVMHarnessTests/'
    'testQualificationConfigurationUsesCanonicalHelperFrame',
}


# These cases need an isolated host, a parent test process, or two interfaces.
# Only reuse their explicit prerequisite skips alongside passing portable coverage.
CONDITIONAL_FAST_XCTEST = {
    'HostwrightCLITests.ClusterWorkerSecretStagingTests/testConfirmedWorkerSecretDeliveryInIsolatedKeychain': (
        'Run only in an isolated worker session with a disposable file Keychain.',
        'testConfirmedWorkerSecretDeliveryActivatesAndRevokesExactGeneration',
    ),
    'HostwrightDaemonTests.HostwrightDaemonControlServiceTests/testProtectedNodeAddTerminalChild': (
        'Launched by the native terminal delivery test.',
        'testNodeAddDeliversOnePrivateInvitationThroughAnAuthenticatedTerminal',
    ),
    'HostwrightNetworkHelperTests.NetworkHelperSocketHandoffTests/'
    'testHostAccessSamePortOnTwoProjectGatewaysTransfersBothAcceptedSockets': (
        'Two active non-loopback IPv4 addresses are required.',
        'testConnectedTCPIsTransferredAcrossPrivateUnixSocketWithIndependentOwnership',
    ),
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def positive(value):
    return type(value) is int and value > 0


def passed(row):
    return all(row.get(key) == value for key, value in SUCCESS.items())


def trusted_run(run, commit):
    return (positive(run.get('id')) and positive(run.get('run_attempt'))
            and run.get('path') == WORKFLOW and run.get('event') == 'push'
            and run.get('head_branch') == 'main' and run.get('head_sha') == commit
            and (run.get('repository') or {}).get('full_name') == REPO
            and (run.get('head_repository') or {}).get('full_name') == REPO)


def exact_job(jobs, run_id, attempt, commit):
    test_jobs = [job for job in jobs if job.get('name') == 'test']
    require(len(test_jobs) == 1, 'expected one test job in the CI attempt')
    job = test_jobs[0]
    require(positive(job.get('id')) and job.get('run_id') == run_id
            and job.get('run_attempt') == attempt and job.get('head_sha') == commit
            and passed(job), 'test job is not a successful execution from this attempt')
    for name in ('Pull-request regression gate', 'Retain pull-request logs and results'):
        steps = [step for step in job.get('steps', []) if step.get('name') == name]
        require(len(steps) == 1 and passed(steps[0]), f'{name} did not complete successfully')
    return job['id']


def xctest(text):
    outcomes = CASES.findall(text)
    cases = {f'{module}/{method}': outcome for module, method, outcome in outcomes}
    summaries = SUITE.findall(text)
    require(len(summaries) == 1, 'missing or ambiguous XCTest suite result')
    outcome, count, skipped, failures = summaries[0]
    require(outcome == 'passed' and int(count) == len(cases) == len(outcomes)
            and len(cases) > 0 and int(skipped or 0) == sum(x == 'skipped' for x in cases.values())
            and int(failures) == 0 and 'failed' not in cases.values(),
            'XCTest suite outcomes are incomplete or failed')
    return cases


def xml_cases(contents):
    xml = ET.fromstring(contents)
    require(xml.tag == 'testsuites' and len(xml) == 1 and xml[0].tag == 'testsuite',
            'unexpected CI results XML structure')
    suite = xml[0]
    cases = suite.findall('testcase')
    names = {f"{case.get('classname', '')}/{case.get('name', '')}" for case in cases}
    require(cases and len(names) == len(cases) == len(suite) == int(suite.get('tests', '-1'))
            and all(case.get('classname') and case.get('name') and not len(case) for case in cases)
            and all(int(suite.get(key, '0')) == 0 for key in ('errors', 'failures', 'skipped')),
            'incomplete, duplicate or unsuccessful CI results XML')
    return names


def sentinel_identities():
    # The reviewed test runner defines the sentinel selector for this source.
    script = Path(__file__).with_name('test.sh').read_text(encoding='utf-8')
    selectors = re.findall(
        r"^readonly durable_lifecycle_sentinel_filter='DistributionDurableLifecycleTests/"
        r"\(([A-Za-z0-9_]+(?:\|[A-Za-z0-9_]+)*)\)\$'$", script, re.M,
    )
    require(len(selectors) == 1, 'expected an explicit durable-lifecycle sentinel selector')
    methods = selectors[0].split('|')
    require(len(methods) == len(set(methods)), 'duplicate durable-lifecycle sentinel selector')
    return {f'HostwrightDistributionTests.DistributionDurableLifecycleTests/{method}' for method in methods}


def completed_suites(contents):
    names = ('pr.log', 'pr-fast-swift-testing.xml', 'pr-parallel-xctest.xml')
    with zipfile.ZipFile(io.BytesIO(contents)) as archive:
        for name in names:
            matches = [info for info in archive.infolist() if info.filename == name]
            require(len(matches) == 1 and 0 < matches[0].file_size <= MAX_ARCHIVE_BYTES,
                    f'missing, duplicate or oversized {name}')
        text = archive.read('pr.log').decode('utf-8')
        swift = xml_cases(archive.read('pr-fast-swift-testing.xml'))
        parallel = xml_cases(archive.read('pr-parallel-xctest.xml'))
    progress = list(PARALLEL.finditer(text))
    require(len(progress) == len(parallel) and {match[3] for match in progress} == parallel
            and all(int(match[1]) == index and int(match[2]) == len(parallel)
                    for index, match in enumerate(progress, 1)),
            'parallel XCTest log and XML disagree')
    fast_text = text[:progress[0].start()]
    fast = xctest(fast_text)
    skipped = {case for case, outcome in fast.items() if outcome == 'skipped'}
    for case in sorted(skipped - OPTIONAL_FAST_XCTEST):
        require(case in CONDITIONAL_FAST_XCTEST, f'unexpected fast XCTest skip: {case}')
        reason, companion = CONDITIONAL_FAST_XCTEST[case]
        suite, method = case.split('/')
        prefix = f': -[{suite} {method}] : Test skipped - '
        diagnostics = [line.split(prefix, 1)[1] for line in fast_text.splitlines() if prefix in line]
        require(diagnostics == [reason], f'unverified fast XCTest skip reason: {case}')
        require(fast.get(f'{suite}/{companion}') == 'passed',
                f'missing passing companion for skipped XCTest: {case}')
    require(SWIFT.findall(fast_text) == [(str(len(swift)), 'passed')],
            'fast Swift Testing log and XML disagree')
    sentinels = xctest(text[progress[-1].end():])
    require(set(sentinels) == sentinel_identities() and all(x == 'passed' for x in sentinels.values()),
            'the selected durable-lifecycle sentinel identities did not all pass')
    identities = set(fast) | swift | parallel | set(sentinels)
    require(len(identities) == len(fast) + len(swift) + len(parallel) + len(sentinels),
            'duplicate case identities across CI lanes')
    return {'fastXCTest': len(fast), 'fastXCTestSkipped': len(skipped),
            'fastSwiftTesting': len(swift), 'parallelXCTest': len(parallel),
            'durableLifecycleSentinels': len(sentinels)}


def github(path):
    return subprocess.check_output(['gh', 'api', f'repos/{REPO}/actions/{path}'], timeout=90)


def rows(path, key):
    response = json.loads(github(path))
    values = response[key]
    require(isinstance(values, list) and len(values) == response.get('total_count'),
            f'GitHub {key} listing is incomplete')
    return values


def find_evidence(commit):
    runs = rows(f'workflows/ci.yml/runs?branch=main&event=push&head_sha={commit}&per_page=100',
                'workflow_runs')
    for run in sorted(runs, key=lambda row: row.get('run_attempt', 0), reverse=True):
        if not trusted_run(run, commit):
            continue
        run_id = run['id']
        repository_id = run['repository'].get('id')
        if not positive(repository_id) or run['head_repository'].get('id') != repository_id:
            continue
        artifacts = rows(f'runs/{run_id}/artifacts?per_page=100', 'artifacts')
        artifact_pattern = re.compile(rf'ci-test-results-{run_id}-([1-9][0-9]*)')
        available = {}
        for artifact in artifacts:
            match = artifact_pattern.fullmatch(artifact.get('name', ''))
            if match and int(match[1]) <= run['run_attempt']:
                available.setdefault(int(match[1]), []).append(artifact)
        for attempt in sorted(available, reverse=True):
            try:
                require(len(available[attempt]) == 1, 'ambiguous CI result artifact')
                artifact = available[attempt][0]
                binding = artifact.get('workflow_run') or {}
                size = artifact.get('size_in_bytes')
                digest = artifact.get('digest') or ''
                require(artifact.get('expired') is False and positive(artifact.get('id'))
                        and positive(size) and size <= MAX_ARCHIVE_BYTES
                        and re.fullmatch(r'sha256:[0-9a-f]{64}', digest)
                        and binding.get('id') == run_id and binding.get('head_sha') == commit
                        and binding.get('head_branch') == 'main'
                        and binding.get('repository_id') == binding.get('head_repository_id') == repository_id,
                        'CI result artifact does not bind the protected source and workflow run')
                attempt_api = f'runs/{run_id}/attempts/{attempt}'
                receipt = json.loads(github(attempt_api))
                require(trusted_run(receipt, commit) and passed(receipt)
                        and receipt['id'] == run_id and receipt['run_attempt'] == attempt
                        and receipt['repository'].get('id') == repository_id
                        and receipt['head_repository'].get('id') == repository_id,
                        'CI attempt does not bind a successful protected source run')
                jobs = rows(f'{attempt_api}/jobs?per_page=100', 'jobs')
                job_id = exact_job(jobs, run_id, attempt, commit)
                archive = github(f"artifacts/{artifact['id']}/zip")
                require(len(archive) == size and f'sha256:{hashlib.sha256(archive).hexdigest()}' == digest,
                        'CI results archive size or digest differs from GitHub metadata')
                counts = completed_suites(archive)
                return {
                    'mode': 'reuse', 'sourceCommit': commit, 'runId': run_id, 'runAttempt': attempt,
                    'jobId': job_id, 'artifactId': artifact['id'], 'artifactDigest': digest,
                    'suiteResults': counts,
                }, archive
            except (ValueError, KeyError, TypeError, subprocess.SubprocessError,
                    zipfile.BadZipFile, ET.ParseError) as error:
                print(f'CI evidence refused for run {run_id} attempt {attempt}: {error}')
    raise ValueError('no intact protected CI attempt contains the complete regression result')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--commit', required=True)
    parser.add_argument('--evidence-dir', type=Path, required=True)
    args = parser.parse_args()
    require(re.fullmatch(r'[a-f0-9]{40}', args.commit), 'exact release SHA required')
    args.evidence_dir.mkdir(mode=0o700)
    try:
        receipt, archive = find_evidence(args.commit)
    except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError) as error:
        receipt = {'mode': 'local-pr', 'sourceCommit': args.commit, 'reason': str(error)}
    else:
        (args.evidence_dir / 'protected-ci-results.zip').write_bytes(archive)
    payload = json.dumps(receipt, sort_keys=True) + '\n'
    (args.evidence_dir / 'regression-source.json').write_text(payload, encoding='utf-8')
    print(payload, end='')


if __name__ == '__main__':
    main()
