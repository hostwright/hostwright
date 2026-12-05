# Cluster control setup and recovery

The v0.0.3 development control role runs under the macOS user that owns the
local state and Keychain. Use a CLI, daemon, and bootstrap companion from the
same installation. For a private foreground setup, use the same
[local path settings](local-paths.md) for all three.

`hostwright capabilities --json` reports Control API major 2, revision 2.3,
cluster protocol v1, and the current SQLite schema. The `multi-host.cluster`
entry is experimental and lists the evidence required for qualification.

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
