#!/usr/bin/env python3
"""Read-only two-stack preflight. Does not allocate, invoke or change AWS resources."""
import argparse
from datetime import datetime, timezone
import json
import subprocess
import sys
import time


def require(ok, message):
    if not ok:
        raise ValueError(message)


def inspect_guard(call, stack, account, region, cents, now):
    info = call("cloudformation", "describe-stacks", "--stack-name", stack)["Stacks"][0]
    prefix = f"arn:aws:cloudformation:{region}:{account}:stack/{stack}/"
    require(info["StackId"].startswith(prefix) and info["StackStatus"] == "CREATE_COMPLETE"
            and info["EnableTerminationProtection"], "Check stack identity, state and protection")
    outputs = {item["OutputKey"]: item["OutputValue"] for item in info["Outputs"]}
    run = outputs["HostwrightProofRun"]
    require(run and prefix + run == info["StackId"] and 0 < cents <= 7000
            and outputs["ApprovedEstimateCents"] == str(cents), "Run identity or estimate mismatch")
    resources = call("cloudformation", "describe-stack-resources", "--stack-name", stack)
    ids = {item["LogicalResourceId"]: item["PhysicalResourceId"] for item in resources["StackResources"]}
    require(ids["Receipt"] == outputs["ReceiptTable"], "Unexpected receipt table")
    rule = call("events", "describe-rule", "--name", ids["Timer"])
    require(rule["State"] == "ENABLED" and rule["ScheduleExpression"] == "rate(2 minutes)",
            "Guard timer is disabled or changed")
    targets = call("events", "list-targets-by-rule", "--rule", ids["Timer"])["Targets"]
    function = f"arn:aws:lambda:{region}:{account}:function:{ids['Guard']}"
    require([t["Arn"] for t in targets] == [function], "Timer target mismatch")
    alarms = call("cloudwatch", "describe-alarms", "--alarm-names", ids["Failed"], ids["Missing"])
    topic = next(p["ParameterValue"] for p in info["Parameters"] if p["ParameterKey"] == "AlertTopic")
    require(topic.startswith(f"arn:aws:sns:{region}:{account}:"), "Unexpected alert topic")
    by_name = {alarm["AlarmName"]: alarm for alarm in alarms["MetricAlarms"]}
    for name, metric in (("Failed", "Errors"), ("Missing", "Invocations")):
        alarm = by_name[ids[name]]
        require(alarm["ActionsEnabled"] and alarm["StateValue"] == "OK" and alarm["AlarmActions"] == [topic]
                and alarm["Namespace"] == "AWS/Lambda" and alarm["MetricName"] == metric
                and alarm["Dimensions"] == [{"Name": "FunctionName", "Value": ids["Guard"]}],
                "Guard alarm is unhealthy or misrouted")
    attrs = call("sns", "get-topic-attributes", "--topic-arn", topic)["Attributes"]
    require(int(attrs["SubscriptionsConfirmed"]) > 0, "No confirmed alert subscription")
    row = call("dynamodb", "get-item", "--table-name", ids["Receipt"], "--consistent-read",
               "--key", '{"Id":{"S":"guard"}}')["Item"]
    checked = datetime.fromisoformat(row["Checked"]["S"].replace("Z", "+00:00"))
    require(row["Phase"]["S"] == "armed" and not {"Host", "Instance", "Allocated"}.intersection(row)
            and 0 <= (now() - checked).total_seconds() <= 180, "Stale or already bound guard")
    return (run, ids["Receipt"], ids["Timer"], ids["Guard"], ids["Role"]), int(row["Revision"]["N"]), checked


def verify_pair(observations, previous=None):
    require(len(observations) == 2 and all(a != b for a, b in zip(observations[0][0], observations[1][0])),
            "Guards must have independent identities and resources")
    if previous:
        for (identity, revision, checked), (old, rev, stamp) in zip(observations, previous):
            require(identity == old and revision > rev and checked > stamp, "Guard did not advance independently")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("profile", "region", "account"):
        parser.add_argument("--" + arg, required=True)
    parser.add_argument("--cents", type=int, required=True)
    parser.add_argument("stacks", nargs=2)
    args = parser.parse_args()

    def call(*command):
        result = subprocess.run(["aws", "--profile", args.profile, "--region", args.region,
                                 "--no-cli-pager", "--no-cli-auto-prompt", "--output", "json", *command],
                                timeout=30, capture_output=True, check=True)
        return json.loads(result.stdout)

    previous = None
    for iteration in range(2):
        require(call("sts", "get-caller-identity")["Account"] == args.account, "Wrong AWS account")
        pair = [inspect_guard(call, stack, args.account, args.region, args.cents,
                              lambda: datetime.now(timezone.utc)) for stack in args.stacks]
        verify_pair(pair, previous)
        if iteration == 0:
            print("First observations passed. Waiting for the next scheduled ticks.", flush=True)
            previous = pair
            time.sleep(150)
    print("Both guards advanced. Verify IAM and operator alert delivery separately.\n"
          "No real-time spending cutoff. Do not allocate if a hard dollar stop is required.")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, TypeError, IndexError, KeyError, StopIteration, OSError, subprocess.SubprocessError) as exc:
        sys.exit(f"Do not allocate. {exc if type(exc) is ValueError else type(exc).__name__}")
