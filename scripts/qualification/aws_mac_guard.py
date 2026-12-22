"""One scheduled observation of a single, uniquely tagged Proof Day Mac."""
from datetime import datetime, timedelta, timezone
import os
import re

TAG = "HostwrightProofRun"
KEY = {"Id": "guard"}


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def tagged(item, run):
    return [tag["Value"] for tag in item.get("Tags", []) if tag["Key"] == TAG] == [run]


def observe(ec2, record, account, run, now):
    # A fresh stack UUID is available before allocation. Once discovered, never
    # switch to a replacement host or instance, even if somebody copies the tag.
    query = ({"HostIds": [record["Host"]]} if "Host" in record else
             {"Filter": [{"Name": "tag-key", "Values": [TAG]}]})
    hosts = []
    while True:
        page = ec2.describe_hosts(**query)
        hosts.extend(h for h in page["Hosts"] if tagged(h, run))
        if not page.get("NextToken"):
            break
        query["NextToken"] = page["NextToken"]
    if not hosts and "Host" not in record:
        return "armed"
    require(len(hosts) == 1, "Expected exactly one tagged host")
    host = hosts[0]
    hid = host["HostId"]
    allocated = host["AllocationTime"].astimezone(timezone.utc)
    require(host["OwnerId"] == account and re.fullmatch(r"h-[0-9a-f]{17}", hid)
            and re.fullmatch(r"mac[0-9]*(?:-[a-z0-9]+)*\.metal", host["HostProperties"]["InstanceType"])
            and not host.get("HostReservationId"), "Expected an owned on-demand Mac host")
    require(record.setdefault("Host", hid) == hid
            and record.setdefault("Allocated", allocated.isoformat()) == allocated.isoformat(),
            "Host or allocation changed")
    age = now - allocated
    state = host["State"]
    if state == "released":
        return "released"
    require(state in ("available", "pending", "configuring"), "Inspect host state")
    members = [entry["InstanceId"] for entry in host["Instances"]]
    require(len(members) <= 1, "Unexpected host occupancy")
    if members:
        iid = members[0]
        require(re.fullmatch(r"i-[0-9a-f]{17}", iid) and record.get("Instance", iid) == iid,
                "Unexpected instance")
        reservations = ec2.describe_instances(InstanceIds=[iid])["Reservations"]
        require(len(reservations) == 1 and reservations[0]["OwnerId"] == account
                and len(reservations[0]["Instances"]) == 1, "Unexpected reservation")
        instance = reservations[0]["Instances"][0]
        require(instance["InstanceId"] == iid and instance["Placement"]["HostId"] == hid
                and tagged(instance, run), "Instance scope mismatch")
        record["Instance"] = iid
        status = instance["State"]["Name"]
        if status in ("shutting-down", "terminated"):
            return "terminating"
        require(status in ("pending", "running", "stopping", "stopped"), "Inspect instance state")
        # Allow a scheduling margin before the hour-19 termination deadline.
        if age >= timedelta(hours=18, minutes=55):
            return "terminate"
        return "watching"
    if state == "available" and age >= timedelta(hours=24):
        return "release"
    return "waiting"


def tick(ec2, table, account, run, now):
    record = table.get_item(Key=KEY, ConsistentRead=True).get("Item", KEY.copy())
    if record.get("Phase") == "released":
        return "released"
    phase = observe(ec2, record, account, run, now)
    revision = record.get("Revision", 0)
    record.update(Phase=phase, Checked=now.isoformat(), Revision=revision + 1)
    # Persist the binding before any mutation. Concurrent stale observations lose.
    table.put_item(Item=record, ConditionExpression="attribute_not_exists(#key) OR #rev = :old",
                   ExpressionAttributeNames={"#key": "Id", "#rev": "Revision"},
                   ExpressionAttributeValues={":old": revision})
    if phase == "terminate":
        iid = record["Instance"]
        result = ec2.terminate_instances(InstanceIds=[iid])
        require([i["InstanceId"] for i in result["TerminatingInstances"]] == [iid], "Termination failed")
    elif phase == "release":
        hid = record["Host"]
        result = ec2.release_hosts(HostIds=[hid])
        require(result["Successful"] == [hid] and not result["Unsuccessful"], "Release failed")
    if phase != "released" and "Allocated" in record:
        age = now - datetime.fromisoformat(record["Allocated"])
        require(age < timedelta(hours=24, minutes=10), "Release overdue, retries continue")
    return phase


def handler(event, context):
    import boto3
    # Ignore event payloads. The execution role, account and stack define scope.
    account = os.environ["OWNER"]
    require(context.invoked_function_arn.split(":")[4] == account, "Wrong account")
    return tick(boto3.client("ec2"), boto3.resource("dynamodb").Table(os.environ["TABLE"]),
                account, os.environ["RUN_ID"], datetime.now(timezone.utc))
