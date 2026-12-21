"""Exercise the exact embedded function offline, without AWS credentials or an SDK."""
from copy import deepcopy
from datetime import datetime, timedelta, timezone
from pathlib import Path
import subprocess
import sys
from textwrap import dedent
import unittest

ROOT = Path(__file__).resolve().parent
TEMPLATE = subprocess.check_output([sys.executable, str(ROOT / "render-aws-mac-guard.py")], text=True)
SOURCE = dedent(TEMPLATE.split("        ZipFile: |\n")[1].split("  Timer:\n")[0])
GUARD = {}
exec(compile(SOURCE, "index.py", "exec"), GUARD)
START = datetime(2026, 1, 1, tzinfo=timezone.utc)
RUN = "unique-proof"
HOST = "h-" + "a" * 17
INSTANCE = "i-" + "b" * 17


class GuardTests(unittest.TestCase):
    def setUp(self):
        tags = [{"Key": "HostwrightProofRun", "Value": RUN}]
        self.host = dict(HostId=HOST, OwnerId="owner", State="available", AllocationTime=START,
                         Tags=tags, HostProperties={"InstanceType": "mac-m4.metal"},
                         Instances=[{"InstanceId": INSTANCE}])
        self.instance = dict(InstanceId=INSTANCE, Tags=deepcopy(tags), Placement={"HostId": HOST},
                             State={"Name": "running"})
        self.hosts = [self.host]
        self.record = {}
        self.calls = []

    def get_item(self, Key, ConsistentRead):
        self.assertTrue(ConsistentRead)
        return {"Item": deepcopy(self.record)} if self.record else {}

    def put_item(self, Item, ExpressionAttributeValues, **kwargs):
        self.assertEqual(ExpressionAttributeValues[":old"], self.record.get("Revision", 0))
        self.record = deepcopy(Item)

    def describe_hosts(self, **params):
        if "HostIds" in params:
            self.assertEqual(params["HostIds"], [HOST])
        else:
            self.assertEqual(params["Filter"], [{"Name": "tag-key", "Values": ["HostwrightProofRun"]}])
        return {"Hosts": self.hosts}

    def describe_instances(self, InstanceIds):
        self.assertEqual(InstanceIds, [INSTANCE])
        return {"Reservations": [{"OwnerId": "owner", "Instances": [self.instance]}]}

    def terminate_instances(self, InstanceIds):
        self.assertEqual(self.record["Instance"], INSTANCE)
        self.calls.append(("terminate", InstanceIds))
        self.instance["State"]["Name"] = "shutting-down"
        return {"TerminatingInstances": [{"InstanceId": INSTANCE}]}

    def release_hosts(self, HostIds):
        self.assertEqual(self.record["Host"], HOST)
        self.calls.append(("release", HostIds))
        self.host["State"] = "released"
        return {"Successful": [HOST], "Unsuccessful": []}

    def tick(self, hours, minutes=0):
        return GUARD["tick"](self, self, "owner", RUN, START + timedelta(hours=hours, minutes=minutes))

    def test_all_host_cost_includes_release_margin(self):
        def estimate(*args):
            return subprocess.run([sys.executable, str(ROOT / "aws-mac-proof-cost.py"), *args],
                                  capture_output=True, text=True)
        both = ("--hourly", "1.00", "--hourly", "1.00", "--tax-percent", "0", "--other")
        self.assertEqual(estimate(*both, "18").stdout.strip(), "7000")
        for extra in ("18.0001", "0", "-1", "NaN"):
            self.assertNotEqual(estimate(*both, extra).returncode, 0)

        pair = ("--hourly", "1.23", "--hourly", "1.23", "--other", "1.84", "--tax-percent", "18")
        self.assertIn("7765 cents", estimate(*pair).stderr)
        self.assertEqual(estimate(*pair, "--verified-tax-base-reduction", "63.96").stdout.strip(), "6614")
        self.assertNotEqual(estimate(*pair, "--verified-tax-base-reduction", "129").returncode, 0)

    def test_embedded_scope(self):
        self.assertEqual(SOURCE.strip(), (ROOT / "aws_mac_guard.py").read_text().strip())
        self.assertIn("ec2:ResourceTag/HostwrightProofRun: !Select [2, !Split ['/', !Ref AWS::StackId]]", TEMPLATE)
        self.assertIn("MaxValue: 7000", TEMPLATE)
        self.assertNotIn("ec2:AllocateHosts", TEMPLATE)
        self.assertIn("MetricName: Errors", TEMPLATE)
        self.assertIn("MetricName: Invocations", TEMPLATE)

    def test_disconnected_entire_lifecycle(self):
        self.hosts = []
        self.assertEqual(self.tick(-1), "armed")
        self.hosts = [self.host]
        self.assertEqual(self.tick(18, 54), "watching")
        self.assertEqual(self.tick(18, 55), "terminate")
        self.assertEqual(self.tick(19), "terminating")
        self.host.update(State="pending", Instances=[])
        self.assertEqual(self.tick(24), "waiting")
        self.host["State"] = "available"
        self.assertEqual(self.tick(24, 2), "release")
        self.assertEqual(self.tick(24, 4), "released")
        self.hosts = []
        self.assertEqual(self.tick(26), "released")
        self.assertEqual(self.calls, [("terminate", [INSTANCE]), ("release", [HOST])])

    def test_no_instance_ever_launched(self):
        self.host["Instances"] = []
        self.assertEqual(self.tick(23, 59), "waiting")
        self.assertEqual(self.tick(24), "release")
        self.assertEqual(self.calls, [("release", [HOST])])

    def test_lost_termination_response(self):
        terminate = self.terminate_instances

        def lost(**params):
            terminate(**params)
            raise TimeoutError

        self.terminate_instances = lost
        with self.assertRaises(TimeoutError):
            self.tick(19)
        self.assertEqual(self.tick(19, 2), "terminating")
        self.assertEqual(len(self.calls), 1)

    def test_lost_release_response_and_repeated_timer(self):
        self.host["Instances"] = []
        release = self.release_hosts

        def lost(**params):
            release(**params)
            raise TimeoutError

        self.release_hosts = lost
        with self.assertRaises(TimeoutError):
            self.tick(24)
        self.assertEqual(self.tick(24, 2), "released")
        self.assertEqual(self.tick(25), "released")
        self.assertEqual(self.calls, [("release", [HOST])])

    def test_missing_after_binding_never_proves_release(self):
        self.tick(1)
        self.hosts = []
        with self.assertRaises(RuntimeError):
            self.tick(25)
        self.assertEqual(self.record["Phase"], "watching")
        self.assertFalse(self.calls)

    def test_rejected_release_reobserves_and_retries_past_hour_26(self):
        self.host["Instances"] = []
        real = self.release_hosts
        self.release_hosts = lambda **kw: {"Successful": [], "Unsuccessful": [{}]}
        with self.assertRaisesRegex(RuntimeError, "Release failed"):
            self.tick(24)
        self.release_hosts = real
        with self.assertRaisesRegex(RuntimeError, "overdue"):
            self.tick(27)
        self.assertEqual(self.tick(27, 2), "released")
        self.assertEqual(self.calls, [("release", [HOST])])

    def test_fail_closed(self):
        for change in ({"OwnerId": "other"}, {"Tags": []}, {"HostId": "h-" + "b"*17},
                       {"AllocationTime": START - timedelta(hours=1)}, {"HostReservationId": "reserved"},
                       {"HostProperties": {"InstanceType": "other.metal"}},
                       {"Instances": [{"InstanceId": "i-" + "c"*17}]}, {"State": "under-assessment"}):
            with self.subTest(change=change):
                self.setUp()
                self.tick(0)
                self.host.update(change)
                with self.assertRaises(RuntimeError):
                    self.tick(24)
                self.assertFalse(self.calls)

    def test_wrong_instance_or_ambiguous_host(self):
        self.hosts.append(deepcopy(self.host))
        with self.assertRaises(RuntimeError):
            self.tick(19)
        self.hosts.pop()
        for change in ({"Tags": []}, {"Placement": {"HostId": "other"}}, {"InstanceId": "other"}):
            self.setUp()
            self.instance.update(change)
            with self.assertRaises(RuntimeError):
                self.tick(19)
            self.assertFalse(self.calls)

    def test_stale_concurrent_write_never_mutates(self):
        def conflict(**kwargs):
            raise RuntimeError("conflict")
        self.put_item = conflict
        with self.assertRaisesRegex(RuntimeError, "conflict"):
            self.tick(19)
        self.assertFalse(self.calls)


if __name__ == "__main__":
    unittest.main()
