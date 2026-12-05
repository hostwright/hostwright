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
uncertain dispatches are fenced. Check the state report and reconcile affected
resources before admitting new work.

If the original CA key is lost, preserve the backup and the public identity
record. Recovering SQLite cannot recreate that key. Recovery requires a new
cluster authority and worker re-enrollment, tracked under [control recovery](https://github.com/hostwright/hostwright/issues/548).

## Rehearsal scope

Tart macOS guests can exercise signed enrollment and control-plane behavior.
Tart's nested virtualization support is limited to Linux guests. The
recording-runtime rehearsal therefore provides evidence for control actions
and recovery, while Apple container behavior needs Macs that can run it.
[Tart virtualization FAQ](https://tart.run/faq/#nested-virtualization-support)
