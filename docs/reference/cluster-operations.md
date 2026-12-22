# Cluster operations runbook

Use the authenticated control daemon to inspect assignments and confirm changes.
Keep the CLI and daemon on the same release on each Mac. Use the cluster guide
to initialize the control Mac and enroll workers. [Cluster guide](cluster.md)

## Inspect a worker and project

Run these commands on the control Mac. Set `WORKER` to an enrolled node name
or UUID and `PROJECT_UUID` to the project UUID from its cluster Up output.

```bash
hostwright node list --json
hostwright node show "$WORKER" --json
hostwright status --cluster --project "$PROJECT_UUID" --json
```

Check the worker's condition and capacity status. Use the reported replica
offset with `--from-replica` for the next page. An unavailable observation
leaves the runtime state unknown. A last-known observation retains the
timestamp of the original measurement. Review the assigned node, replica
index and generation before acting. [Replica status and logs](cluster.md#inspect-cluster-replicas)

For a bounded log tail, use the actual service and replica index from status.
Keep the operation UUID when correlating controller and worker records.
The worker must be connected on the current release, and a log read requires
permission to inspect the selected replica.

```bash
hostwright logs "$SERVICE" --cluster --project "$PROJECT_UUID" --replica "$REPLICA" --tail 100 --json
```

## Handle version skew

Upgrade the control Mac first, then each worker. Allow Local Network access
for the verified daemon if macOS prompts. A worker in `VersionSkew` stays
visible through authenticated observations. Workload mutations, secret
delivery and cross-Mac service streams wait for the exact matching release.
Wait for a fresh capacity report and `Ready` before returning the worker to
service. [Upgrade sequence](cluster.md#upgrade-the-control-mac-and-workers)

## Verify cleanup after cluster removal

On the control Mac, keep the original manifest, its approved SHA-256 and the
project UUID. Preview Down, review the placements, then confirm that plan.
Only after every node has stopped its replicas should you preview removal.

```bash
hostwright down "$MANIFEST" --cluster --manifest-sha256 "$PIN" --dry-run --json
hostwright down "$MANIFEST" --cluster --manifest-sha256 "$PIN" --confirm-plan "$DOWN_SHA256" --json
hostwright rm "$MANIFEST" --cluster --manifest-sha256 "$PIN" --dry-run --json
hostwright rm "$MANIFEST" --cluster --manifest-sha256 "$PIN" --confirm-plan "$REMOVE_SHA256" --json
```

Use each preview's own `clusterPlanSHA256`. Check that the removal preview's
`projectUUID`, `downOperationUUID` and `downPlanSHA256` match the completed
Down. Compare `completedNodes` with the full set of planned nodes. If a node
is missing, keep the same confirmation and retry when it is reachable.

A completed removal covers assigned replicas. A project DNS container and
its network can remain active. On each node using the Apple CLI provider,
run these read-only checks as the account that owns the runtime.

```bash
container list --all --format json
container network list --format json
```

Match `dev.hostwright.project-uuid` to the saved UUID and inspect
`dev.hostwright.resource-kind` for `project-dns` and `network`. Compare the
resource UUIDs and runtime IDs with the pre-run inventory. If resources
remain, keep the receipts and flag the residual resources before reusing the
node. An unavailable inventory leaves cleanup unverified. Never delete by
name prefix or prune shared networks. Preserve named volumes and their data.

## Drain or remove a worker

Review the exact worker and project before changing placement. Cordon blocks
new placements and leaves existing assignments running.

```bash
hostwright node cordon "$WORKER" --json
hostwright node drain "$WORKER" --project "$PROJECT_UUID" --dry-run --json
```

Check each destination and use the reviewed `drainPlanSHA256` for confirmation.
The controller verifies the source stop before starting the replacements.
A held wave may require surviving replicas to become ready. Reuse the exact
confirmed digest when resuming an interrupted wave. Node-bound workloads
stay with their owners. [Drain prerequisites](cluster.md#pause-new-placement-on-a-node)

```bash
hostwright node drain "$WORKER" --project "$PROJECT_UUID" --confirm-plan "$DRAIN_SHA256" --json
```

When removing a worker, retain the revocation operation and membership epoch.
If cleanup cannot reach the worker, preview and confirm its local reset with
the exact digest. [Worker removal and reset](cluster.md#revoke-a-worker)

## Track replacement after a worker disconnects

Check the saved replacement policy and inspect the exact source worker and
project. These reads work while the source worker is unreachable.

```bash
hostwright cluster policy auto-replacement status --json
hostwright node drain "$WORKER" --project "$PROJECT_UUID" --replacement-plan --json
hostwright status --cluster --project "$PROJECT_UUID" --json
```

Check the destination's fresh readiness and the source stop receipt.
Automatic replacement can leave both stateless instances running during
a partition. The replacement is settled after the returning source's
exact stop is verified. Disabling the policy pauses new starts while
previously verified destinations can still complete fenced cleanup.
Volume-backed replicas stay on the source. [Automatic replacement](cluster.md#replace-stateless-replicas-after-worker-loss)

## Recover the control Mac

Preserve the original store and controller credentials. After restoring a
backup, inspect `hostwright cluster recover status --json` and record the
recovery UUID. Wait for any partial worker inventory to finish. Review
unreachable workers before acknowledging them in the release command.
Use the status report's recovery UUID and reviewed worker UUIDs.

```bash
hostwright cluster recover release --confirm-recovery "$RECOVERY_UUID"
hostwright cluster recover reauthorize --recovery "$RECOVERY_UUID" --node "$WORKER_UUID"
```

Repeat `--acknowledge-offline <uuid>` on release for each reviewed worker
without an inventory. Wait for any partially collected inventory to finish,
and reauthorize each worker individually after reviewing its completed
inventory. Reapply the intended secret grants after reauthorization.
Loss of the original CA requires re-enrollment.
[Control recovery](cluster.md#restore-with-the-original-keychain) · [CA loss](cluster.md#re-enroll-after-loss-of-the-control-ca-key)

## Check the service path

Use project status to identify the ready replica. Check the service's
declared TCP port, gateway binding and ingress route for that project.
Worker-to-worker relay has a separate control hop. Keep the source node,
destination service, topology and observed times with the result.
Use local service networking for UDP. [Cluster security boundary](security-safety.md#cluster-boundary)

## Qualification scope

| Evidence | What it establishes |
| --- | --- |
| In-memory credentials and temporary SQLite stores | The exercised authorization, assignment, replay and receipt contracts, including enrolled loopback where the test starts both peers. |
| Recorded runtime rehearsal | The exercised control and recovery commands against the recording runtime. |
| Signed physical-Mac trial | The native provider, topology and scenario named in the retained evidence. S15 requires three Macs, one control and two workers. |

Record the exact artifact digest, runtime flavor, OS versions and topology.
Keep direct and relayed measurements separate. The capability matrix defines
the release targets. [Capability matrix and verification tiers](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#capability-matrix-the-definition-of-complete) · [Evidence guide](testing-evidence.md)

## Check CoreDNS reloads in Apple Container

A withdrawn remote-only name should return `NXDOMAIN`. The project zone
sends misses to an authoritative responder on port 1053 bound to loopback
inside the DNS container. No host port or upstream DNS access is needed for
these misses. The negative cache uses the project’s negative TTL.

With Apple Container running and the pinned CoreDNS image available locally,
run this opt-in check from a clean checkout on an Apple silicon Mac.

```bash
HOSTWRIGHT_COREDNS_CONTAINER_RELOAD=1 swift test --filter ProjectDNSPlannerTests/testClusterGatewayRecordsAugmentLocalAddressesAndDisappearOnWithdrawal
```

The check starts one temporary CoreDNS container with a read-only directory
mounted at `/etc/coredns`. It queries the container IP directly over UDP and
TCP while publishing and withdrawing a gateway six times. Responses for the
mixed service must retain the local address. Both transports must see each
new set and the remote-only name alternate between the gateway and
`NXDOMAIN`. During all transitions,
the container start time must stay unchanged. The test prints the container
ID and image digest and checks the ownership label before cleanup. This
checks DNS updates. Run S3 separately to verify traffic through the gateway.
