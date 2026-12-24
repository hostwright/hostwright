# Proof Day Mac teardown from AWS

Arm **one new stack per approved host before allocation**. The stack never
allocates a host or launches an instance. Its EventBridge rule invokes Lambda
every two minutes with a service role, independent of the operator's laptop,
CLI session and network. A DynamoDB item stores the first tagged Mac's ID,
allocation time and the first validated instance ID. The function ignores event
arguments. Restrict who can change tags, roles, schedules and stack resources.
The unique run tag is the authorization boundary before the first binding.

## Allocation hold

Before renting the pair for stable release proof, run the
[release candidate check](release-promotion.md#before-renting-two-macs-for-the-stable-release).
Stop if the authenticated stage, T3 pair or transfer file differ. A passing
development build cannot qualify a new stable artifact.

A passing guard check verifies scheduled observations only. It does not
authorize spending. If an immediate dollar cutoff is required, **do not
allocate**. [AWS Budgets](https://docs.aws.amazon.com/cost-management/latest/userguide/budgets-managing-costs.html)
can lag usage by hours. EC2 Mac hosts cannot be released before the minimum
period even when the instance has terminated. A confirmed queue subscription
also needs an active consumer to reach an operator. Verify delivery and arrange
monitoring through release before starting the rental clock.

## Offline preparation

From the repository root, use current regional rates. Include prior charges,
EBS, public IPv4, transfer, logging, alarms, notifications, function calls,
table usage, and contingency in the extra amount. Repeat the hourly
argument once per **separately approved** rental. Use the same combined total
for every stack. Both stacks use the combined two-host estimate. Include tax separately.

```sh
set -eu
total=$(python3 scripts/qualification/aws-mac-proof-cost.py \
  --hourly "$rate_usd" --hourly "$rate_usd" --other "$extra_usd" --tax-percent "$tax_percent")
template=$(mktemp)
python3 scripts/qualification/render-aws-mac-guard.py > "$template"
```

The estimator allows 26 hours per host and refuses more than 7,000 cents.
The default taxes the entire estimate. Only after verifying eligibility, expiry,
available credit and pre-tax treatment, supply `--verified-tax-base-reduction`
with the covered rental amount. The full rental still counts toward the cap.
This is a planning check. Actual prices, late release and other charges can
exceed the estimate. Confirm credit eligibility and the $40 budget notification.
Do not proceed if the full $70 ceiling is at risk.

## Arm before rental

Requires an authenticated profile and explicit approval. Verify the caller,
region, existing standard SNS topic in the same account and region, confirmed
subscription, and delivery from CloudWatch. Use a unique stack name. Do not
update or reuse a guard for another run. Keep termination protection on the
**stack** and off the disposable **instance**.

```sh
export AWS_PROFILE="$profile" AWS_REGION="$region"
aws sts get-caller-identity
aws cloudformation create-stack --stack-name "$stack" --template-body "file://$template" \
  --enable-termination-protection --capabilities CAPABILITY_IAM \
  --parameters "ParameterKey=AlertTopic,ParameterValue=$topic" \
               "ParameterKey=TotalEstimateCents,ParameterValue=$total"
aws cloudformation wait stack-create-complete --stack-name "$stack"
output() {
  aws cloudformation describe-stacks --stack-name "$stack" --output text \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue | [0]"
}
proof_run=$(output HostwrightProofRun)
table=$(output ReceiptTable)
receipt() {
  aws dynamodb get-item --consistent-read --table-name "$table" \
    --key '{"Id":{"S":"guard"}}' --query Item
}
receipt
```

After both stacks have initialized, run this read-only check once. Use the
combined estimate and the two stack names, in control and worker order.

```sh
python3 scripts/qualification/check-aws-mac-guards.py \
  --profile "$profile" --account "$account" --region "$region" --cents "$total" \
  "$control_stack" "$worker_stack"
```

The check requires two scheduled observations with increasing Revision and fresh Checked
UTC timestamps, Phase **armed**, no Host and both alarms OK. Verify the execution
role can describe hosts and instances, terminate tagged instances and release
tagged hosts under account policies. An empty discovery proves timer delivery,
not write access. Stop before renting if any check fails.

## Bind and monitor

Use the exact output UUID from the corresponding stack in both **creation requests**.
Include the first argument pair with EC2 allocate-hosts for a single on-demand Mac with auto-placement
off. Use the second pair with run-instances on that exact host. Never rely on adding
tags after creation. Do not share the host, enable host recovery, copy tags to
another host or launch a replacement under this guard.

```sh
# allocate-hosts arguments
--client-token "host-$proof_run" \
--tag-specifications "ResourceType=dedicated-host,Tags=[{Key=HostwrightProofRun,Value=$proof_run}]"
# run-instances arguments
--client-token "instance-$proof_run" \
--tag-specifications "ResourceType=instance,Tags=[{Key=HostwrightProofRun,Value=$proof_run}]"
```

Store the region, zone, request parameters and both client tokens before
submission. After a timeout or disconnect, inspect the tagged resources and
guard receipt before any further action. Never change zone, region or token
to retry an ambiguous request. If the outcome remains uncertain, stop.
Only replay an identical request with its original token within the
[EC2 idempotency scope](https://docs.aws.amazon.com/ec2/latest/devguide/ec2-api-idempotency.html).
A missing receipt is insufficient evidence that the request failed.

Check `receipt` after allocation for **waiting** with the exact Host and
Allocated timestamp before launching. Enable delete-on-termination on proof
disks. Check **watching** with the exact Instance before starting proof.
Keep separate UTC alarms and the [manual fallback](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md).
Do not run two unattended watchers. Save evidence and terminate early when done.

- At 18h55m the next tick requests termination, allowing scheduling margin.
- From hour 24 it requests release only for an empty available host, including
  when no instance launched. Pending scrubbing delays release. An accepted API
  request is provisional until another observation sees **released**.
- Errors alert through SNS. Missing invocations alarm separately. A release
  still unconfirmed at 24h10m raises an error and subsequent ticks keep
  checking. Investigate any error immediately, including changed scope, lost
  tags, service outages, permissions or disabled timers. Missing host data
  is never treated as release. Verify independently at hour 26 even if offline
  earlier. No system can guarantee release at the exact minute.

After confirming EC2 release, save the receipt, check remaining disks, IPs,
snapshots and charges. Disable stack termination protection and delete only
this guard stack, then verify deletion. Until removed, the timer and alarms
remain active. Keep the independent billing notification.

See [EC2 Mac release rules](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/mac-instance-stop.html)
and [EventBridge scheduling](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-create-rule-schedule.html).
