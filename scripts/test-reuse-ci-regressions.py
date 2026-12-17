#!/usr/bin/env python3
"""Exercise the trusted release regression evidence boundary."""
import io
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import textwrap
import unittest
import zipfile

from reuse_ci_regressions import (
    CONDITIONAL_FAST_XCTEST, REPO, WORKFLOW, completed_suites, exact_job, sentinel_identities, trusted_run,
)


COMMIT = '1' * 40
RUN = {
    'id': 42, 'run_attempt': 2, 'head_sha': COMMIT, 'head_branch': 'main',
    'path': WORKFLOW, 'event': 'push', 'repository': {'full_name': REPO},
    'head_repository': {'full_name': REPO},
}
OK = {'status': 'completed', 'conclusion': 'success'}

FAST = """Test Case '-[FastTests testGood]' passed (0.001 seconds).
Test Suite 'Selected tests' passed at 2026-11-27 06:00:00.000.
    Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds
✔ Test run with 1 test in 1 suite passed after 0.001 seconds.
"""
PARALLEL = '[1/1] Testing ParallelTests/testGood\n'
SENTINEL_IDS = sorted(sentinel_identities())
SENTINELS = ''.join(
    f"Test Case '-[{identity.replace('/', ' ')}]' passed (0.001 seconds).\n"
    for identity in SENTINEL_IDS
) + f"""Test Suite 'Selected tests' passed at 2026-11-27 06:00:00.000.
    Executed {len(SENTINEL_IDS)} tests, with 0 failures (0 unexpected) in 0.006 seconds
"""


def xml(classname, name):
    return (
        '<testsuites><testsuite tests="1" errors="0" failures="0">'
        f'<testcase classname="{classname}" name="{name}"/>'
        '</testsuite></testsuites>'
    )


def archive(log=FAST + PARALLEL + SENTINELS, parallel=xml('ParallelTests', 'testGood')):
    result = io.BytesIO()
    with zipfile.ZipFile(result, 'w') as output:
        output.writestr('pr.log', log)
        output.writestr('pr-fast-swift-testing.xml', xml('SwiftTests', 'good()'))
        if parallel is not None:
            output.writestr('pr-parallel-xctest.xml', parallel)
    return result.getvalue()


class EvidenceTests(unittest.TestCase):
    def test_run_requires_protected_exact_source(self):
        self.assertTrue(trusted_run(RUN, COMMIT))
        for key, wrong in {
            'event': 'pull_request', 'path': '.github/workflows/qualification.yml',
            'head_branch': 'release', 'head_sha': '2' * 40,
            'head_repository': {'full_name': 'fork/hostwright'},
        }.items():
            with self.subTest(key=key):
                self.assertFalse(trusted_run({**RUN, key: wrong}, COMMIT))

    def test_test_job_must_complete_the_gate_and_retain_its_attempt(self):
        gate = {'name': 'Pull-request regression gate', **OK}
        upload = {'name': 'Retain pull-request logs and results', **OK}
        job = {
            'name': 'test', 'id': 101, 'run_id': 42, 'run_attempt': 2,
            'head_sha': COMMIT, 'steps': [gate, upload], **OK,
        }
        self.assertEqual(exact_job([job], 42, 2, COMMIT), 101)
        for jobs in ([{**job, 'run_attempt': 1}],
                     [{**job, 'steps': [{**gate, 'conclusion': 'skipped'}, upload]}],
                     [{**job, 'steps': [gate]}], [job, job]):
            with self.subTest(jobs=jobs), self.assertRaises(ValueError):
                exact_job(jobs, 42, 2, COMMIT)

    def test_workflow_runs_the_pr_gate_once_only_for_missing_evidence(self):
        workflow = Path(__file__).parents[1] / '.github/workflows/trusted-release.yml'
        source = workflow.read_text()
        start = source.index('          case "$REGRESSION_MODE" in')
        end = source.index('          esac\n', start) + len('          esac\n')
        gate = 'set -euo pipefail\n' + textwrap.dedent(source[start:end])
        uncovered = ['test.sh qualification all', 'test.sh qualification homebrew', 'check-docs.sh']
        cases = {
            'reuse': uncovered,
            'local-pr': ['test.sh pr', *uncovered],
            'historical-full': ['test.sh full'],
        }
        with TemporaryDirectory(prefix='hostwright-reuse-workflow-') as temporary:
            root = Path(temporary)
            scripts = root / 'scripts'
            scripts.mkdir()
            for command in ('test.sh', 'check-docs.sh'):
                recorder = scripts / command
                recorder.write_text(
                    '#!/bin/sh\nprintf "%s\\n" "${0##*/} $*" >> "$HOSTWRIGHT_TEST_CALLS"\n'
                )
                recorder.chmod(0o700)
            for mode, expected in cases.items():
                with self.subTest(mode=mode):
                    evidence = root / mode
                    evidence.mkdir()
                    calls = evidence / 'calls'
                    subprocess.run(
                        ['/bin/bash'], input=gate, text=True, check=True, cwd=root,
                        env={**os.environ, 'REGRESSION_MODE': mode,
                             'REGRESSION_EVIDENCE': str(evidence), 'HOSTWRIGHT_TEST_CALLS': str(calls)},
                    )
                    self.assertEqual([line.rstrip() for line in calls.read_text().splitlines()], expected)

    def test_complete_partition(self):
        self.assertEqual(completed_suites(archive()), {
            'fastXCTest': 1, 'fastXCTestSkipped': 0, 'fastSwiftTesting': 1,
            'parallelXCTest': 1, 'durableLifecycleSentinels': len(SENTINEL_IDS),
        })

    def test_partial_failed_or_mismatched_results_are_refused(self):
        fixtures = (
            archive(parallel=None),
            archive(parallel=xml('DifferentTests', 'testGood')),
            archive(parallel=xml('ParallelTests', 'testGood').replace('failures="0"', 'failures="1"')),
            archive(log=FAST + PARALLEL),
            archive(log=FAST + PARALLEL + SENTINELS.replace('passed (0.001', 'failed (0.001', 1)),
            archive(log=FAST.replace('1 test in 1 suite', '2 tests in 1 suite') + PARALLEL + SENTINELS),
        )
        for index, evidence in enumerate(fixtures):
            with self.subTest(index=index), self.assertRaises(ValueError):
                completed_suites(evidence)

    def test_unexpected_fast_xctest_skip_is_not_reused(self):
        skipped = FAST.replace('testGood]\' passed', 'testGood]\' skipped').replace(
            'with 0 failures', 'with 1 test skipped and 0 failures')
        with self.assertRaisesRegex(ValueError, 'unexpected fast XCTest skip'):
            completed_suites(archive(log=skipped + PARALLEL + SENTINELS))

    def test_conditional_skips_need_one_exact_diagnostic_and_passing_companion(self):
        self.assertEqual(len(CONDITIONAL_FAST_XCTEST), 3)
        for case, (reason, companion) in CONDITIONAL_FAST_XCTEST.items():
            suite, method = case.split('/')
            diagnostic = f"Tests.swift:25: -[{suite} {method}] : Test skipped - {reason}\n"
            skipped = f"Test Case '-[{suite} {method}]' skipped (0.001 seconds).\n"
            fast = FAST.replace('FastTests testGood', f'{suite} {companion}').replace(
                'Executed 1 test, with 0 failures', 'Executed 2 tests, with 1 test skipped and 0 failures')
            log = diagnostic + skipped + fast + PARALLEL + SENTINELS
            with self.subTest(case=case):
                self.assertEqual(completed_suites(archive(log=log))['fastXCTestSkipped'], 1)
                for invalid in (
                    log.replace(diagnostic, ''), diagnostic + log,
                    log.replace(reason, 'Unexpected runtime failure.'),
                    log.replace(f'{suite} {method}] :', f'{suite} testOther] :'),
                    log.replace(companion, 'testOther'),
                ):
                    with self.assertRaisesRegex(ValueError, 'skip reason|passing companion'):
                        completed_suites(archive(log=invalid))

    def test_passing_sibling_cannot_replace_a_selected_sentinel(self):
        method = SENTINEL_IDS[0].split('/')[1]
        substituted = SENTINELS.replace(method, 'testUnselectedSibling')
        with self.assertRaisesRegex(ValueError, 'selected durable-lifecycle sentinel identities'):
            completed_suites(archive(log=FAST + PARALLEL + substituted))


if __name__ == '__main__':
    unittest.main()
