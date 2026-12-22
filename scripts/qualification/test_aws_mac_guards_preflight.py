"""No AWS access. Verify the read-only preflight against two scheduled guards."""
from datetime import datetime, timedelta, timezone
from pathlib import Path
import runpy
import unittest

CHECK = runpy.run_path(str(Path(__file__).with_name("check-aws-mac-guards.py")))
NOW = datetime.now(timezone.utc)


def observation(name, revision=1, delay=1, bound=False, alarm_state="OK", confirmed="1"):
    topic = "arn:aws:sns:region:account:alerts"
    ids = {key: key + name for key in ("Role", "Timer", "Guard", "Failed", "Missing", "Receipt")}
    outputs = dict(HostwrightProofRun=name, ReceiptTable=ids["Receipt"], ApprovedEstimateCents="6614")
    stack = dict(StackId=f"arn:aws:cloudformation:region:account:stack/{name}/{name}",
                 StackStatus="CREATE_COMPLETE", EnableTerminationProtection=True,
                 Outputs=[dict(OutputKey=k, OutputValue=v) for k, v in outputs.items()],
                 Parameters=[dict(ParameterKey="AlertTopic", ParameterValue=topic)])
    alarms = [dict(AlarmName=ids[key], MetricName=metric, StateValue=alarm_state,
                   Namespace="AWS/Lambda", ActionsEnabled=True, AlarmActions=[topic],
                   Dimensions=[dict(Name="FunctionName", Value=ids["Guard"])])
              for key, metric in (("Failed", "Errors"), ("Missing", "Invocations"))]
    row = dict(Checked={"S": (NOW - timedelta(seconds=delay)).isoformat()},
               Phase={"S": "armed"}, Revision={"N": str(revision)})
    if bound:
        row["Host"] = {"S": "existing"}
    replies = {
        "describe-stacks": dict(Stacks=[stack]),
        "describe-stack-resources": dict(StackResources=[dict(LogicalResourceId=k, PhysicalResourceId=v)
                                                         for k, v in ids.items()]),
        "describe-rule": dict(State="ENABLED", ScheduleExpression="rate(2 minutes)"),
        "list-targets-by-rule": dict(Targets=[dict(Arn="arn:aws:lambda:region:account:function:" + ids["Guard"])]),
        "describe-alarms": dict(MetricAlarms=alarms),
        "get-topic-attributes": dict(Attributes=dict(SubscriptionsConfirmed=confirmed)),
        "get-item": dict(Item=row),
    }
    return CHECK["inspect_guard"](lambda service, action, *args: replies[action],
                                  name, "account", "region", 6614, lambda: NOW)


class GuardPreflight(unittest.TestCase):
    def test_require_two_independent_advancing_guards(self):
        before = [observation(name, delay=120) for name in ("a", "b")]
        after = [observation(name, revision=2) for name in ("a", "b")]
        CHECK["verify_pair"](after, before)
        for bad in ([after[0], after[0]], [after[0], before[1]], after[::-1]):
            with self.assertRaises(ValueError):
                CHECK["verify_pair"](bad, before)

    def test_unhealthy_or_used_stack_blocks_allocation(self):
        for bad in (dict(bound=True), dict(delay=181), dict(confirmed="0"), dict(alarm_state="ALARM")):
            with self.assertRaises(ValueError):
                observation("a", **bad)


if __name__ == "__main__":
    unittest.main()
