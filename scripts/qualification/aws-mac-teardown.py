#!/usr/bin/env python3
"""Terminate one approved Proof Day instance and release its EC2 Mac host."""

import argparse
from datetime import datetime, timedelta, timezone
import json
import re
import subprocess
import sys
import time


PROOF_TAG = "HostwrightProofRun"
TERMINATE_AFTER = timedelta(hours=19)
RELEASE_AFTER = timedelta(hours=24)
WATCH_LIMIT = timedelta(hours=26)
RECHECK_AFTER_TIMEOUT = timedelta(minutes=3)


def utc_timestamp(value):
    timestamp = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if timestamp.tzinfo is None or timestamp.utcoffset() != timedelta(0):
        raise ValueError("Allocation time must be an explicit UTC timestamp.")
    return timestamp


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    for field in ("host-id", "instance-id", "account", "region", "run-id", "allocated-at"):
        parser.add_argument(f"--{field}", required=True)
    parser.add_argument("--profile")
    parser.add_argument("--execute", action="store_true", help="Watch and perform the scheduled teardown.")
    args = parser.parse_args(argv)
    for value, pattern, label in (
        (args.host_id, r"h-[0-9a-f]{17}", "host ID"),
        (args.instance_id, r"i-[0-9a-f]{17}", "instance ID"),
        (args.account, r"[0-9]{12}", "account ID"),
        (args.region, r"[a-z]{2}(?:-[a-z]+)+-[0-9]+", "region"),
        (args.run_id, r"[A-Za-z0-9][A-Za-z0-9_.-]{7,63}", "proof run ID"),
    ):
        if not re.fullmatch(pattern, value):
            parser.error(f"Invalid {label}.")
    try:
        args.allocated_at = utc_timestamp(args.allocated_at)
    except ValueError as error:
        parser.error(str(error))
    if args.execute and not args.profile:
        parser.error("--execute requires an explicit AWS CLI --profile.")
    return args


def aws_request(args, *command):
    call = ["aws", "--profile", args.profile, "--region", args.region, "--output", "json",
            "--no-cli-pager", "--no-cli-auto-prompt", *command]
    result = subprocess.run(call, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=90, check=False)
    if result.returncode:
        raise RuntimeError(f"AWS {command[0]} {command[1]} failed: {result.stderr.strip()}")
    return json.loads(result.stdout)


def require_proof_tag(resource, run_id):
    values = [tag["Value"] for tag in resource.get("Tags", []) if tag["Key"] == PROOF_TAG]
    if values != [run_id]:
        raise RuntimeError(f"Resource does not carry the approved {PROOF_TAG} value.")


def read_host(args, request):
    hosts = request("ec2", "describe-hosts", "--host-ids", args.host_id)["Hosts"]
    if len(hosts) != 1 or hosts[0]["HostId"] != args.host_id:
        raise RuntimeError("AWS did not return the exact approved Dedicated Host.")
    host = hosts[0]
    if host.get("OwnerId", args.account) != args.account:
        raise RuntimeError("The Dedicated Host is owned by a different account.")
    require_proof_tag(host, args.run_id)
    if utc_timestamp(host["AllocationTime"]) != args.allocated_at:
        raise RuntimeError("Dedicated Host allocation time changed.")
    if not re.fullmatch(r"mac[0-9]*(?:-[a-z0-9]+)*\.metal", host["HostProperties"]["InstanceType"]):
        raise RuntimeError("The approved host is not an EC2 Mac Dedicated Host.")
    return host


def validate_instance(args, request):
    reservations = request("ec2", "describe-instances", "--filters", f"Name=instance-id,Values={args.instance_id}")["Reservations"]
    if not reservations:
        return None
    if len(reservations) != 1 or reservations[0]["OwnerId"] != args.account or len(reservations[0]["Instances"]) != 1:
        raise RuntimeError("AWS did not return one instance owned by the approved account.")
    instance = reservations[0]["Instances"][0]
    if instance["InstanceId"] != args.instance_id or instance["Placement"]["HostId"] != args.host_id:
        raise RuntimeError("The instance does not match the approved host and instance IDs.")
    require_proof_tag(instance, args.run_id)
    return instance["State"]["Name"]


def teardown_action(args, request, now, submitted=None):
    host = read_host(args, request)
    state = host["State"]
    if state == "released":
        return "released"
    if state not in ("available", "pending"):
        raise RuntimeError(f"Unexpected Dedicated Host state {state}. Inspect it in EC2.")
    instances = [instance["InstanceId"] for instance in host["Instances"]]
    if instances and instances != [args.instance_id]:
        raise RuntimeError("The host contains an instance outside the approved teardown scope.")
    if state == "pending" or submitted == "release":
        return "wait"
    instance_state = validate_instance(args, request)
    if instance_state not in (None, "terminated"):
        if instance_state == "shutting-down" or submitted == "terminate":
            return "wait"
        if instance_state not in ("pending", "running", "stopping", "stopped"):
            raise RuntimeError(f"Unexpected proof instance state {instance_state}.")
        return "terminate" if now >= args.allocated_at + TERMINATE_AFTER else "wait"
    if instances:
        return "wait"
    return "release" if now >= args.allocated_at + RELEASE_AFTER else "wait"


def require_approved_account(args, request):
    if request("sts", "get-caller-identity")["Account"] != args.account:
        raise RuntimeError("AWS profile does not resolve to the approved account.")


def submit_teardown(args, request, action):
    if action not in ("terminate", "release"):
        raise RuntimeError("Unknown teardown action.")
    # A named profile can change during the hours between startup and release.
    require_approved_account(args, request)
    if action == "terminate":
        result = request("ec2", "terminate-instances", "--instance-ids", args.instance_id)["TerminatingInstances"]
        if [entry["InstanceId"] for entry in result] != [args.instance_id]:
            raise RuntimeError("AWS did not acknowledge the exact termination request.")
        return f"Termination requested for {args.instance_id}."

    result = request("ec2", "release-hosts", "--host-ids", args.host_id)
    if result["Successful"] != [args.host_id] or result["Unsuccessful"]:
        raise RuntimeError("AWS did not accept release of the approved host. Inspect it in EC2.")
    return f"Release requested for {args.host_id}."


def watch(args, request, clock, sleep):
    require_approved_account(args, request)
    submitted = None
    timeouts = {}
    retry_after = args.allocated_at
    while True:
        now = clock()
        operation = "observe"
        try:
            action = teardown_action(args, request, now, submitted)
            timeouts.pop(operation, None)
            if action == "released":
                print(f"Released {args.host_id}. Check the run record for remaining volumes and IP addresses.")
                return
            if now >= args.allocated_at + WATCH_LIMIT:
                raise RuntimeError("Host release is unconfirmed at hour 26. Inspect the approved host in EC2 now.")
            if action in ("terminate", "release") and now >= retry_after:
                operation = action
                receipt = submit_teardown(args, request, action)
                submitted = action
                print(f"{now.isoformat()} {receipt}", flush=True)
        except subprocess.TimeoutExpired as error:
            timeouts[operation] = timeouts.get(operation, 0) + 1
            if timeouts[operation] == 3 or now >= args.allocated_at + WATCH_LIMIT:
                raise RuntimeError("AWS CLI repeatedly timed out. Inspect the approved host in EC2 now.") from error
            retry_after = now + RECHECK_AFTER_TIMEOUT
            print("AWS CLI timed out. Rechecking EC2 state before another teardown request.", file=sys.stderr, flush=True)
        sleep(60)


def main():
    args = parse_args()
    print(f"Terminate {args.instance_id} at {(args.allocated_at + TERMINATE_AFTER).isoformat()}.", flush=True)
    print(f"Release {args.host_id} when available from {(args.allocated_at + RELEASE_AFTER).isoformat()}.", flush=True)
    if not args.execute:
        return 0
    try:
        watch(args, lambda *command: aws_request(args, *command), lambda: datetime.now(timezone.utc), time.sleep)
    except (KeyError, TypeError, ValueError, OSError, RuntimeError, subprocess.TimeoutExpired) as error:
        print(f"Teardown incomplete: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
