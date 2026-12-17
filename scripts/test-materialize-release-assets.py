#!/usr/bin/env python3
from contextlib import ExitStack
import subprocess
import unittest
from unittest import mock

import materialize_release_assets as assets


def timeout():
    return subprocess.TimeoutExpired(['gh', 'attestation', 'verify', 'subject'], 120)


class ReleaseAssetsTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.verify = stack.enter_context(mock.patch.object(assets.runpy, 'run_path'))
        self.refresh = stack.enter_context(mock.patch.object(assets.subprocess, 'run'))

    def test_success_does_not_refresh(self):
        assets.main()
        self.verify.assert_called_once_with(str(assets.MATERIALIZER), run_name='__main__')
        self.refresh.assert_not_called()

    def test_timeout_rechecks_the_same_materializer(self):
        self.verify.side_effect = [timeout(), None]
        assets.main()
        self.refresh.assert_called_once_with(
            ['gh', 'attestation', 'trusted-root', '--verify-only'], check=True, timeout=120)
        self.assertEqual(self.verify.call_args_list,
                         [mock.call(str(assets.MATERIALIZER), run_name='__main__')] * 2)

    def test_rejection_and_unrelated_timeouts_propagate(self):
        for error in (ValueError('invalid signature'), subprocess.TimeoutExpired(['gh', 'api'], 5),
                      subprocess.TimeoutExpired('gh attestation verify', 120)):
            with self.subTest(error=error):
                self.verify.reset_mock()
                self.verify.side_effect = error
                with self.assertRaises(type(error)):
                    assets.main()
                self.verify.assert_called_once()
                self.refresh.assert_not_called()

    def test_refresh_failure_stops_the_release(self):
        self.verify.side_effect = timeout()
        self.refresh.side_effect = subprocess.CalledProcessError(1, ['gh'])
        with self.assertRaises(subprocess.CalledProcessError):
            assets.main()
        self.verify.assert_called_once()

    def test_second_failure_is_terminal(self):
        for error in (timeout(), ValueError('invalid signature')):
            with self.subTest(error=error):
                self.verify.reset_mock()
                self.verify.side_effect = [timeout(), error]
                with self.assertRaises(type(error)):
                    assets.main()
                self.assertEqual(self.verify.call_count, 2)


if __name__ == '__main__':
    unittest.main()
