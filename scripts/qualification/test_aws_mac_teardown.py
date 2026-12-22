import contextlib
import importlib.util
import io
from datetime import timedelta
from pathlib import Path
import subprocess
import sys
import unittest


SCRIPT = Path(__file__).with_name("aws-mac-teardown.py")
SPEC = importlib.util.spec_from_file_location("aws_mac_teardown", SCRIPT)
teardown = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(teardown)


class TeardownTests(unittest.TestCase):
    def setUp(self):
        self.argv = ["--account", "123456789012", "--region", "us-east-1",
                     "--host-id", "h-0123456789abcdef0", "--instance-id", "i-0123456789abcdef0",
                     "--run-id", "local-proof-test", "--allocated-at", "2026-12-08T12:00:00.123Z"]
        self.args = teardown.parse_args(self.argv)
        self.tags = [{"Key": teardown.PROOF_TAG, "Value": self.args.run_id}]
        self.host = {"HostId": self.args.host_id, "AllocationTime": self.args.allocated_at.isoformat(),
                     "Tags": self.tags, "HostProperties": {"InstanceType": "mac-m4.metal"},
                     "State": "available", "Instances": [{"InstanceId": self.args.instance_id}]}
        self.instance = {"InstanceId": self.args.instance_id, "Tags": self.tags,
                         "Placement": {"HostId": self.args.host_id}, "State": {"Name": "running"}}
        self.account = self.args.account
        self.mutations = []

    def request(self, service, operation, *parameters):
        if service == "sts":
            return {"Account": self.account}
        if operation == "describe-hosts":
            self.assertEqual(parameters, ("--host-ids", self.args.host_id))
            return {"Hosts": [self.host]}
        if operation == "describe-instances":
            self.assertEqual(parameters, ("--filters", f"Name=instance-id,Values={self.args.instance_id}"))
            return {"Reservations": [{"OwnerId": self.account, "Instances": [self.instance]}] if self.instance else []}
        self.mutations.append((operation, parameters))
        if operation == "terminate-instances":
            self.host["State"] = "pending"
            self.host["Instances"] = []
            self.instance = None
            return {"TerminatingInstances": [{"InstanceId": self.args.instance_id}]}
        if operation == "release-hosts":
            self.host["State"] = "released"
            return {"Successful": [self.args.host_id], "Unsuccessful": []}
        self.fail(f"Unexpected operation: {operation}")

    def at(self, hours, seconds=0):
        return self.args.allocated_at + timedelta(hours=hours, seconds=seconds)

    def test_dry_run_does_not_require_aws_cli(self):
        result = subprocess.run([sys.executable, SCRIPT, *self.argv], env={"PATH": ""},
                                capture_output=True, text=True, check=True)
        self.assertIn("2026-12-09T07:00:00.123000+00:00", result.stdout)
        self.assertIn("2026-12-09T12:00:00.123000+00:00", result.stdout)

    def test_terminates_at_hour_19_even_if_instance_is_stopped(self):
        self.host["Instances"] = []
        self.instance["State"]["Name"] = "stopped"
        self.assertEqual(teardown.teardown_action(self.args, self.request, self.at(19, -1)), "wait")
        self.assertEqual(teardown.teardown_action(self.args, self.request, self.at(19)), "terminate")

    def test_waits_for_both_host_availability_and_allocation_minimum(self):
        self.instance = None
        self.host["Instances"] = []
        self.host["State"] = "pending"
        self.assertEqual(teardown.teardown_action(self.args, self.request, self.at(24)), "wait")
        self.host["State"] = "available"
        self.assertEqual(teardown.teardown_action(self.args, self.request, self.at(24, -1)), "wait")
        self.assertEqual(teardown.teardown_action(self.args, self.request, self.at(24)), "release")

    def test_host_drift_out_of_scope_and_wrong_account_are_refused(self):
        with self.subTest("foreign instance"):
            self.host["Instances"] = [{"InstanceId": "i-aaaaaaaaaaaaaaaaa"}]
            with self.assertRaisesRegex(RuntimeError, "outside the approved"):
                teardown.teardown_action(self.args, self.request, self.at(24))
        with self.subTest("allocation changed"):
            self.host["AllocationTime"] = self.at(1).isoformat()
            with self.assertRaisesRegex(RuntimeError, "allocation time changed"):
                teardown.teardown_action(self.args, self.request, self.at(24))
        with self.subTest("wrong tags"):
            self.host["Tags"] = []
            with self.assertRaisesRegex(RuntimeError, "approved HostwrightProofRun"):
                teardown.teardown_action(self.args, self.request, self.at(24))
        self.account = "000000000000"
        with self.assertRaisesRegex(RuntimeError, "approved account"):
            teardown.watch(self.args, self.request, lambda: self.at(19), self.fail)
        self.assertEqual(self.mutations, [])

    def test_account_change_before_either_mutation_blocks_submission(self):
        for action in ("terminate", "release"):
            with self.subTest(action=action):
                self.instance = None if action == "release" else self.instance
                if action == "release":
                    self.host["Instances"] = []

                def request(service, operation, *parameters):
                    result = self.request(service, operation, *parameters)
                    if operation == "describe-instances":
                        self.account = "000000000000"
                    return result

                self.account = self.args.account
                with self.assertRaisesRegex(RuntimeError, "approved account"):
                    teardown.watch(self.args, request, lambda: self.at(24), self.fail)
                self.assertEqual(self.mutations, [])

    def test_unrecognized_action_cannot_release_a_host(self):
        with self.assertRaisesRegex(RuntimeError, "action"):
            teardown.submit_teardown(self.args, self.request, "wait")
        self.assertEqual(self.mutations, [])

    def test_identity_timeout_does_not_authorize_release_or_skip_revalidation(self):
        self.instance = None
        self.host["Instances"] = []
        times = iter(self.at(24, seconds) for seconds in (0, 60, 120, 180, 240))
        sleeps = []
        attempts = []

        def request(service, operation, *parameters):
            if service == "sts":
                attempts.append(len(sleeps))
                if len(attempts) == 2:
                    raise subprocess.TimeoutExpired(operation, 90)
            return self.request(service, operation, *parameters)

        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            teardown.watch(self.args, request, lambda: next(times), sleeps.append)
        self.assertEqual(attempts, [0, 0, 3])
        self.assertEqual(self.mutations, [("release-hosts", ("--host-ids", self.args.host_id))])

    def test_watch_terminates_and_confirms_exact_host_release(self):
        times = iter((self.at(19), self.at(24), self.at(24, 60), self.at(24, 120)))
        sleeps = []

        def clock():
            now = next(times)
            if now == self.at(24, 60):
                self.host["State"] = "available"
            return now

        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            teardown.watch(self.args, self.request, clock, sleeps.append)
        self.assertEqual(self.mutations, [("terminate-instances", ("--instance-ids", self.args.instance_id)),
                                          ("release-hosts", ("--host-ids", self.args.host_id))])
        self.assertEqual(sleeps, [60, 60, 60])
        self.assertIn(f"Released {self.args.host_id}", output.getvalue())

    def test_watch_reports_overdue_without_mutation(self):
        self.host["State"] = "pending"
        with self.assertRaisesRegex(RuntimeError, "unconfirmed at hour 26"):
            teardown.watch(self.args, self.request, lambda: self.at(26), self.fail)
        self.assertEqual(self.mutations, [])

    def test_isolated_timeouts_leave_the_watch_running_until_release(self):
        self.instance = None
        self.host["Instances"] = []
        times = iter((self.at(23, 0), self.at(23, 60), self.at(23, 120), self.at(23, 180),
                      self.at(23, 240), self.at(24), self.at(24, 60)))
        poll_count = 0

        def request(service, operation, *parameters):
            nonlocal poll_count
            if operation == "describe-hosts":
                poll_count += 1
                if poll_count in (1, 3, 5):
                    raise subprocess.TimeoutExpired(operation, 90)
            return self.request(service, operation, *parameters)

        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            teardown.watch(self.args, request, lambda: next(times), lambda _: None)

        self.assertEqual(self.mutations, [("release-hosts", ("--host-ids", self.args.host_id))])

    def test_consecutive_timeouts_stop_the_watch_without_mutation(self):
        def request(service, operation, *parameters):
            if operation == "describe-hosts":
                raise subprocess.TimeoutExpired(operation, 90)
            return self.request(service, operation, *parameters)

        times = iter((self.at(24), self.at(24, 60), self.at(24, 120)))
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaisesRegex(RuntimeError, "repeatedly timed out"):
            teardown.watch(self.args, request, lambda: next(times), lambda _: None)
        self.assertEqual(self.mutations, [])

    def test_rechecks_do_not_reset_the_limit_on_ambiguous_submissions(self):
        self.instance = None
        self.host["Instances"] = []
        times = iter(self.at(24, seconds) for seconds in range(0, 420, 60))
        attempted_on = []
        sleeps = []

        def request(service, operation, *parameters):
            if operation == "release-hosts":
                attempted_on.append(len(sleeps))
                raise subprocess.TimeoutExpired(operation, 90)
            return self.request(service, operation, *parameters)

        with contextlib.redirect_stderr(io.StringIO()), self.assertRaisesRegex(RuntimeError, "repeatedly timed out"):
            teardown.watch(self.args, request, lambda: next(times), sleeps.append)
        self.assertEqual(attempted_on, [0, 3, 6])
        self.assertEqual(self.mutations, [])

    def test_timeout_after_aws_accepts_release_is_verified_without_resubmitting(self):
        self.instance = None
        self.host["Instances"] = []
        times = iter((self.at(24), self.at(24, 60)))

        def request(service, operation, *parameters):
            result = self.request(service, operation, *parameters)
            if operation == "release-hosts":
                raise subprocess.TimeoutExpired(operation, 90)
            return result

        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            teardown.watch(self.args, request, lambda: next(times), lambda _: None)
        self.assertEqual(self.mutations, [("release-hosts", ("--host-ids", self.args.host_id))])

    def test_unacknowledged_release_waits_for_rechecks_and_the_retry_deadline(self):
        self.instance = None
        self.host["Instances"] = []
        times = iter(self.at(24, seconds) for seconds in (0, 60, 120, 180, 240))
        sleeps = []
        attempted_on = []

        def request(service, operation, *parameters):
            if operation == "release-hosts":
                attempted_on.append(len(sleeps))
                if len(attempted_on) == 1:
                    raise subprocess.TimeoutExpired(operation, 90)
            return self.request(service, operation, *parameters)

        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            teardown.watch(self.args, request, lambda: next(times), sleeps.append)
        self.assertEqual(attempted_on, [0, 3])
        self.assertEqual(self.mutations, [("release-hosts", ("--host-ids", self.args.host_id))])


if __name__ == "__main__":
    unittest.main()
