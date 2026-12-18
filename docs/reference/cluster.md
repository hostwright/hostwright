# Cluster control setup and recovery

The v0.0.3 development control role runs under the macOS user that owns the
local state and Keychain. Use a CLI, daemon, and bootstrap companion from the
same installation. For a private foreground setup, use the same
[local path settings](local-paths.md) for all three.

`hostwright capabilities --json` reports Control API major 2, revision 2.3,
cluster protocol v1, and the current SQLite schema. The `multi-host.cluster`
entry is experimental and lists the evidence required for qualification.

[Operations runbook](cluster-operations.md) · [Cluster security boundary](security-safety.md#cluster-boundary) · [Qualification limits](limitations.md#v003-cluster-development-scope)

## Initialize a control node

Enroll the local CLI identity using the authenticated daemon bootstrap command.
Then start the daemon in the foreground with the control role.

```bash
hostwright daemon bootstrap-identities --json
hostwrightd --foreground --role control
```

Run initialization from a second terminal under the same user and with the same local paths.

```bash
hostwright cluster init --json
```

The request requires Control API 2.3 and cluster-admin permission. A successful
first run returns `created: true`, the cluster and control node UUIDs, the CA
fingerprint, and the certificate generation. A repeat returns the same public
identity with `created: false`. The CA private key stays in the control
account's Keychain. Keep that account and Keychain available when restarting the
same control node.

An unavailable socket means the CLI could not contact the authenticated daemon.
An authorization or role denial means the selected identity or daemon cannot
initialize a control node. Read the command's structured error before moving
or replacing state. See [local control and daemon commands](cli.md#hostwright-daemon-)
and [the cluster architecture decision](../design/adr-0018-multi-mac-cluster-mode.md).

## Enroll a worker

Unlock each daemon owner's Keychain in the macOS session that will run the
daemon. The daemon uses that Keychain for audit signing and cluster credentials.
When launching over SSH, unlock it in the same session before starting the
foreground daemon.

On the worker, bootstrap the local CLI identity and start the worker daemon.
Substitute the worker's interface and reachable address. Permit the control
Mac's address or trusted subnet.

```bash
hostwright daemon bootstrap-identities --json
hostwrightd --foreground --role worker \
  --cluster-bind-interface en0 --cluster-bind-address 192.0.2.20 \
  --cluster-bind-port 8443 --cluster-allow-peer 192.0.2.10/32
```

To run a worker as a managed current-user LaunchAgent, install it with the same listener settings.

```bash
hostwright daemon install --role worker \
  --daemon-executable "$HOSTWRIGHTD_PATH" --config "$HOSTWRIGHT_CONFIG_PATH" \
  --cluster-bind-interface en0 --cluster-bind-address 192.0.2.20 \
  --cluster-bind-port 8443 --cluster-allow-peer 192.0.2.10/32
```

The listener binds only to the named interface and its configured address.
It applies the peer CIDR list before starting TLS authentication. By default,
it allows 128 concurrent connections, up to 16 pending TLS handshakes, and 30
handshake admissions per minute for each peer address. The TLS handshake
deadline is 10 seconds. Authenticated idle connections close after 90 seconds.

On the control Mac, issue an invitation directly to an interactive terminal.
The address must point to the worker listener. The invitation expires after
15 minutes.

```bash
hostwright node add build-worker --address 192.0.2.20:8443
```

On the worker, run `hostwright node join --json`, paste the invitation, and
press Enter. The command reads the invitation with terminal echo disabled.
On control, run `hostwright node show build-worker --json` to confirm the
worker's node UUID, readiness, capacity, and pressure.

## Re-enroll after certificate expiry

On the control Mac, run `hostwright node add build-worker --rejoin` after the
worker certificate expires. The command uses the recorded listener address
unless you supply `--address <host:port>`. On the same worker, run
`hostwright node join --rejoin --json` and paste the invitation when prompted.
Re-enrollment keeps the worker UUID, local workload ledger, and accepted
assignments. On the control Mac, run `hostwright events --type cluster.node.rejoined --output json`
to confirm that control recorded the replacement certificates for that node.
Check with `hostwright node show build-worker --json` for `Ready` after the
worker reconnects.

This flow requires the original cluster CA and a worker that is still admitted.
If the connection breaks after control issues the replacement certificates,
retry on the same worker with the original invitation. The worker can recover
those certificates after the invitation expires if it still has both prepared
keys and the replacement certificates are still valid.

## Pause new placement on a node

Run `hostwright node cordon <name-or-uuid>` on the control Mac to exclude an
enrolled node from new placements. Existing assignments retain their node
and continue to reconcile. Use `hostwright node uncordon <name-or-uuid>` to
restore placement eligibility when the node is ready.

After cordoning a worker, preview the drain budget for one deployed project
with `hostwright node drain <name-or-uuid> --project <uuid> --dry-run --json`.
When the move is confirmable, `sourceStop` identifies the newer assignment
generation and stop plan verified by the source worker. Each `destinationPlans`
entry identifies the exact plan verified by the enrolled destination worker.
The preview checks destination admission again after obtaining these plans.
The `drainPlanSHA256` binds the source stop and destination plans to the
selected workers' capacity generations and placement metadata.
The daemon checks readiness on the enrolled links for surviving replicas and
holds services that depend on node-bound storage, credentials, or host access.
For replicas within the disruption budget, the preview proposes destinations
using the current worker links, capacity reports, and placements. It reports a
hold when the destination candidates cannot admit the replica. A preview
without an executable wave omits `drainPlanSHA256`. The `unplannedNodes` field identifies workers that
would retain replicas without an assignment plan for the move. The dry run
leaves the deployed assignments and running replicas in place.

To execute a planned stateless drain wave, rerun the command with
`--confirm-plan <drainPlanSHA256>` in place of `--dry-run`.
The controller saves the wave before sending the source stop. Ready replicas
that remain on the source can count toward the availability floor. When the
wave completes, preview the same project again if `remainingSourceReplicas`
is greater than zero. Destination workers verify their startup plans. An
unaffected worker verifies its unchanged local placements and accepts the
new assignment generation without starting or stopping its replicas. For services with an image-trust
policy, the confirmation also binds the delegated evidence for each
destination. The controller checks that evidence before sending the stop
and reuses the saved evidence when starting destinations. It starts
destinations only after recording the authenticated source receipt. Retry the
same confirmation after an interruption using current operator credentials.
The controller resumes its saved work and publishes the new placement after
every destination succeeds.

## Roll out a workload image update

After editing a deployed project's manifest, run
`hostwright update <path> --cluster --dry-run --json` on the control Mac.
The preview uses fresh observations from the enrolled workers and shows the
replicas that fit the next wave, along with the reasons other replicas are
held. A wave must respect both `scheduling.disruption` and the stricter of the
deployed and requested `update.maxUnavailable` limits. For each eligible
replica, the worker checks the exact running instance and seals a plan using
the locally prepared replacement image. Cluster rollout supports an image
change for one stateless zero-surge service with unconfigured health checks
and probes.

Run `hostwright update <path> --cluster --confirm-plan <hash> --json` with the
digest from the preview and the same timeout and parallelism. The controller
rechecks the live budget before sending the approved wave. The worker verifies
the candidate and retires its exact predecessor before reporting the
replacement as ready. If the response is interrupted, the same digest resumes
the saved wave. If an approval expires before execution, retry its digest to
collect expiry confirmations from every targeted worker. Once they confirm
that no permit was opened, the controller releases the wave and you can run
the preview again for a new digest. After a wave completes, preview the same
manifest again to advance the remaining replicas.

## Upgrade the control Mac and workers

1. Record the current roster and check for in-flight cluster operations before
   scheduling the upgrade. Plan for an interruption of cross-Mac service
   traffic while the releases differ.
2. Upgrade the control Mac using the [verified installer](install.md). Preserve
   its role, state, and cluster credentials.
3. Upgrade workers one at a time to the same release. Preserve their state and
   enrollment. If macOS asks for Local Network access on either role, allow
   it for the verified installation in that Mac's user session.
4. Run `hostwright node show <name-or-uuid> --json` from the control Mac.
   Check `node.capacity.productVersion` and wait for `node.condition` to be
   `Ready` before placing workloads on that worker. Verify cross-Mac service
   traffic before upgrading the next worker.

A mismatched or legacy worker can still report capacity. Its roster condition
is `VersionSkew`. Existing workloads keep running locally while the worker
daemon restarts. Re-placement excludes `VersionSkew` from its outage
conditions. The link can carry retained events and scoped replica status
when the worker supports those requests. Placement, assignment requests,
remote image preparation, live replica logs, and service streams require
matching releases. Placement also requires a fresh authenticated heartbeat.

## Worker sleep and wake

Disable automatic system sleep in every power profile a worker uses. On an
enrolled worker, `hostwright doctor` reports automatic sleep when it is enabled
and identifies settings it could not read.

While a worker sleeps, missed heartbeats can change its condition to
`NotReady` or `Unknown`. The daemon resumes its scheduling loop on wake and
records `daemon.sleep_wake_resumed`. A fresh heartbeat from the current
enrolled worker can restore `Ready`. On the control Mac, use
`hostwright node show build-worker --json` to verify the condition.

For the T3 drill, record the worker's Ready condition and the running replica's
assignment, placement and resource IDs before sleeping the worker VM. Keep the
control node running and capture the worker's non-Ready status after the
configured heartbeat grace period. Wake the guest and record the wake event,
the fresh heartbeat that restores Ready, and the replica status under the
same assignment and placement. Use the same signed build on both nodes and
retain the ordered captures with the tested artifact digest.

If the control Mac is temporarily unreachable, an enrolled worker with current
credentials can restart an eligible replica from its verified local assignment.
The native Containerization helper must report the exact exited instance under
the assignment's ownership fence. The service's restart policy and budget
still apply. If a start reply is lost, the worker requires inventory evidence
of the expected successor before treating the attempt as successful.

The worker leaves running replicas in place. It holds an exited replica if it
uses mounted data or secrets, depends on a remote service, or has an open
disruption permit. Cluster Up with the Apple container CLI supports eligible
mounted workloads, but that provider cannot prove the exact init exit needed
for offline restart. Restore the link and reconcile the assignment before
attempting recovery of a held replica. A verified drain that retains a replica
preserves its original instance fence and restart history.

## Start and stop replicas across the control Mac and workers

On the control Mac, run `hostwright up <path> --cluster --dry-run --json` to
preview placement and get the `clusterPlanSHA256`. Confirm with
`hostwright up <path> --cluster --confirm-plan <hash> --json`. Dependencies
between assigned nodes wait for fresh evidence from the exact prerequisite
replica. If the result is incomplete, use the returned retry command to resume
the same plan. Cross-node dependencies on legacy `health` checks are refused.

To require a specific runtime, pass `--runtime-provider containerization` or
`--runtime-provider apple-cli` on both the preview and confirmation.
The confirmed plan pins the provider across the control Mac and workers, and
the retry command retains the option. Omitting the option uses automatic
provider selection.

To reduce replicas in a cluster project using Containerization, change
the replica counts and preview the changed manifest with `up --cluster
--dry-run`. Confirm that preview with `up --cluster --confirm-plan <sha256>`.
The operator needs both Up and removal permission for the project. Reuse
the runtime provider selection from the original deployment. If a reply is
lost, retry the same confirmation and manifest. The controller keeps the
previous capacity reservation until every participating node verifies its
assignment. Retained replicas keep their native instances. Retirement verifies
that removed instances are absent and revokes the scoped secret bindings for
retired worker replicas.

Bind mounts, `hostAccess`, and `local-file` or `env-file` secrets restrict a
service to the control Mac. Placement explanations show which of those
requirements excluded a worker, even when the manifest prefers that worker.
Resolve relative bind paths against the control-side manifest directory. A
service that uses image trust can still run on a worker. The control Mac
verifies the image and delegates the result for the confirmed worker assignment.

Preview teardown with `hostwright down <path> --cluster --dry-run --json` and
confirm with the teardown preview's own digest. Use the same manifest path for
control-side replicas. Each teardown wave waits for verified stop evidence
from the dependent replicas before stopping their prerequisites. Down stops
replicas and preserves their containers and project data.

After a confirmed cluster Stop or Down finishes, preview the retained replicas
with `hostwright start <path> --cluster --dry-run --json`. Confirm with
`hostwright start <path> --cluster --confirm-plan <hash> --json`, using the
same timeout and parallelism as the preview. Start uses the saved placements
and existing resources. If a worker disconnects during confirmation, retry the
same command to resume the saved operation. `status --cluster` reports Start
and shows which assignments have verified completion.

Once Start finishes, preview the next Stop or Down against the new assignment
generation. Confirm the new digest for each transition.

Use `hostwright restart <path> --cluster --dry-run --json` for a single
confirmation covering Stop and Start of the current replicas. The command
reports `stopping`, `starting`, or `completed`. If interrupted, rerun the
reported confirmation and options to resume the same Restart.

To remove stopped replicas, follow the [cluster removal runbook](cluster-operations.md#verify-cleanup-after-cluster-removal).
Check the provider inventory separately for retained project DNS and network resources.

## Run a one-off container in the cluster

From the control Mac, use a fresh project manifest or the manifest from a
completed cluster Up or Start. For a fresh project, Run selects an eligible
enrolled node without creating a deployed project. The selected service must be
self-contained, with no service dependencies, explicit networks, host access,
published endpoints, mounts, or delegated image trust.
Preview one service with `hostwright run <path> --cluster --service <name>
--dry-run --json`. The preview reports the selected node and confirmation hash.
Confirm that hash with the same manifest, service, and timeout.

Run requires the native Containerization provider. Services with
`secretEnv` are currently ineligible for one-off cluster runs. The daemon
reserves capacity for the single container and releases it after verifying
cleanup. The JSON response reports the container's exit code when available.
If a reply is lost, use `retryArguments` to recover the same run.
Use the Run response's `operationUUID` to find its placement and assignment
events in `hostwright cluster events --json`. The control records a successful
completion and its latency when it verifies the cleanup receipt.

## Replace stateless replicas after worker loss

Automatic replacement is off by default. A cluster administrator can enable
it with `hostwright cluster policy auto-replacement enable` and inspect it with
`hostwright cluster policy auto-replacement status`.

After the worker passes its heartbeat grace period, the controller can place a
stateless replica on an enrolled worker with current measured capacity. In a
two-node cluster, the control node can receive the replica when it has measured
capacity, the initial Up recorded the manifest path, and the project has no
existing control assignment. Replicas with storage, secrets, or host access stay
on their assigned worker. Replicas whose dependencies require the isolated
worker wait for those dependencies.

Replacement provides at-least-once placement. Two instances can run while the
source is partitioned. On reconnect, the controller verifies the replacement's
readiness and fences cleanup of the exact superseded instance. The controller
resumes saved placement and cleanup after a restart. Disabling replacement
pauses new starts. The controller can still verify and record replies for
already-dispatched starts, then finish cleanup with verified destination receipts. Run `hostwright node drain <source> --project <uuid> --replacement-plan
--json` to see destination outcomes and the source stop receipt.

## Inspect cluster replicas

Run `hostwright status --cluster --project <uuid> --json` from the control
Mac. Each record identifies the replica placement, assignment generation,
and native runtime observation when the assigned node can verify it. Use `nextReplicaOffset`
with `--from-replica` to advance. A cached observation for the same assignment
and enrolled credential keeps its original timestamp and appears as
`last-known` while the worker is disconnected. A newer authoritative inventory
that cannot verify the replica replaces the older status with `unavailable`.
Text status shows the cluster operation UUID and distinguishes unavailable
observations from the recorded assignment outcome.

The observation reports `readiness` as `native-health` when the provider
reports healthy, or `running-without-health-checks` when the replica is running
and has no configured health, startup, or readiness check. Native `health`
remains unchanged in either case. Passive status does not attest to a
configured probe's result, and rehearsal evidence requires a fresh observation.

Run `hostwright logs <service> --cluster --project <name-or-uuid> --replica 0
--tail 100 --json` to read a bounded, redacted tail from the current native
instance. With Apple `container`, Hostwright pins the runtime's creation time
and any reported start time from the initial observation through the end of the
read. It also verifies replica ownership before and after the read. A confirmed
cluster Down makes the prior workload's logs unavailable. The daemon refuses the
read when it cannot redact a declared secret exactly. Standalone `hostwright cleanup`
does not accept cluster-owned replicas, including stopped replicas on the control Mac.

For a live read, each daemon's audit identifies the assignment operation and
the exact request UUID and digest. The controller checks the operator's access
before sending the query and before releasing the tail. The worker checks its
enrolled link during the native read. Log text stays out of the audit.

Run `hostwright exec <service> --cluster --project <name-or-uuid> --replica 0
--json -- /bin/true` from the control Mac to execute a command in an enrolled
worker replica using the Apple `container` CLI provider. The command requires
execute permission for the selected project and placement. It runs without
stdin or a TTY, with a 15-second process timeout and at most 32 KiB of combined
redacted output. The daemon refuses a replica with declared secrets or an
unverified current assignment. Both daemons record the request and assignment
UUIDs and request digest. Command arguments and output stay out of the audit,
and a completed response is delivered only to the original request.

## Inspect named-volume placement

`hostwright explain placement <service>` includes the recorded volume owner
when evaluating where its workloads can run. If connected volumes are bound
to different nodes, both placement explanation and cluster Up refuse the
request with diagnostic `HW-SECURITY-001` and exit code 71.

## Cross-node endpoint planning

Cluster Up sends each worker the declared TCP service ports and their planned
replica placements. The receiving worker verifies the project, receiving node,
ports, and placements against the canonical manifest and placement map. A
cross-node preview refuses overlapping gateway ports for different services,
overlaps with local host-access bindings, and published UDP ports. Preview
also checks the helper's limit of 4,096 combined gateway and local host-access
listeners per project per node. Project gateway listeners use TCP ports
1024–65535. A cross-node preview refuses published TCP ports below 1024
unless each is the target of an ingress route. Use the ingress listener
to reach those ports. Separate ingress routes can target the same container
port on different services.

For a confirmed Up, the control daemon publishes ready replicas on the control
Mac and other workers over each enrolled worker link. Worker CoreDNS refreshes
its existing configuration with gateway addresses for those replicas and
retains its local replica records. A worker connection to a control replica
uses the same authenticated relay. The control daemon verifies the source
assignment, declared TCP port, current native instance, and owned network
before opening the service connection.
Withdrawal, expiry, or link replacement closes admission for new gateway
connections until a fresh update matches the current assignment.

Ingress on the control Mac and enrolled workers distributes connections
across remote replicas, including replicas on the same node. The helper waits
for the daemon to connect before sending the HTTP request. If a replica
doesn't connect, the daemon can try another within the same deadline. POST
retries are limited to connection failures before any request bytes are sent.

## Delegate image verification

For a project that declares `imageTrust`, verify each digest-pinned image on
the control Mac before previewing cluster Up. Prepare the exact digest on its
assigned worker with `hostwright image pull <digest-pinned-reference> --node <name>`.
Both audit trails use the preparation operation UUID and request digest. If
operator authorization changes during preparation, the worker can record its
completed pull while the controller records an unconfirmed attempt.

The control daemon sends each worker the matching verified records for its
assignment. The worker checks the image digest, policy, and operation against
the confirmed plan and verifies its local image lock before creation. It uses
the delegated material digests to check trust before activation. Keep the
public keys and trust roots on the control Mac. Missing evidence, an unsigned
image, or an exception without a passing verification blocks worker activation.

## Revoke a worker

On the control Mac, run `hostwright node remove build-worker --json` with the
worker's exact roster name or UUID. The authenticated command requires
administration permission for that worker. The result includes the worker UUID,
the new membership epoch, and the revocation operation UUID. Run
`hostwright node show build-worker --json` to read the recorded `Revoked` condition.

The control daemon fences the worker's live connection and tries to deliver a
scoped cleanup request. On receipt, the worker stops its cluster-owned replicas
and removes its cluster credentials. If cleanup cannot reach the worker, run the
reset locally through its daemon with the control Mac offline if needed.

```bash
hostwright node reset --dry-run --json
hostwright node reset --confirm-plan <sha256> --json
```

Use the plan digest returned by the dry run. If the connection drops after
remote cleanup starts, the same local confirmation resumes that reset.
Publish revocation on the control Mac with `node remove`.

## Set node labels and taints

Run these commands through the control daemon with update permission for the
target node. Use its name or UUID.

```bash
hostwright node label build-worker set pool build
hostwright node taint build-worker set dedicated no-schedule --value build
hostwright node show build-worker --json
hostwright node taint build-worker remove dedicated no-schedule
hostwright node label build-worker remove pool
```

A taint is identified by its key and effect. Setting the same key and effect
replaces the value. Use `no-schedule` or `no-execute` as the effect. The
`hostwright.io/` namespace is reserved for system labels and taints.

## Authorize worker secret delivery

Cluster secret delivery is disabled unless both daemons start with
`--cluster-secret-delivery`. Use `hostwright capabilities --json` on each node
to check the current daemon's `featureFlags["cluster.secretDelivery"]` value.
Disabling delivery still allows teardown to revoke existing bindings.

Run the policy command against the control daemon. Use the exact enrolled
worker and an existing project by name or UUID.

```bash
hostwright cluster policy secrets allow --node build-worker --project build
hostwright cluster policy secrets deny --node build-worker --project build
```

Worker delivery requires an explicit grant. An exact project rule takes
precedence over a worker-wide rule. Omitting `--project` requires a global
grant to update cluster policy. A worker-wide denial clears the worker’s
project grants as well. For the first Up of a project that has yet to be registered,
the control daemon uses a worker-wide grant.

Cluster Up places services with secret references only on eligible workers with
a grant. On confirmation, the control daemon resolves the declared references
and sends the values over the current authenticated worker session. The worker stores each value
under its exact workload generation and uses it only for that workload. Confirmed
Down, generation removal, and worker reset remove the corresponding managed
items. Runtime logs for these workloads are withheld to keep application output
from exposing delivered values.

## Back up the control store

With the daemon available, run:

```bash
hostwright state integrity --json
hostwright state backup --json
hostwright state backups --json
```

Keep the returned restorable backup ID and record the control node UUID and
CA fingerprint. A SQLite backup carries public authority and project state.
The private CA key remains in Keychain. Back up workload data separately using
the [storage backup procedure](storage.md#backup-and-restore).

## Restore with the original Keychain

Stop the exact foreground daemon and wait for it to exit. Use the
[offline state recovery runbook](local-recovery.md#stop-recover-then-restore)
to preview and confirm the selected backup. Retain both the original backup ID
and the pre-restore backup ID reported after confirmation.

A restored control store enters recovery hold. Stored join tokens and cluster
secret grants are cleared, workers require explicit reauthorization, and
uncertain dispatches are fenced. When the control daemon starts with the
original credentials, it contacts reachable workers over a read-only recovery
connection and records their accepted assignment generations. The recovery hold
remains in place during collection. Check the state report and reconcile
affected resources before admitting new work.

```sh
hostwright cluster recover status --json
hostwright cluster recover release --confirm-recovery "$RECOVERY_UUID" \
  --acknowledge-offline "$OFFLINE_WORKER_UUID"
hostwright cluster recover reauthorize --recovery "$RECOVERY_UUID" --node "$WORKER_UUID"
```

Read the recovery UUID and worker lists from the status report. Omit the
offline flag when every worker has finished inventory. Otherwise repeat the
flag once per worker with no inventory. A partially collected inventory must
finish before release. Release advances the membership epoch and keeps
every worker fenced. Reauthorize workers individually after reviewing their
completed inventory. Workers without completed inventory stay fenced.
Reauthorizing a worker leaves its secret grants cleared. Grant secret access
separately for the intended worker and project.

## Re-enroll after loss of the control CA key

Preserve the original store, backup, and public identity record. The backup
contains the public authority. Initialize a new cluster with a clean state
directory and separate daemon credentials using the
[control setup](#initialize-a-control-node) and
[local path controls](local-paths.md#state-override-precedence). Record the
new cluster UUID and CA fingerprint.

On each former worker, preview and confirm the [local reset](#revoke-a-worker)
against its old membership and wait for cleanup to finish. Issue a fresh
invitation from the replacement control, [enroll the worker](#enroll-a-worker),
and verify its new node UUID and readiness. Recreate any needed secret
delivery grants explicitly.

The replacement control can assign a project with the same name starting at
generation 1. The worker retains the old assignment records for inspection
and fences them to the retired cluster identity.

## Rehearsal scope

Tart macOS guests can exercise signed enrollment and control-plane behavior.
Tart's nested virtualization support is limited to Linux guests. The
recording-runtime rehearsal therefore provides evidence for control actions
and recovery, while Apple container behavior needs Macs that can run it.
[Tart virtualization FAQ](https://tart.run/faq/#nested-virtualization-support)

### Phase 1 control and worker rehearsal

Use two enrolled daemons with separate homes, state stores, credentials, and
listener ports. For a same-Mac rehearsal, use the loopback link and a
test-flavor worker. Keep enrollment and invitation handoff out of the capture.
Wait for the worker to report `Ready` before previewing placement.

1. Preview `hostwright up <manifest> --cluster --dry-run --json`. Check that
   `placement.replicas` contains one stateless replica on each node and that
   `nodePlans` names both nodes. Record the project UUID from `placement` and
   confirm the preview's `clusterPlanSHA256` with `up --confirm-plan`.
2. Run `hostwright status --cluster --project <project-uuid> --json` and
   verify that the operation matches the confirmed Up. Look for a fresh
   `observed` running replica on each node. Read the worker replica with
   `hostwright logs <service> --cluster --project <project-uuid> --replica <index> --json`.
   Check that the reply names the worker, placement, and Up operation. A
   test-flavor worker returns recorded lifecycle actions in its log tail.
3. Read `hostwright cluster events --node <worker-uuid> --json` until the
   retained events include the worker's assignment completion for that Up
   operation. Reuse `nextCursor` via `--cursor` so the capture shows where
   replication resumed.
4. Preview `hostwright down <manifest> --cluster --dry-run --json` and confirm
   its own digest with `down --confirm-plan`. Capture the per-node outcomes
   and run project status again. Verify that both exact replicas have fresh
   `stopped` or `exited` observations under the confirmed Down operation.
   Record container removal separately if the rehearsal requires it.
