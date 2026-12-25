# Testing And Evidence

Current v0.0.2 policy: [ADR 0017](../design/adr-0017-focused-v002-qualification.md).
Signed downloads and the vendor tap are the release channels. Official Homebrew
acceptance and the prior timed qualification campaigns are deferred. Historical
procedures below do not add requirements to the focused five-group policy.


Hostwright separates deterministic test coverage from evidence that exercises real local systems. A report uses exactly one evidence class:

| Evidence class | What it proves | What it cannot prove |
| --- | --- | --- |
| `unit-contract` | Deterministic logic, parsing, policy, redaction, failure injection, clocks, retries, and recovery branches. | Real process, database, Keychain, Apple container, hardware, or artifact behavior. |
| `local-integration` | Real local files, subprocesses, loopback networking, SQLite connections, file locks, or Keychain operations. | Apple container mutation, hardware efficiency, signing, notarization, or installation artifacts unless those systems were exercised. |
| `live-runtime` | Real runtime behavior against uniquely named disposable Hostwright-owned resources with exact cleanup. | Unmeasured hardware efficiency, provider behavior, or distribution trust. |
| `hardware-benchmark` | Measured work on the recorded physical hardware with raw samples and exact tool versions. | Capacity guarantees, other hardware, or accelerator behavior that was not directly measured. |
| `distribution-artifact` | Actual build, checksum, SBOM/provenance, signing, notarization, install, strict upgrade, downgrade refusal, verified rollback, repair, and uninstall stages that ran. | Any stage recorded as blocked or failed. |
| `migration-upgrade` | Real forward migration, upgrade, rollback-window, backup, restore, and mixed-version behavior using retained fixtures or artifacts from supported versions. | A schema unit test alone, an invented old fixture, or a downgrade path that did not execute. |
| `security-assessment` | Threat-model checks, adversarial tests, fuzzing, static analysis, dependency review, penetration work, and remediation evidence for the reviewed boundary. | A general claim that an unreviewed component or deployment is secure. |
| `resilience-chaos` | Recovery under injected process, storage, network, timing, cancellation, and checkpoint failures with bounded convergence and exact cleanup. | Availability outside the injected fault model or a soak that did not complete. |
| `multi-host` | Behavior on the recorded physical Mac cluster, including quorum, fencing, failover, partitions, identity, upgrades, and exact cluster cleanup. | A simulated cluster, multiple processes on one Mac, or unsafe behavior during quorum loss. |
| `interop-conformance` | Results from the named upstream conformance suite and exact client/server/version matrix against real Hostwright behavior. | Compatibility with untested endpoints, versions, clients, or silently ignored fields. |
| `ux-accessibility` | Completed user workflows, API-parity checks, accessibility inspection, assistive-technology testing, and recorded platform/version scope. | Visual review alone or accessibility claims for untested workflows. |

Reports conform to `schemas/hostwright-evidence.schema.json`; production Swift models and validation live in `HostwrightCore/EvidenceModels.swift`. Status is one of `passed`, `failed`, or `blocked`; there is no skipped-success status.

`scripts/test.sh pr` runs governance and lint checks, builds the package, exercises the built tools through `scripts/integration.sh`, and runs regression tests plus six durable distribution lifecycle checks. It checks the Homebrew formula's immutable URL, artifact digest, and installed command surface. The real Ruby syntax and Homebrew style check runs nightly in the **Qualification tests** workflow, or locally with `scripts/test.sh qualification homebrew`. The Hostwright maintainer watches the scheduled **Qualification tests** runs and triages nightly failures.

The distribution, release-registry, and live-runtime shards remain available through manual dispatch and `scripts/test.sh qualification <shard>`. Both workflows retain logs and structured results. Retired historical and deferred-feature tests are governed by [ADR 0016](../design/adr-0016-release-focused-test-suite.md). `scripts/test.sh full` (also the default with no arguments) runs the full suite and documentation checks. A green PR is regression evidence. Release and live-runtime qualification require separate evidence.

Distribution tests exercise actual debug Hostwright binaries, tar archives, checksums, subprocesses, permission failures, and temporary prefixes, but remain local-integration evidence because they use dirty prebuilt assembly and no signing/notarization credentials. `hostwright-dist build` is the separate clean release-build lane. `hostwright benchmark` similarly separates scripted contracts from hardware evidence.

## Cluster Network Measurements

Run the [network measurement harness](../../scripts/qualification/cluster-network-measurement.py)
for the T2, T3, and T4 network sample. Use a client and a
[probe image](../../scripts/qualification/cluster-network-probe.Containerfile) that speak the
same measurement protocol. Build the ARM64 image from the reviewed digest-pinned Python base and stage
the same image digest on both nodes. Generate the dedicated project with
`manifest --image <name@sha256:digest> --worker-name <name>
--worker-node <uuid>`. The generated project places
the probe on the worker and a small companion on the control node so the
control daemon has a project assignment for the relay. Review and hash the
manifest. Run `deploy --network-workload` with its hash as
`--network-manifest-sha256`. The initial preview returns the project UUID.
Supply that UUID, the operation UUID, and the exact plan digest when confirming
the deployment. Save the preview and completed receipts as
`S14/deployment-preview.json` and `S14/deployment.json`.

Measure from the control Mac. On a native worker, connect directly to the
probe replica over the private routed network. For the relayed measurement,
use the project's control-side TCP gateway to that same probe. On the control
Mac, run `hostwright status "$network_manifest"` and use the active
`host-access` TCP reservation at the probe's target port. The manifest
declares the container port with a localhost port allocation.

On a T3 recording worker, use the `projectUUID` from the deployment preview
to add a `probe` entry to the worker's private `stand-in-services.json`. Set
its port to the probe's declared TCP target port. The file goes directly
under the worker's private `--node-home`. Use a regular file owned by the
worker user with mode 0600 and no other links. Replace each example UUID
with the matching project's UUID from its own preview. Include only the
services currently under test.

```json
[
  {"projectUUID":"11111111-1111-4111-8111-111111111111","service":"probe","port":8094},
  {"projectUUID":"22222222-2222-4222-8222-222222222222","service":"web","port":8080}
]
```

Each service port and each loopback destination must be unique in its map
and at least 1024. The optional `localPort` selects a different loopback
destination when the manifest already reserves that host port. The recording
worker reads up to 64 entries (16 KiB total) at startup. A missing file
authorizes no destinations. After checking the incoming stream's assignment,
source, placement, ownership and running instance, the worker can dial only
`127.0.0.1` at the approved local port or, by default, the target port. Stop the worker before replacing or
removing the map. Finish S5 cleanup before restarting a worker that holds
in-memory secrets. Restart the recording worker to load the entry and
validate the current preview before confirming the deployment.

For S10 and the CLI startup fixture, map the assigned web service to port 8080
under the scenario's project UUID. Start the pinned proof workload on the
worker VM with its loopback listener before confirming Up. The recording
worker recognizes only the proof workload's exact Python HTTP readiness
check. It sends a fixed GET to the approved loopback port and checks the
status, length and body. It never runs the manifest command on the host.
This checks the VM stand-in only. Container exec, native rollout and live
partition recovery still require separate evidence.

For inbound S4 and S14 rehearsals, the worker records the assigned NAT
network, attachments and ports in its private ledger. It creates no host
interfaces or DNS listeners. The control node owns the gateway or ingress
listener. Use automatic addressing, a control anchor with no published
services, and a worker-side target. The worker refuses outbound service DNS,
host access and network policy in this mode. A successful recording proves
neither native container networking nor the S3 outbound path. After Down,
confirm removal and check the worker ledger for leftover project resources.

Set `measurement_connections` to the number of short
connections per path (16 below). Start one copy of the probe on the VM, with
both listeners on the target port. Set `probe_exit_receipt` to a fresh path on
the VM:

```bash
measurement_connections=16
python3 scripts/qualification/cluster-network-measurement.py serve \
  --bind "127.0.0.1:$probe_port" --bind "$private_vm_ip:$probe_port" \
  --node "$probe_worker_uuid" --duration 1800 \
  --connections "$((2 * (measurement_connections + 3)))" --exit-receipt "$probe_exit_receipt"
```

Use the VM's private address as the direct endpoint and the control gateway
as the relayed endpoint. The recording worker connects to the loopback
listener. Both listeners return the same probe instance ID. Keep both listeners
reserved for the measurement harness. After all measured connections, the
process closes both listeners and writes its exit receipt. Copy it to
`S14/probe-exit.json` before teardown. The verifier checks the probe identity
and the completed connection count.

Measure both paths from the same client and retain the report with the
qualification topology, artifact SHA-256, and the approved proof and probe
manifest digests.

```bash
python3 scripts/qualification/cluster-network-measurement.py measure \
  --direct "$direct_endpoint" --relayed "$relay_endpoint" \
  --tier T3 --artifact-sha256 "$artifact_sha256" \
  --proof-manifest-sha256 "$proof_manifest_sha256" \
  --network-manifest-sha256 "$network_manifest_sha256" \
  --connections "$measurement_connections" \
  --control-node "$control_uuid" --worker-node "$probe_worker_uuid" --output measurement.json
```

The project starts the bounded probe for up to 512 connections. The client
`--duration` bounds both paths together. Each
connection has its own `--timeout`, from dial through its final response.

The JSON records round-trip latency, upload and download throughput,
acknowledged short connections per second, and the change in median latency
through the relay. Every connection must reach the same probe instance. The
report records the enrolled worker roster and the probe's configured worker UUID.
Supply `--worker-node` once for each enrolled worker. The report omits endpoint
addresses and credentials. Use `--tier loopback` without node flags for a disposable
local smoke test. v0.0.3 records results without a pass threshold.

For T4, collect the signed audit exports on the control Mac and probe worker
after measurement. On each node run
`capture-audit --tier T4 --audit-socket <absolute-local-control-socket>`
using the proof script. Save the original exports as `S14/control-audit.json`
and `S14/worker-audit.json`, with their heads in the scenario's node evidence.
Keep the dedicated probe project idle outside the harness during capture.
The verifier requires one paired, signed relay open for each latency, upload,
download and churn connection, with no extra opens in the relay window.
It rejects opens for the probe plan that begin in the direct window, even if
they finish after the relay measurements begin.

Transfers check bytes at their expected block positions. The harness publishes
a report only after both paths finish and the complete file is ready.

To measure the authenticated worker, control, and worker relay on one Mac, run
the integration test with a new report path. It compares the relay with a direct
connection to the same local probe, records the `loopback` tier, and binds the
report to the XCTest executable under test.

```bash
report_dir=$(mktemp -d)
HOSTWRIGHT_LOOPBACK_MEASUREMENT_REPORT="$report_dir/report.json" \
  swift test --jobs 4 --filter testRelayUsesExactSourceAssignmentAndClosesBothStreamsOnRevocation
```

## Passing Rules

A passing report must:

- identify the exact source commit and whether the worktree was dirty;
- record OS, architecture, hardware, memory, and relevant tool versions;
- include every command and its real exit status;
- include raw executed, passed, failed, and blocked counts;
- contain no failures or blockers;
- record cleanup as `not-required` or `succeeded`;
- use evidence from the declared class, not a fixture standing in for a higher class.

Release evidence must come from a clean checkout. A dirty report can support development diagnosis but cannot satisfy a release gate.

## Failure And Blocking Rules

- A command failure makes the report `failed` and records a redacted failure message.
- A missing executable, image, credential, signing identity, provider account, second host, permission, or other prerequisite makes the report `blocked`.
- Blocked work may not be converted to passed with a fixture, no-op implementation, conditional early return, or silently skipped test.
- Exact cleanup failure makes live-runtime, hardware, resilience-chaos, multi-host, or interoperability evidence fail even when the measured operation succeeded.
- Unit and contract tests may use scripted dependencies when a real dependency cannot deterministically produce the required failure. Their output remains `unit-contract` evidence.
- A successful unsigned archive or temp-prefix lifecycle remains `blocked` when Developer ID signing, notarization, stapling, Gatekeeper, installer, or publication stages did not run.
- Distribution cleanup must restore the explicit temporary prefix to its initial unrelated-content snapshot; an owned-file cleanup or rollback failure is not a passing lifecycle.
- Migration evidence must use an artifact or fixture produced by the recorded prior contract, exercise the real migration path, verify retained data, and prove the documented rollback window.
- Multi-host evidence must identify every physical node, prove that mutation stops without quorum, and record fencing-token behavior after recovery.
- Interoperability evidence must name the upstream suite, client, protocol version, unsupported surface, raw pass/fail counts, and exact cleanup.
- UX/accessibility evidence must name the workflow, macOS version, input method or assistive technology, observed result, and parity contract.

## Closure Evidence

Every required roadmap child, epic, and release gate declares the evidence classes it requires. Research, design, or documentation can inform an implementation issue, but cannot close it. A final issue evidence comment and a closing PR use this stable marker:

```text
<!-- hostwright-evidence-gate:v1 -->
```

The evidence comment records the exact commit, `Dirty: false`, OS, hardware, runtime and framework versions, commands, raw outcomes, failures, blockers, and cleanup. `Blocked`, `skipped`, fixture-only, mock-only, dirty, or cleanup-failed results never satisfy a required class. Intermediate PRs use `Refs #NN`; only the final verification PR can use `Closes #NN`.

Deferred issues are not implementation closures. Under [ADR 0015](../design/adr-0015-reduced-local-release.md), the committed manifest must mark an issue deferred and identify its scope decision. Its body links that decision and it closes explicitly as `not_planned`, after matching deferred children. Required parents accept completed required children and correctly deferred children. The governance workflow rejects unrecorded deferrals and implementation closure keywords for deferred issues.

## Bounded v0.0.2 Release Qualification

The [focused v0.0.2 policy](../design/adr-0017-focused-v002-qualification.md)
requires five evidence groups covering source, artifact integrity, installation,
working product, and documentation. Retain targeted regressions and one complete
source suite from trusted staging. Run one lifecycle per declared provider, the
required installation and recovery paths, and the signed CLI, Compose, and
desktop quickstarts.

The [release process](../release/RELEASE_PROCESS.md) defines the required outcomes
and the source, artifact, and cleanup bindings. Promotion publishes the accepted
signed bytes without rebuilding. Reuse results for unchanged inputs with their
original bindings and a recorded comparison.

## Cluster Proof Bundle

The test-flavor worker can report replica status and return bounded tails of
its recorded lifecycle actions. Those tails describe actions from the
recording ledger. Use the signed artifact and native workloads for live
cluster log evidence.
Keep the test-flavor worker's bootstrap manifest stateless. A confirmed worker
assignment can use `hostwright-local` named volumes inside that worker's
private node home. This exercises storage lifecycle and placement without
mounting a volume in a native guest container.

For a T2 worker sharing the control Mac, keep the worker's cluster identity
in a separate Keychain. In an isolated test account, provision and unlock
`worker.keychain-db` directly in the private worker home. Keep the home at
mode 0700 and the file at 0600 with one link, both owned by the worker.
Pass `--node-keychain` immediately after `--node-home <directory>` in
`hostwrightd --test-runtime`. The worker refuses a missing, locked, or linked
file. This option leaves the account default unchanged. It cannot be combined
with `--cluster-secret-delivery`, which has a separate recording backend.
Stop the daemon before retiring the disposable Keychain.

Before copying the test-flavor daemon into the T3 worker, pass the binary and
its approved build digest to `preflight --tier T3 --recording-worker-daemon
<path> --recording-worker-sha256 <sha256>`. The preflight verifies the
arm64 executable, recording-runtime markers, and digest without launching the
daemon. Retain the result alongside the build record for the approved commit
and check the digest again on the worker before launch. Use the same
`--recording-worker-sha256` in the shared arguments for T3 release-bound
capture, teardown, sealing, and verification. The digest becomes part of the
bundle's release binding. Keep the worker-side check with the run evidence.

The trusted release workflow requires a regular daemon at the declared
artifact path and scans all Mach-O files in the archive for recording-runtime
markers. The gate checks the archive SHA-256 against the verified release
manifest before scanning. Its JSON receipt records the artifact ID, archive
and daemon digests, number of Mach-O files checked, and findings. Starting
with v0.0.3, staging, qualification, and promotion require the receipt in
the attested inventory. They compare its archive digest to the staged ZIP
and its daemon digest to the manifest's single `bin/hostwrightd` payload
record. Trusted release verification checks that the installer carries those
same signed payload bytes.

### Verify installed handoff peers for V3-49

Use a disposable macOS account with a verified signed installation and a running
worker. Run these commands in that account. Set `prefix` to the installation root,
`runtime` to its private `run/network-helper` directory, and `daemon_pid` and
`helper_pid` to the supervised worker and its current helper child. Use absolute
paths and a private temporary build directory.

```sh
swiftc -swift-version 6 Sources/HostwrightNetworkHelperCore/NetworkHelperSecurity.swift \
  scripts/qualification/verify-handoff-peers.swift -o "$scratch/verify-handoff-peers"
"$scratch/verify-handoff-peers" "$prefix" "$runtime" "$daemon_pid" "$helper_pid"
```

The probe opens both owner-only sockets without sending requests. It checks
peer UID, PID, live code identity, executable path and on-disk signature. A
restarted helper invalidates the recorded PID. Capture the current child PID
before checking again. Swapping the PIDs or pointing at another prefix must
fail. Stop the disposable worker and verify both sockets disappear.

Record the signed archive digest with this result. Report descriptor transfer,
gateway and ingress authorization, receipt handling and queue limits separately
from the socket tests. The identity probe alone cannot prove a successful transfer.

### Verify the worker file Keychain for V3-53

Use a disposable worker session with an unlocked file Keychain named
`hostwright-worker-test.keychain-db`. The isolated fixture opens that exact
file. Run the following cases against the reviewed source and keep their output
with the source commit and worker macOS build.

```sh
HOSTWRIGHT_RUN_ISOLATED_WORKER_KEYCHAIN=1 \
HOSTWRIGHT_WORKER_TEST_KEYCHAIN="$worker_fixture_keychain" \
  swift test --filter 'ClusterWorkerSecretStagingTests/testConfirmedWorkerSecretDeliveryInIsolatedKeychain$'
```

The case exercises staging, recovery of an interrupted receipt, runtime
activation, and verified Down using the managed Keychain item. It requires
the retired binding to be absent and an unrelated managed item to survive.
For a two-replica scale-down, use a fresh disposable file with the same
name. Keep its absolute path in `worker_fixture_keychain` and restrict it to
the current user. Run this only in the isolated rehearsal account.

```sh
HOSTWRIGHT_TEST_RUNTIME=1 \
HOSTWRIGHT_RUN_ISOLATED_WORKER_KEYCHAIN=1 \
HOSTWRIGHT_WORKER_TEST_KEYCHAIN="$worker_fixture_keychain" \
  swift test --filter 'DaemonClusterRecordedMixedUpTests/testWorkerScaleDownRemovesOnlyDepartingIsolatedKeychainItems$'
```

The recording worker receives both bindings over an in-memory enrolled
link. After a lost scale-down reply, replay must preserve the retained
item and remove the departed one. Teardown must remove both. The test also
checks remote log refusal and scans the local recorder, events, diagnostics
and SQLite files for the disposable value. Delete the test Keychain after
the run. Keep this evidence separate from signed inter-Mac results.

The signed two-node S5 scenario also verifies delivery over the enrolled link
and scans captured evidence for the canary.

### Prepare the signed rehearsal candidate

Select the exact merged source commit with the proof tooling and its product
dependencies. Record the complete commit SHA, checked-in binary version, and
the successful authenticated runtime-ingredients run for that commit. Confirm
that an isolated `hostwright-release` signing runner is registered and available.
Run the authorized Trusted release stage against protected main with those
inputs and the matching `v<version>` tag value. For source revisions with the
exact-build check, validation compares the request with both checked-in
version fields before assigning work to the signing runner. The stage retains
and attests the signed artifact without publishing a release.

Record the successful stage run and attempt. From its
`hostwright-<version>-trusted-release` artifact use the exact contents of
`release/`. Copy the signed package, archive, and verification metadata together.
On the isolated release environment, run the distribution verifier against
that directory and the approved signing team. Retain the verification report
and raw package SHA-256. Use the same approved package on each clean
rehearsal and in both evidence-bundle bindings.

The [trusted stage workflow](../../.github/workflows/trusted-release.yml)
and the [runtime-ingredients workflow](../../.github/workflows/runtime-ingredients.yml)
define the source and artifact inputs.

Use the [cluster proof scenarios](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#proof-scenarios-v3-80)
for operator-run checks. `python3 scripts/qualification/cluster-proof-evidence.py
preflight --tier T3` lists the release, topology, and manifest inputs that
block a full rehearsal. Supply the main manifest file and its approved digest
plus distinct approved digests for ingress (S4), secret delivery and scale-down
(S5), rollout (S8), restart (S11), and the network probe (S14). Preflight
checks the main manifest bytes. Each separate workload is checked against its
approved digest when deployed or captured. For T2b and T3 rehearsals and
T4 live evidence, supply the exact signed artifact and digest, release directory,
signing team, control node UUID, and one or two worker UUIDs. Set
`--source-commit` to the full lowercase SHA of the approved release candidate.
The verifier checks the artifact digest and source commit against
`hostwright-dist verify-release`. Use the same source commit for capture,
sealing, and verification. The verification report also gives the Installer
receipt version and the SHA-256 of the signed `bin/hostwright` payload.
The proof runner checks the resolved control CLI against that digest before
running a probe, deployment, rolling update, or teardown. Deploy, teardown,
and removal recheck the CLI before confirming the preview and again before
accepting the receipt. If the CLI changes during a confirmed operation,
inspect the exact operation status with the verified executable before retrying.

Before allocating hosts, compute the raw file SHA-256 with
`shasum -a 256 <path>` and record it alongside the approved signed release
inputs. Once the T4 nodes are enrolled, run `preflight --tier T4 --manifest
<path> --proof-manifest-sha256 <approved-sha256>` with the exact enrolled
roster and release inputs, before starting a workload. T4 preflight
requires the manifest file and matching approved digest.
Supply the same `--proof-manifest-sha256` to all T4 capture, deployment,
teardown, sealing, and verification commands. The evidence binding carries
that digest. The script checks the manifest around deployment and teardown
commands and requires the confirmed cluster plan hash before mutation.
The S2 placement check, S3 port-conflict check, and S5 policy-refusal preview
also send a manifest digest to the authenticated daemon for byte verification.
For S3's separate conflict manifest, pass its digest in `--manifest-sha256`.

Keep the captures in a private directory with one `S1` through `S15` subdirectory
per applicable scenario. Each directory contains a `transcript.txt` and
`scenario.json`. At capture time, copy `receiptBinding` from preflight after it
verifies the release. Add the scenario's ID as `scenarioID` inside that object.
The binding records the tier, rehearsal or live mode, artifact SHA-256, release
identity, and exact control and worker UUIDs. The receipt also records an
`outcome`, `durationMilliseconds`, `checks` mapping the required check names
from preflight to attachment filenames, and `nodeEvidence` keyed by node UUID
with `stateSHA256`, `auditHeadSHA256`, and `eventCursor`. A passing capture
includes a reviewed `screen.mp4` or `screen.mov`.
S1 also requires the `observe-s1` output saved as `S1/node-readiness.json` and linked
from the readiness and version checks.

On each S1 node, run `hostwright-dist status --prefix "$install_prefix"
--output json` immediately before installing the signed candidate. After
installation, repeat the command with `--verify-payload true`. The report
checks the installed files against their recorded hashes. The proof verifier
then matches the installed CLI, daemon, and network helper hashes to the signed
release. Use the same prefix for both observations. After enrollment, name the files `<node-uuid>.before.json` and
`<node-uuid>.after.json` using that node's assigned identity. Keep those raw
status files in a private directory outside the bundle. Run
`observe-s1-installs --tier T3 --capture <private-install-capture>` with the
same release and topology arguments as `observe-s1`. Save its output as
`S1/clean-installations.json` and attach it to the `clean-installs` check.
The output keeps only the roster, candidate release, and hashes of the
installation identities, first-generation installation times, and status snapshots. Retain the recording to show
which node and prefix produced each snapshot, and pause recording for token
handoff.

Run S12 after the scenarios that need the worker to stay enrolled, including
the S14 network sample and S15 when applicable. The verifier compares the
controller timestamps to confirm S14 Down completed before S12 revocation.
The pair verifier also checks that each revocation falls within its recorded
rehearsal attempt. Complete the S2 project's
confirmed Down and removal under the original roster first. Run S12 with a
distinct disposable project that places a replica on the same worker, and
keep an unrelated workload running on that worker. This preserves the two
S2 cleanup receipts and gives S12 its own live cleanup target. For T4, use
`--runtime-provider apple-cli` in the S12 Up preview and confirmation. Start
the unrelated fixture directly through Apple Container so it has no Hostwright
ownership labels. Record both native container identifiers on the worker.

Before revocation, save the worker's `node reset --dry-run --json`
as `node-reset-preview.json`. Its target count must be positive. Keep the
workload placement stable after the preview so the plan digest stays valid.
For the native proof, run `observe-s12-inventory --project <s12-project-uuid>
--reset-worker <worker-uuid> --reset-owned-container <target-id>
--reset-unrelated-container <unrelated-id> --reset-stage before` with the same
release and topology options used to seal the bundle. Save the output as
`S12/reset-inventory-before.json`.
Run `node remove <worker> --json` on the control with a stream open and save its
output as `node-remove.json` for `credentials-revoked`. Capture the open stream
closing and a reconnect refused while presenting the revoked credential.
Prepare that reconnect observation before removal, since automatic cleanup
can clear the worker's persisted credentials. A client missing its credential
cannot produce the revoked-certificate refusal for S13. On the worker, run
`node reset --confirm-plan <sha256> --json` with the captured digest and save
`node-reset-completion.json`. Confirmation can replay a completed automatic
cleanup against that digest even after membership is cleared. Repeat the
worker inventory command with the same identifiers and `--reset-stage after`.
Save `S12/reset-inventory-after.json` and reference it from `owned-only-reset`.
The verifier checks that the two inventory captures bracket the revocation,
the owned project and original target have no remaining containers, and the
unrelated container is still running with the same start timestamp. The
capture records only the selected identities and start timestamp. For a
recording-runtime rehearsal, keep the scoped cleanup observation from that
runtime. Include the control and worker ledger evidence, then tear down
the unrelated fixture using its recorded identifier.

For S13, save separate reviewed captures as `wrong-ca-refused.txt`,
`revoked-cert-refused.txt`, `replayed-token-refused.txt`, and
`unlisted-ip-refused.txt`. Record the refusal and the observed cause in each
capture. Pause recording during credential handling and keep token and
certificate material out of the bundle. Save the control daemon's
`hostwright node list --json` output as `roster-before.json` and
`roster-after.json` around the refusal checks after the S12 revocation.
Keep that worker revoked until both snapshots are captured. The verifier
requires the same roster authorization state and the same worker and
revocation timestamp as the S12 removal receipt. The operator reviews the
cause of each refusal against the transcript and recording.

#### Interrupted DNS publication during teardown

A worker gateway refresh can reach the network helper before the controller
commits its DNS record. Keep the operation journal and helper state together.
Replay the same confirmed command after checking the node outcomes. The
controller checks which interrupted refresh owns the active helper generation.
An exact replay keeps that fence. A withdrawal advances from the active
generation even if the saved SQLite records already show the service absent.
An unknown fence, a broken sequence of receipts or quarantined helper state
requires investigation. Preserve the state for diagnosis and keep the
teardown receipt incomplete.

#### Reset after a recorded Down

If a recording worker was revoked after Down, keep its original home,
assignment journal and reset confirmation together. The stopped replica can
carry the Down fence while the ownership record retains the Up fence. Reset
accepts that difference only for an already stopped recording with the same
owner and a verified successor Down containing the exact successful stop.
A running replica or an unrelated fence still blocks cleanup. Preserve the
receipts on failure. Do not edit the recording ledger to force a match.

#### T3 worker gateway for S2 and S3

In the dedicated VM, use the recording worker with a private IPv4 cluster
bind address. Obtain the project UUID from preview. In the private node
home, create both maps with mode 0600 before starting the worker. Replace
the example UUID throughout. Keep the daemon bootstrap manifest separate
from the four-service manifest submitted to control.

Use `stand-in-services.json` for worker destinations. Run the pinned proof
workload on loopback ports 8080 and 18083 with the respective web and queue
challenges. The queue keeps service port 8083 and its original manifest
reservation. Starting a stand-in on that reserved port would block Up.

```json
[
  {"projectUUID":"11111111-1111-4111-8111-111111111111","service":"web","port":8080},
  {"projectUUID":"11111111-1111-4111-8111-111111111111","service":"queue","port":8083,"localPort":18083}
]
```

Use `stand-in-gateway.json` for the two control destinations.

```json
[
  {"projectUUID":"11111111-1111-4111-8111-111111111111","service":"api","port":8081},
  {"projectUUID":"11111111-1111-4111-8111-111111111111","service":"db","port":8082}
]
```

For a three-node relay rehearsal, add `destinationNodeUUID` to each outbound
row for a service placed on another worker. Use that worker's enrolled UUID.
Omitting the field pins the service to control. All replicas of a service
must be on the pinned remote node. The source opens its stream to control,
which relays it to the destination worker. Inbound rows reject this field.
This test runtime exercise alone cannot establish physical S15 evidence.

The gateway permits up to eight TCP ports for one project. It checks port
availability at startup. A listener opens only after verified Up and a fresh
control readiness grant. The socket is bound to the VM address on `lo0`
and accepts only the VM itself. Use a dedicated guest with no unrelated
local users. Each port serves one probe at a time. Run the probes serially.
A loopback-only T2 address cannot qualify an S3 receipt.

The worker writes `stand-in-ready.hosts` for CoreDNS. In the guest, run the
approved Darwin CoreDNS build with the following Corefile, replacing the
path with the absolute path inside the VM. Wait for the worker to create
the file first. Run the resolver only for the lifetime of this worker.

```text
.:15953 {
    bind 127.0.0.1
    hosts /absolute/node-home/stand-in-ready.hosts {
        ttl 1
        reload 200ms
        no_reverse
    }
}
```

Use this resolver for the VM probe processes. Verify both `dig @127.0.0.1
-p 15953 +short api A` and the corresponding `db` query return the private
VM address. Check that the probe processes resolve both short names through
that resolver before the NAT drill. The worker never edits system DNS.
A DNS lookup alone cannot prove service traffic. Keep the probe hostnames
unchanged. On withdrawal check both DNS answers disappear and the listener
ports close. Stop the disposable resolver and stand-ins, restore the VM's
resolver settings and retire the maps before reusing the guest. Native T4
uses its installed helper and project DNS without either recording map.

#### Service probes

For S3's server-first path, run the proof image with `--server-first` and a
fresh, nonsecret `HOSTWRIGHT_PROOF_CHALLENGE` at the control-side `db` service.
From the placed worker workload, run the same Python script with
`--probe-server-first db --port <service-port>` and the same challenge. The
probe reads the greeting before sending any data, verifies a fresh nonce echo,
and prints a JSON record with the service name, resolved peer, nonce and
capture times. Before probing, refresh the S2 placement observation with
`observe-s2`. Copy the original S2 `deployment-preview.json` and
`deployment.json` into `S3/` without editing them. The bundle verifier requires
both files to match their S2 copies byte for byte. Put the refreshed
`deployment-observation.json` in `S3/` with the probe output in
`S3/server-first.json`. Link that output from the `server-first` check.

From the worker-side `web` replica, run the proof workload script with
`--probe-http api --port 8081` and the challenge configured on `api`. Save
the JSON as `S3/worker-to-api.json` and link it from the `service-dns` check.
From the control-side `web` replica, run `--probe-http queue --port 8083`
with the challenge configured on `queue`. Save that JSON as
`S3/control-to-queue.json`. Capture both invocations, the server-first
invocation, and the direct-path checks in the S3 recording.

On the web worker, use `observe-s3-nat --capture <capture-root>
--nat-worker <web-worker-uuid> --nat-control-address <private-control-ip>
--nat-port <test-port>` with the same release and topology inputs. Use a
disposable TCP listener on the control Mac, reachable only from the rehearsal
worker before applying the test policy. Transfer the signed release and
private S2 capture before the test. Verify the clocks on both Macs.
Run with `--nat-stage baseline` to confirm direct TCP reachability and save
`S3/nat-baseline.json`. Block new direct worker connections using the reviewed
rehearsal policy while preserving the enrolled link. Run with
`--nat-stage before-probes` and save `S3/nat-before-probes.json`. Keep the block
active through the three service probes. Repeat the direct check with
`--nat-stage after-probes` and link `S3/nat-after-probes.json` from
`worker-service-through-nat`. Use the same IP and TCP port in all three
checks. The verifier requires direct reachability before the block and
direct refusal or timeout on each side of the successful service probes.
The worker's API and database probes must reach the same project IPv4
gateway on distinct TCP ports. The gateway address must differ from the
control Mac's direct IP, including when represented as IPv4-mapped IPv6.
The control-side queue probe uses the control node's own gateway.
Retain the policy change and restoration in the private rehearsal record.

On Proof Day, use `capture-audit --tier T4 --audit-socket <absolute-local-control-socket>`
on the control Mac and the web worker. Save their original exports as
`S3/control-audit.json` and `S3/web-worker-audit.json`. If queue runs on
another worker, capture `S3/queue-worker-audit.json` there. Record each
node's audit head in the scenario receipt. The verifier matches distinct
signed opens to the two worker-to-control probes and the control-to-queue probe.

For the S3 port-conflict check, keep `api` and `db` on the control node and
set their published TCP mappings to the same container target port in a
separate copy of the manifest. Keep their host ports distinct. Run
`observe-s3-conflict --capture <capture-root> --manifest <conflicting-manifest>
--manifest-sha256 <sha256>` with the same release and topology inputs. The
observer runs a cluster Up dry run and requires `HW-DAEMON-103` naming both
services, the web worker, and the shared gateway port. Save the observation as
`S3/port-conflict.json` and link it from `port-conflict-refused`. Keep the
original manifest for deployment and teardown.

For S4, place one ingress target replica on an enrolled worker and one
`control-anchor` replica on the control Mac. Attach both to the same declared
project network. Run the anchor as a long-lived command such as `/bin/sleep`
with no exposed ports. Route HTTP and WebSocket from the control Mac's ingress
listener to the worker service. Configure the worker with a fresh, nonsecret
64-digit lowercase hex challenge. The
[proof workload](../../scripts/qualification/cluster-proof-workload.py)
also serves S3 and S10. Build it using the
[Containerfile](../../scripts/qualification/cluster-proof-workload.Containerfile)
with `scripts/qualification` as the build context and a digest-pinned Python
base image as `PROOF_BASE`. Render the dedicated ingress manifest with the
resulting immutable image reference and the enrolled node names:

```bash
HOSTWRIGHT_PROOF_CHALLENGE="$ingress_challenge" \
  python3 scripts/qualification/cluster-proof-workload.py --render-ingress-manifest \
  --image "$proof_workload_image" --control-name "$control_name" --worker-name "$worker_name" \
  --ingress-host proof.example --ingress-port 18080 > proof-s4.json
```

Review and hash `proof-s4.json`. Pass the approved digest as
`--ingress-manifest-sha256` to the proof runner throughout the run, including
when sealing and verifying. Run `deploy --ingress-workload --manifest proof-s4.json`.
Save the preview as `S4/deployment-preview.json` and confirm with its project UUID,
operation UUID, and plan digest. Save the completed receipt as
`S4/deployment.json`.

Use the rendered route hostname and TCP listener port for the S4 probes. The
worker serves `/readyz` for a health check before measurement. On T3, run
the proof workload as a VM host process on `127.0.0.1:8080`, authorize the
exact service and project in the recording worker's stand-in map, and use the
VM host process in place of a declared worker container readiness probe.

For S4, `GET /proof-http?nonce=<nonce>` returns the challenge, a newline, and
the request's 32-digit lowercase hex nonce as the complete HTTP 200 body.
`GET /proof-ws?nonce=<nonce>` upgrades and immediately sends the same format
in one text frame. Serve these responses only from that workload. Run
`observe-s4 --project <project-uuid>
--ingress-host <route-host> --ingress-port <control-listener-port>
--ingress-challenge <challenge>` on the control Mac with the same release and
topology arguments as preflight. Save the output as
`S4/ingress-observation.json` and reference it from both S4 checks. The probe
uses the control Mac's IPv4 loopback address and the configured route Host
header. It verifies the WebSocket upgrade and both nonce-bound responses.
Fresh status observations must bracket the probes and identify the same
running native worker replica, allowing up to one second of worker clock skew.
Include the control and observed worker in `nodeEvidence`.
S4 compares each native instance across the two observations. For Apple
`container`, the daemon reports the ownership-checked managed name plus its
creation and start timestamps. A name alone cannot distinguish a restart.
Both timestamps must be present, ordered, and unchanged. The T3 recording
worker still requires its runtime UUID. Older status pages without either
form of identity cannot establish continuity.

For T4, capture both audit exports immediately after the probes. On each Mac
run `capture-audit --tier T4 --audit-socket <absolute-local-control-socket>`
through the proof runner. Save the outputs as `S4/control-audit.json` and
`S4/worker-audit.json`. Set each node's audit-head digest in `nodeEvidence`
from its export. The verifier checks each signed chain and matches a distinct
worker-link open during each probe window. The two opens must identify the
worker plan from the ingress deployment.

After capturing S4, run `teardown --ingress-workload --capture <capture-root>`
against the original pinned manifest and project. Preview first, then confirm
with the returned operation UUID and plan digest. Save the completed receipt as
`S4/teardown.json`. Repeat with `remove --ingress-workload --capture <capture-root>`
and save `S4/removal.json`. The verifier requires both nodes to complete cleanup
and both probe observations to fall between the confirmed Up and Down.

For S5, approve the exact two-replica and reduced manifests before deploying.
For live T4, select `--runtime-provider containerization` for the initial Up,
scale-down, and initial denial. The retirement path checks Containerization
ownership and the exact native instance identity.

For T3, start the digest-pinned recording worker with
`--cluster-secret-delivery`. Use disposable rehearsal values and keep that
worker process running through the S5 cleanup. Delivered values live in its
process memory and are lost on restart. The worker verifies the exact
ownership and instance identity in its rehearsal ledger before stopping or
removing a replica.
Supply the raw digests as `--secret-manifest-sha256` and
`--secret-scale-down-manifest-sha256` to capture, sealing, verification, and
rehearsal-pair verification. Run `observe-s5-denial --manifest <secret-manifest>
--manifest-sha256 <approved-s5-sha256>` with those pins and the same release
and topology options as sealing, before granting the worker secret access. Save the output as
`S5/secret-denial.json` and reference it for `deny-before-grant`. The command
requires the policy refusal from a dry run of the pinned manifest and binds it
to the project that will receive the grant. It checks the signed CLI digest
before planning, before the dry run, and after capturing the refusal.

For a fresh project, use a worker-wide grant on the dedicated rehearsal worker
to complete the initial confirmed Up. Withdraw that bootstrap grant and grant
access to the now-registered project before scaling down. Save the JSON from
`hostwright cluster policy secrets allow --node <worker> --project <project> --json`
as `S5/secret-grant.json`. Use one disposable randomly generated canary for
the scenario and both node scans. Capture the two running replicas first.
Synchronize the clocks, then collect and scan the surfaces on each node
while both replicas and their original secret bindings are still active.
Collect the scenario's actual logs, exported events, and diagnostics in a private local directory as
`logs.txt`, `events.jsonl`, and `diagnostics.txt`. Save a SQLite snapshot as
`state.sqlite3`. If copying the database files after the daemon has stopped,
include its WAL and rollback journal when present as `state.sqlite3-wal` and
`state.sqlite3-journal`. Keep these raw inputs outside the proof capture
directory.

On the T3 recording worker with secret delivery enabled, run
`hostwright diagnostics --bundle "$NODE_HOME/diagnostics.txt"` with the
absolute private directory passed to `--node-home`. The worker writes only
this new owner-only file. Move it into the private scan directory before
another capture. An existing file or symlink causes the export to fail.

Run `cluster-proof-evidence.py scan-s5` with the same release and topology
options as sealing, plus `--surface-dir <local-directory>`,
`--scan-node <this-node-uuid>`, and `--scan-project <project-uuid>`. Enter the
canary at the hidden prompt. Save the successful outputs as
`S5/control-redaction.json` and `S5/worker-redaction.json`. Reference
`control-redaction.json` for `redacted-surfaces`. The reports contain file
sizes, SHA-256 digests, and the local scan window. The verifier checks the
windows against the worker's pre-scale-down observation and revocation event.
Leave at least one second between the observed readiness and the control scan,
and between the end of the control scan and scale-down, to cover clock skew.
Finish both scans before confirming scale-down. The scanner rejects files
containing the canary in plain text, base64, or UTF-16.

Run the S5 project with two replicas on the granted worker, passing the
initial `--manifest-sha256` in both Up preview and confirmation. Save the full
`hostwright status --cluster --project <project-uuid> --json` result before
and after reducing the replica count as `secret-status-before.json` and
`secret-status-after.json`. Pass the reduced `--manifest-sha256` on the
scale-down preview and confirmation. Save the confirmed JSON response as
`secret-scale-down.json` and reference it for
`removed-on-scale-down`. Capture a local `hostwright cluster events --output json`
page on the worker as `secret-worker-events.json` for
`delivered-after-grant`. Include both delivery events for the original
operation and the revocation event for the scale-down operation. The verifier
checks the project operations and worker, counts one delivery of the same
canary name for each original worker replica, and requires exactly one later
revocation per retired worker replica in the forward ledger page. Keep the
entire sequence on the page with distinct event IDs. The verifier also checks
that the original peer is still running and that the replica count fell.

After capturing S5, run `teardown --secret-workload --capture <capture-root>`
against the **reduced** manifest and the same project and proof binding.
Review and confirm the reported operation UUID and plan digest. Save the
completed result as `S5/teardown.json`. Run
`remove --secret-workload --capture <capture-root>` against the same reduced
manifest and save the completed result as `S5/removal.json`. Both commands
bind the cleanup to the saved scale-down result and the exact reduced digest.
Finish S5 cleanup before revoking the worker in S12.

Stage the approved OCI layouts together before the first native
Containerization helper startup, including any dry run. Do this on the T3
control Mac for S8 and on both Macs for T4. Apple Container CLI image
storage is separate. Use the
`hostwright-runtime-conformance` qualification binary built from the
reviewed release source, with the node's private helper configuration.
The configuration must identify a fresh Containerization data root whose
parent is owned by the node user and has mode `0700`. Retain this seed
receipt before starting the helper.

The image-set JSON has `schemaVersion: 1` and an `images` array. For each
layout, record its absolute `layout` path, the `layoutDigest` from
`oci_tree_digest` in `scripts/qualification/sdk_qualification_observer.py`,
the digest-pinned `reference`, and the Linux ARM64 `variantDigest`. Include
`descriptorDigest` when the approved binding requires a specific index
digest. Approve the SHA-256 of the whole image-set file before importing it.

```sh
hostwright-runtime-conformance sdk-seed \
  --config "$helper_config" --config-sha256 "$helper_config_sha256" \
  --image-set "$image_set" --image-set-sha256 "$image_set_sha256" > "$seed_receipt"
```

The tool validates every layout and imports them into a private staging
directory. It publishes the new data root only after all image references
and platform digests match. Include both S8 rollout versions and every
other image needed by that helper, including both S6 trust cases on T4.
Check the returned image references and variant digests against the approved
image set before starting the daemon. If the helper already initialized the
data root, prepare a fresh disposable installation. Never overwrite an
existing store to make the seed command pass.

### Transfer native proof inputs and bind the live roster

Run the following from the reviewed checkout. Use the approved SHA-256 of
the rehearsal input directory's `SHA256SUMS`. The supplemental archive carries
the baseline, rollout and network OCI archives plus the proof tools from
this checkout. It excludes the recording worker. Record the printed digest
independently before transferring the archive alongside the signed release,
manifest directory and S6 trust fixtures. Keep these files private.

```sh
python3 scripts/qualification/proof_staging.py pack \
  --inputs "$rehearsal_inputs" --inputs-sha256 "$input_inventory_sha256" \
  --output extra.tar
```

On the destination, verify the archive against that recorded digest before
extracting it into a fresh private directory. Verify the extracted checksums.
Import the OCI images separately for Apple Container when needed. This
archive does not initialize the native SDK store.

After enrollment, use the actual node UUIDs from the roster. Supply the
reviewed digests of the source manifest `SHA256SUMS`, trust `SHA256SUMS`
and original `binding.json`. The source contains `manifest-index/` and
`binding.json` with the previous control and worker UUIDs under `nodes`
and scenario file names and digests under `pins`. Use the final location
of the trust directory on the Mac running the proof.

```sh
printf '%s  extra.tar\n' "$archive_sha256" | shasum -a 256 -c - || exit 1
tar xf extra.tar || exit 1
shasum -a 256 -c extra.sha256 || exit 1
python3 scripts/qualification/proof_staging.py bind \
  --source "$manifest_directory" --trust "$trust_directory" \
  --manifest-sha256 "$manifest_inventory_sha256" --trust-sha256 "$trust_inventory_sha256" \
  --binding-sha256 "$binding_sha256" --control "$control_uuid" --worker "$worker_uuid" \
  --output bound-t4
```

Check the returned digest of `bound-t4/SHA256SUMS` and review the new S14
probe argument, both S6 trust paths and the unchanged workload pins.
Approve the exact bytes before using `bound-t4/approved-index.json` and
`bound-t4/manifest-index/` for T4 preflight. The tool refuses an existing
output directory. Neither staging nor preflight counts as live evidence.

### S6 image trust

For S6, use one service and the same image trust policy for both digests. Pin
the platform-specific image manifest in each case and pre-stage both images
on the worker. On T4, use `--runtime-provider containerization` for the signed
Up preview and confirmation. The unsigned denial capture selects the same
provider. The Containerization observation reports the native workload's
platform manifest digest, which the verifier matches to the trust receipt.
Keep the authority material on control. On control, run
`registry referrers fetch <registry> --repository <name> --subject <signed-digest>
--json` to cache the complete graph. If the registry redirects blob downloads
to another origin, stage the config and layer blobs in a private directory
you own (mode 0700). Name each regular file with the hexadecimal digest
without the algorithm prefix. Add `--blob-directory <absolute-path>` to
the fetch command. Discovery and manifests still come from the registry.
Missing files or mismatched sizes or digests stop the fetch. Staging does
not replace signature verification.

Use the resulting discovery UUID with
`registry trust verify <discovery-uuid> --manifest <signed-manifest>
--subject-manifest <raw-oci-manifest> --cosign <absolute-cosign-path>
--service <service> --json`. The raw OCI manifest bytes must hash to the
signed image digest. Save the full successful result as `signed-trust.json`
with its discovery and operation IDs, evidence graph digest, threshold, and
matched authority IDs. Confirm the signed deployment places the service on
the intended worker. Save `status --cluster --project <uuid> --json`
as `signed-worker-status.json` while the signed replica is running. On its
worker, save the normalized `hostwright inspect <service> --manifest <path>
--output json` result as `worker-image.json`. Use that file for
`signed-worker-image`. The verifier matches the image digest, placement UUID,
and native instance UUID across the trust and runtime evidence.

For a T3 recording worker only, use the flagged daemon to read the running
placement from its private ledger. Save the output of
`hostwrightd --test-runtime --node-home <absolute-path> --inspect-recorded-placement <placement-uuid>`
as `worker-image.json`. The placement UUID comes from the running worker
replica in cluster status. The recording reports the digest pinned at creation
under `hostwright-test-recording-v1`. It cannot establish which image a native
runtime executed. T4 rejects this provider and requires native inspection.

On the control Mac, save `registry trust status <unsigned-manifest> --service
<service> --json` as `unsigned-trust.json`. Use the same project and service
names as in the signed manifest. The other digest must be unverified or fall
below the signature threshold, with no active trust exception. Target the
same worker in both manifests. Before deploying the signed image, run
`observe-s6-denial --manifest <unsigned-manifest> --manifest-sha256 <sha256>`
with the same release and topology options as sealing. Save its output as
`S6/unsigned-denial.json` for `unsigned-refused`. The authenticated control
preview must refuse the exact unsigned digest and name the same project,
service, policy and worker as the signed deployment. Keep the evidence that
trust files stayed on the control Mac in a reviewed attachment for
`control-only-trust`.

For S7, save `hostwright logs <service> --cluster --project <project-uuid>
--replica <index> --tail <count> --json` as `replica-logs.json`. Save the
control daemon's retained `hostwright cluster events --node <worker-uuid>
--json` page containing that assignment's acceptance event as
`worker-events.json`. Run `capture-audit --tier <tier> --audit-socket
<absolute-local-control-socket>` through the proof runner on the control and
worker and save their outputs as `control-audit.json` and `worker-audit.json`.
Use the installed operator CLI on each node. The default capture path calls
`hostwright audit export` and checks the socket against that node's local
configuration. Each page requires audit read access. The CLI verifies the
complete signed snapshot before writing any bytes. If the snapshot expires,
discard the partial result and start a fresh export. Only designated audit
attachments have a 32 MiB limit. Other text retains its 4 MiB limit.
Set the logs, events, and correlated audit check
references to `replica-logs.json`, `worker-events.json`, and `control-audit.json`,
respectively. Run `hostwright exec <service> --cluster --project <project-uuid>
--replica <index> --json -- /bin/true` from the control Mac against the same
worker placement. Use a replica without declared secrets. For signed Proof
Day use the Apple `container` CLI provider. The recording rehearsal supports
only this fixed command and records it on the addressed worker.

Save the exec CLI result as `worker-exec-result.json` in a private raw capture
directory alongside a copy of `replica-logs.json`. Run
`python3 scripts/qualification/cluster-proof-evidence.py assemble-s7-exec
--tier T3 --capture <raw-s7-directory>` with the same release binding arguments
as the bundle verifier. Save its output as `S7/worker-exec.json`. It checks that
both results name the same enrolled worker, placement, project, and assignment.
It requires a distinct exec request ID and a successful, empty command result.
Reference the assembled file from `worker-exec`. Both audit exports must
carry distinct exec and log request UUIDs on the same assignment operation,
placement, and plan. For exec the control export must record
`cluster.exec.issued` and `cluster.exec.succeeded`, and the worker export must
record `cluster.exec.accepted` and `cluster.exec.succeeded`, with matching
payload and plan digests. The worker event's retained payload must name the
same worker and assignment, and its cursor and event reference must match
the event digest.

Keep the audit exports in their original byte format. Rehearsal, sealing and
bundle verification check each chain with `hostwright-dist verify-audit-export`
before accepting the audit evidence. That command verifies signatures,
retention checkpoints and the chain head offline using the public keys in the
export. The proof verifier compares the verified head with the scenario receipt.
Verify audit signatures with Hostwright before capture.

For S8, use a fresh project with two `web` replicas on distinct nodes.
Prepare the baseline and desired manifests with identical settings and
different digest-pinned image references. Verify both Linux ARM64 manifests
in the reviewed OCI archives. Use their exact digest-pinned references from
the SDK seed receipt. Apple Container may wrap a platform manifest in a
local index. Substituting that index digest can cause an image lookup failure
even when the Apple Container CLI lists the image.
Set a topology spread rule with `topologyKey: hostwright.io/node`,
`maxSkew: 1` and `whenUnsatisfiable: do-not-schedule`. Check that both
enrolled node names match any required affinity terms in both manifests.
Configure an exec readiness probe that tests the workload inside each
container. Set `scheduling.disruption.minAvailable: 1` for the service
and configure rolling update with `maxSurge: 0` and `maxUnavailable: 1`.
Every wave preview reports its effective `minimumAvailable` floor. The
verifier checks that all in-wave observations meet that floor.
Pass the approved baseline manifest digest as
`--rollout-base-manifest-sha256` with the shared release and topology options.
Use `deploy --rollout-workload --manifest "$s8_base_manifest"` for both the
preview and confirmation. The preview must place the two `web` replicas on
distinct enrolled nodes before the command will confirm Up. The preview and
completion carry the baseline digest. Both T3 and T4 select Containerization.
Omit the separate `entrypoint` override. Use the same complete command
on both revisions so the native helper receives the executable and its arguments.

```yaml
command: ["python3", "-B", "/opt/hostwright-proof/cluster-proof-workload.py", "--bind", "0.0.0.0", "--port", "8080"]
```

On T3 only, put a file named `recording-rollout-images.json` under the
recording worker's private node home before starting it. Use mode 0600
and a JSON array of two distinct strings, each the full
`hostwright-proof-workload@sha256:<digest>` reference from one of the
verified ARM64 image archives. The worker uses these pins for simulated
image lookup. After preview, add the assigned project's `web` port 8080
to `stand-in-services.json`. Restart the recording worker to load the map
and repeat preview before confirming. Run the proof HTTP server on the
mapped loopback port through the last wave and teardown.

The test worker sends framed helper requests to an in-process recorder.
It persists instance IDs and ownership across restarts. Its readiness
check makes a fixed HTTP request to the stand-in. It never runs a container
or executes a supplied probe command. Treat the recorded worker revision
and probe as rehearsal evidence only. T4 requires native execution on both Macs.

Keep the same
S8 baseline pin across capture, bundle verification, and both rehearsals.
Save the deploy preview, completed deploy receipt, and baseline project
status as `deployment-preview.json`, `deployment-completed.json`, and
`before.json` in a raw capture directory outside the evidence bundle.
Preview the desired manifest with `hostwright update "$rollout_manifest"
--cluster --parallelism 1 --dry-run --json` and review its single-replica
wave. Pass the approved `confirmationPlanSHA256`, the SHA-256 of the reviewed
rollout manifest, and the same release and topology arguments used to deploy.
Capture verifies the release and checks the captured deployment against it.
It rechecks the live preview, installed CLI, and rollout manifest before
confirming the wave. It then saves up to 256 in-flight status samples, the
post-wave status, both CLI receipts, and the approved raw rollout manifest
digest. Both wave captures must carry the same rollout manifest digest.

```sh
python3 scripts/qualification/cluster-proof-evidence.py capture-s8-wave \
  --tier T3 --capture "$raw_s8" --manifest "$rollout_manifest" \
  --manifest-sha256 "$rollout_manifest_sha256" --confirm-plan "$wave_1_approval" \
  --control-node "$control_uuid" --worker-node "$worker_uuid" \
  --artifact "$artifact" --artifact-sha256 "$artifact_sha256" --release-dir "$release_dir" \
  --team-id "$team_id" --source-commit "$source_commit" \
  --proof-manifest-sha256 "$proof_manifest_sha256" \
  --restart-manifest-sha256 "$restart_manifest_sha256" \
  --rollout-base-manifest-sha256 "$s8_base_manifest_sha256" > "$raw_s8/wave-1.json"
```

If confirmation exits 72, capture fails without emitting a successful wave.
A held wave has a pending placement. Keep its preview and approval, inspect
the project status and the surviving replica, and resolve the hold before
continuing. An approval that expired before execution requires a fresh
preview and review. An unmatched receipt cannot establish either outcome.
Do not infer a stopped predecessor from a failed command or replace missing
in-flight samples with later status reads.

Preview again for the second wave and use its approval and `wave-2.json`.
After both confirmations, preview the same desired manifest again and save
the result as `final-preview.json`. If capture exits after submitting the
confirmation, inspect the project's current status and wave result before
running another wave. Use `teardown --rollout-workload --capture <s8-raw-directory>` with the same
baseline manifest and pin to preview and confirm Down for the S8 project.
Save the completed Down receipt as `teardown.json` in the raw S8 directory.
Run `remove --rollout-workload --capture "$raw_s8" --manifest "$s8_base_manifest"
--project <s8-project>` with the same release binding. Review and confirm its
own operation and plan. This also allows cleanup after an interrupted wave
when the original deployment and Down are both complete. Copy the confirmed
receipts into `S8/teardown.json` and `S8/removal.json` in the proof capture.
Live proof and paired rehearsals require both.

Include ledger evidence for both assigned nodes in `S8/scenario.json`,
reference `rollout-observation.json` from both S8 checks, and copy
`scenario.json` into the raw capture directory. Assemble the attachment
from those captured files using the tier from the deployment receipt.

```sh
python3 scripts/qualification/cluster-proof-evidence.py assemble-s8 \
  --tier T3 --capture "$raw_s8" > "$capture_root/S8/rollout-observation.json"
```

The assembler validates the receipts and observations offline. Sealing
still verifies the signed release and the complete evidence bundle.
Each wave needs a sample showing the original target stopped, and every
sample needs a fresh healthy observation of the untouched replica. After
each wave, both replicas must be healthy with only the approved target
replaced. The final preview must report `unchanged` with no held or planned
replicas for the same desired digest. Retain the screen recording and transcript for review of the
sampling interval and workload availability between samples.

For a control-plus-worker run, pin one web replica to each node and verify the
placement in the deployment preview. A run with two enrolled workers can place
one web replica on each worker. Record both confirmed waves and their native
observations on the topology being qualified.

For live S9 and S10, use the built-in local storage provider and a named
volume mounted beneath `/var/lib/` on the queue, for example
`/var/lib/hostwright-proof`. The native helper checks the project,
workload, target, access mode and attached directory before starting the VM.
A host bind path cannot substitute for this volume. Keep the same volume and
queue instance through the drill. An older helper that cannot perform a
volume-backed create must refuse the operation. Check the worker installation
before proceeding if that happens.

For S10 on Containerization, use the image's verified default process or
supply the complete executable and argument list in `command`. A separate
`entrypoint` override is unsupported. Pin the resulting manifest before
previewing the deployment.

For S10, start with one `web` replica and one stateful `queue` replica on the
worker under test. Use a digest-pinned manifest with a new nonsecret HTTP
challenge for each rehearsal. Keep the queue on the source with a named
volume. Allow web to run on both the source and the planned destination.
The control Mac can serve as the destination when it has measured capacity
and a compatible runtime. A separate enrolled worker can also serve as the
destination. Confirm the initial Up preview places both replicas on the
source and record its approved manifest digest. Record the cluster's automatic
replacement setting, enable it with `hostwright cluster policy auto-replacement
enable` for the scenario, and restore the original setting after teardown.
When the T3 control Mac hosts the replacement using Apple Container CLI,
preserve its managed name and both lifetime timestamps. They must match
while the source is Unknown and after recovery. The queue and original
web instance on the source still require runtime UUIDs. Use Containerization
on T4 to capture runtime UUIDs on both Macs.

From the control Mac, run `observe-s10 --project <project-uuid>
--partition-worker <worker-uuid> --partition-stage <stage>` with the same
release and topology arguments as preflight. Collect the four stages in order:

- `before` while the source is Ready, in `S10/partition-before.json`.
- `not-ready` after link isolation, in `S10/partition-not-ready.json`.
- `unknown` while isolation is still in effect and the replacement is running,
  in `S10/partition-unknown.json`.
- `recovered` after the source reconnects and the controller verifies the stop,
  in `S10/partition-recovered.json`. This capture also reads the stop receipt
  through `node drain --replacement-plan --json`.

Reference `partition-unknown.json` for both `not-ready-then-unknown` and
`stateless-replaced`. The control roster must report the expected source
condition around each status read. The destination must already be running the
new web instance while the source is Unknown. Assignment generations are
per node. During isolation, status reports the queue as unreachable at its
original placement and generation. After recovery, the queue must be observed
at the same placement and native instance under the next source generation.
The web replacement must keep its own generation across those two reads.
Reference `partition-recovered.json` from `superseded-stopped`. The stop receipt
must name the same project, source and replacement operation, and record the
original generation, verified successor fence and stop plan digest. While the
link is still blocked, run `observe-s10-traffic` on the source worker after the
`unknown` capture and before starting recovery. Supply the same release and
topology arguments, `--project`, `--partition-worker`, the web instance UUID
from the baseline as `--source-instance`, and that instance's local private
IPv4 address and direct service port as `--source-address` and `--source-port`.
Synchronize the participating clocks to within one second. Replica observation
timestamps must fall within the respective capture window. The verifier allows
one second of clock skew for remote worker observations. The web fixture's `GET /proof-http?nonce=<value>`
must return its nonsecret per-run challenge, a newline, and the nonce as an
exact HTTP 200 body. Supply that challenge as `--source-challenge`. Save the
result as `S10/source-traffic.json` and reference it from `worker-serving`.
Show the original instance and its endpoint in the screen evidence. Capture
queue observations across the transition separately and include the control,
source and destination nodes in `nodeEvidence`.

On T3, run the [proof HTTP workload](../../scripts/qualification/cluster-proof-workload.py)
on the recording worker's private VM address and the web service's target
port. Set `HOSTWRIGHT_PROOF_CHALLENGE` to the same nonsecret per-run challenge
used in the manifest. Use this address and port for `observe-s10-traffic`.
The stand-in process supplies rehearsal traffic during isolation. The worker's
ledger supplies the exact instance and named-volume ownership observations
and the fenced stop after reconnecting. Stop the stand-in after the recovered
capture.

For S11, use a separate digest-pinned project with a controller replica and a
dependent worker replica. Add `--restart-manifest-sha256 <sha256>` to the
shared release and topology inputs for the full proof run, including sealing
and verification. Keep `--proof-manifest-sha256` set to the original S2 digest.
Run `deploy --restart-workload --manifest <restart-manifest> --project <project-uuid>`
and save the result as `S11/restart-preview.json`. Retain `--restart-workload`
for confirmation and retries so the same approved bytes are checked each time.
Interrupt the confirmed operation while at least one node has already completed
it. Save the incomplete deploy result as `S11/restart-interrupted.json`. Run
`observe-s11 --capture <capture-root> --restart-stage before` with the same
release and topology inputs, then save the output as `S11/restart-before.json`.

Record the worker and control daemon restarts separately, with state digests,
audit heads, and event cursors for the control and an assigned worker. Resume
the original confirmed operation. Save the completed deploy result as
`S11/restart-recovered.json` and the output of `observe-s11 --capture
<capture-root> --restart-stage after` as `S11/restart-after.json`. Use those two
files for `exact-operation-resumed` and `no-duplicates`, respectively. Sealing
checks the exact operation, plan, assignment generations, and placement IDs.
The capture also rechecks the current operation after reading all replicas.
After collecting S11, preview and confirm
`teardown --restart-workload --capture <capture-root>`. Save
the completed receipt as `S11/teardown.json`. Run `remove --restart-workload
--capture <capture-root> --manifest <restart-manifest> --project <restart-project>`
with the same release binding. The preview checks the recovered deployment,
the pinned restart manifest, and the completed Down on every assigned node.
Confirm the removal with the operation and plan from that preview. Save the
completed receipt as `S11/removal.json`. Live proof and paired rehearsals
require both cleanup receipts.

Use the native `containerization` provider for live S11. On each scenario
host, check `hostwright runtime providers --json` before deploying the fresh
project and verify that the helper supports observation and lifecycle.
For T4, `deploy --restart-workload` passes `--runtime-provider containerization`
on preview and confirmation. Use the same provider for every retry of the
confirmed Up. The plan binds the selected provider across daemon restarts.
Every running replica on T4 needs a `runtimeInstanceUUID` in cluster status.
T3 requires that UUID on its recording worker. For a T3 control replica
managed by Apple Container CLI, keep the full `appleInstance` from both
status pages. The managed name, creation time and start time must all match.
Every surviving instance needs a newer observation after the restart.

For S9 use two existing projects on the same enrolled worker. Place one
portable replica with an explicit disruption budget allowing its move in one
project. Place a single `queue` replica backed by a worker-owned named volume
in the other. For T4, use the Containerization provider so project status can
show each native runtime instance UUID. On T3, when the destination is the
control Mac running Apple Container CLI, retain the complete `appleInstance`
observation with its managed identifier, creation time and start time.
The recording worker must still supply the source and queue instance UUIDs.
Keep the worker cordoned for both drain attempts.

| Capture under `S9/` | Operator command or result |
| --- | --- |
| `drain-before.json` | `hostwright status --cluster --project <portable-project> --json` before the drain |
| `drain-preview.json` | `hostwright node drain <worker> --project <portable-project> --dry-run --json` |
| `drain-completed.json` | Repeat the drain with `--confirm-plan <drainPlanSHA256> --json` |
| `drain-after.json` | Portable project status after its replica is observed running at the new placement |
| `queue-before.json` | `hostwright status --cluster --project <queue-project> --json` before attempting the queue drain |
| `queue-refusal.json` | JSON stdout from `hostwright node drain <worker> --project <queue-project> --dry-run --json`. Record exit 1 in the transcript. |
| `queue-after.json` | Queue project status after a fresh observation on the source worker |
| `uncordon.json` | `hostwright node uncordon <worker> --json` |
| `uncordoned-up-preview.json` | `hostwright up <manifest> --cluster --dry-run --json` for a new portable project whose placement includes the worker |

Use `drain-completed.json`, `queue-refusal.json`, and `uncordon.json` as the
attachments for `stateless-moved`, `stateful-refusal`, and `uncordon`,
respectively. Preserve the full preview and completion JSON. The drain
preview identifies the original operation and includes separate stop and
destination plans. The completed receipt confirms the original drain digest,
source stop, and started destination. The queue preview lists `queue` under
`statefulServices` and has no confirmation digest. Sealing checks the old and
new placement and runtime instance identities, the original queue instance
still running on the worker, and a new scheduling preview on that worker
after uncordon.

After measuring, preview and confirm
`teardown --network-workload --capture <capture-root>` with the original
manifest and pin. Save `S14/teardown.json`. Preview and confirm
`remove --network-workload --capture <capture-root>` under its own operation
and plan, then save `S14/removal.json`. Sealing checks both receipts against
the exact probe deployment and requires the measurement to fall between
deployment completion and the confirmed teardown. Run the measurement from
the control Mac so all three windows use its clock. Pass
`--network-manifest-sha256` to the measurement, sealing, and verification
commands. Save the schema v2 report as `S14/measurement.json`. The verifier
matches the release, proof and probe manifest digests, and enrolled worker.
With one worker, S15 is recorded as unproved. With two enrolled workers,
use `S15/relay-observation.json` for `worker-to-worker-via-control`. Its
`schemaVersion` is 2, its `kind` is
`hostwright-cluster-star-relay-observation`, and its `receiptBinding` matches
`S15/scenario.json`. Record `sourceWorkerUUID`, `destinationWorkerUUID`,
`sourceOperationUUID`, `destinationOperationUUID`, `requestUUID` (service open),
and the SHA-256 of `S15/relay-response.txt` in `responseSHA256`. Use a nonsecret
challenge and retain the returned bytes in that response file.

Run `capture-audit --tier <tier> --audit-socket <absolute-local-control-socket>`
through the proof runner on each node. Save the source worker's export
as `source-audit.json`, the controller's as `control-audit.json`, and the
destination worker's as `worker-audit.json` under `S15/`. The CLI verifies the
signed audit exports. Sealing verifies each signed chain, checks all three heads
and follows the same request
UUID across both relay legs. It matches each leg's operation and payload digest
and checks the destination plan digest on the controller-to-worker leg. Use the
transcript and screen recording to review the source invocation and challenge
response.

For S2, `rehearse --probe --manifest <path>` runs the control CLI command
`hostwright up <path> --cluster --dry-run --json`. It records the returned
`clusterPlanSHA256`, worker plans, and replica placements against the verified
release and topology. Use its project UUID with `deploy --manifest <path>
--project <project-uuid>` and the same release and topology inputs. Review the
Up preview, then repeat `deploy` with `--operation <operation-uuid>` and
`--confirm-plan <sha256>`. Save the preview as `S2/deployment-preview.json`
and the completed receipt as `S2/deployment.json`. Reference `deployment.json`
from the S2 `confirmed-plan` check. Sealing verifies the same project, operation,
plan digest, and executed nodes, along with the prescribed replica layout. If a
worker is unavailable or held, retain the incomplete receipt and repeat the
same confirmed command after the worker or dependency is ready. Use
`observe-s2 --capture <capture-root> --manifest <path>` with the same release
and topology inputs, then save the output as `S2/deployment-observation.json`.
Reference it from `all-replicas-ready`. Reference `deployment-preview.json`
from `placement-explanations`. The initial `deploy` preview captures the
scheduler's advisory output for every service and verifies that its chosen
nodes match the reviewed preview. Capture these decisions before confirming Up,
when the scheduler still sees the deployment's available capacity. Each
status page and the final status read must identify the same confirmed Up
operation. The capture requires a fresh running observation with readiness
evidence for every exact replica.

After the scenarios that use the S2 project and before revoking its worker
for S12, run `teardown --capture <capture-root> --manifest <path>
--project <project-uuid>` with the same tier, release, and topology inputs.
Use the S2 project UUID, original manifest, and approved proof manifest
digest. The runner reads the saved deployment and checks the Down preview
against its exact project and node set. Review the Down operation and plan, then
repeat the command with `--operation <operation-uuid> --confirm-plan <sha256>`.
The script prints the exact worker outcomes. If a result is incomplete, keep
the receipt and repeat the same confirmed command after the required workers
are reachable. A retry must preserve each node already reported as executed.
Down stops the containers and retains them. Save the completed report at
`S2/teardown.json`, then run `remove --capture <capture-root> --manifest <path>
--project <project-uuid>` with the same release binding. This previews
`hostwright rm --cluster` and requires its exact Down operation, plan, and
node set to match the saved receipt. Review the removal preview and repeat
with its own `--operation <operation-uuid> --confirm-plan <sha256>`. Save the
completed result as `S2/removal.json`. If a node is pending, retry the same
confirmation. A passing live S2 bundle requires both receipts. Paired clean
rehearsals require the same approved manifest digest and both receipts from
each run.

After workload cleanup, run `verify-cleanup --capture <capture-root>
--s8-raw-capture <s8-raw-directory>` with the same release, topology, and
approved S2, S4, S5, S8, S11, and S14 manifest digests. The command checks each
saved deployment, Down, and removal against the same project, node set, and
release. For S5 it uses the completed scale-down as the current deployment.
Both cleanup verification and bundle verification reject reuse of a
project or operation ID across these deployments. Keep the cleanup verification
receipt outside the scenario capture directories. This check reads saved receipts and
does not contact the cluster. If Up was incomplete, retain its exact
confirmation receipt under the scenario's normal deployment filename. For S11,
retain the interrupted receipt if recovery never produced a completed one.
Down and removal must still cover every node in the original plan, including
nodes whose Up receipt was pending or unreachable. A passing workload scenario
still requires its completed deployment. The daemon requires verified Up
outcomes before it authorizes Down. If a reply was lost, replay the saved Up
confirmation to recover it and then preview Down. Preserve available receipts
when cleanup itself is interrupted.

On each Mac using Apple `container`, add `--check-local-inventory` to
`verify-cleanup` and run it as the account that operated the workload.
After checking the receipts, the command checks all local containers
(including stopped ones) and networks against the proof project UUIDs.
A residual workload, DNS container or network fails verification. So does
an unavailable inventory or a Hostwright resource with no usable project UUID.
If all Hostwright labels are missing but the identifier exactly matches a
generated v2 container or network ID, verification stops for investigation.
A name alone never authorizes deletion. Check the original project and
ownership records before taking action.
Only the local scope, timestamps and zero match counts are added to the
report. This check cannot attest another account, another Mac or a different
runtime. Keep a separate [provider inventory check](cluster-operations.md#verify-cleanup-after-cluster-removal)
for those contexts. Record manual cleanup separately and keep raw inventories
outside the bundle.

Use `rehearse --capture` to check partial captures, `seal --capture --bundle` to
write the archive, and `verify --bundle` to recheck it on the control Mac. Pass
the same tier, release, and topology inputs to each command. Sealing and
verification both prompt for the same disposable S5 canary. Before
publishing the bundle, it scans the entire ZIP, including filenames and the
generated index, for known credential markers and the canary. The scan covers
UTF-16, JSON ASCII escapes, and percent escapes. It also checks for join
tokens inside unbroken standard or URL-safe base64 diagnostics. Pause capture for token
issuance and handoff, and review recordings for visible secrets before
sealing. The script checks evidence files and records outcomes. Operators run the scenarios and
review the observations. Synthetic fixtures exercise the verifier and are
ineligible for rehearsal or live qualification.

For v0.0.3 release acceptance, save stdout from a successful
`verify --tier T4 --bundle …` as `cluster-verification.json`. Include this
file and its SHA-256 in the private working-product gate attachments.
Keep the ZIP with the proof operator and the disposable canary outside
the export. The protected lane trusts the retained verification report
for the bundle scan and scenario observations. It checks the report against
the staged artifact, daemon, commit and version during assembly and acceptance.
A control Mac and one worker require S1–S14 to pass and S15 to read
`unproved-two-node-topology`. With two workers all fifteen must pass.
The promotion receipt records counts, outcomes and digests without node IDs.

For V3-81, seal two consecutive passing T3 runs from clean installs of the same
signed candidate. Use fresh installation and enrollment identities, S1
recordings, S5 canaries, and S14 probe processes for each run. The verifier
rejects reused installation identities or network probes even when the second
run has fresh enrollment. Start each attempt log before installing. Keep node
clocks synchronized so the recorded first-generation install on every node
falls inside its attempt and before S2.
Run `verify-rehearsal-pair --tier T3 --bundle <first.zip>
--second-bundle <second.zip> --rehearsal-log <attempts.json>` with the usual release arguments. Generate a
fresh S14 manifest for each enrolled worker UUID. Supply the first digest as
`--network-manifest-sha256` and the second as `--second-network-manifest-sha256`.
Generate each S4 manifest with that run's enrolled node names and fresh
challenge. Supply their approved digests as `--ingress-manifest-sha256`
and `--second-ingress-manifest-sha256`. Retain the deployment, Down,
and removal receipts for both dedicated projects in each bundle. Keep both
confirmed deployments and Down operations within the recorded attempt window.
Capture the entire S10 partition drill, from Ready through the verified
reconnect stop, within that same window.
Supply the
first roster with `--control-node` and `--worker-node`, and the second with
`--second-control-node` and `--second-worker-node`. Pass the shared approved
digests with `--proof-manifest-sha256` and `--restart-manifest-sha256`.
For T3, pass the approved `--recording-worker-sha256` used in both bundles.
Enter the two canaries in run order.
Keep the receipt together with the operator's run log.

Maintain one JSON log per candidate and tier as the runs happen. Set
`schemaVersion` to `1`, `kind` to `hostwright-cluster-rehearsal-log`,
and record `tier`, `artifactSHA256`, `sourceCommit`, `proofManifestSHA256`,
`restartManifestSHA256`, `secretManifestSHA256`, and
`secretScaleDownManifestSHA256` from the verified candidate. In a T3 run log,
also include the approved `recordingWorkerDaemonSHA256` carried by both bundles.
Record every attempt
in the `attempts` array in order, including failed or interrupted attempts.
A failed or incomplete attempt invalidates earlier pairs for readiness.
Keep the full log and verify two consecutive passes after the last interruption or failure.
Each entry has a sequential `attempt` starting at 1, Unix
`startedAtMilliseconds` and `finishedAtMilliseconds`, `outcome` of
`passed`, `failed`, or `incomplete`, and the sealed `bundleSHA256`
or `null` when a failed or interrupted attempt has no bundle. Synchronize the
node clocks and record the attempt window on the control Mac. Start the attempt
before capturing S2 status, S3 NAT and traffic probes, S4 ingress, and S14
measurements. Finish after teardown. The verifier checks those captures against
their own attempt window and scans both bundles and the log for both canaries.
The receipt binds the log digest, the two attempt numbers, and their windows.

If T2b is available, verify its two rehearsals separately using `--tier T2b`.

## Evidence Storage

Schemas, runners, and sanitized reviewed evidence may be committed. Machine-local paths, hostnames, account names, credentials, raw secrets, and unrelated resource identifiers must not be committed. CI or release artifacts retain full command logs after redaction; public docs summarize only evidence that passed for the exact reviewed commit.

## Historical Phase 08 Cumulative Soak Checkpoints

This section preserves the closed Phase 08 gate, not the current Phase 15 release budget. The Phase 08 single-host soak is a cumulative checkpointed qualification. It requires exactly 864 committed five-minute intervals, totaling 259,200 qualified seconds. Each checkpoint is hash-chained to its predecessor and binds the qualification, physical host, source, executables, configuration, state integrity, project, exact owned runtime, and immutable runtime-inventory evidence. A process exit, reboot, power loss, or operator pause ends the current segment; it does not invalidate earlier checkpoints whose complete chain still validates. Time between segments and incomplete intervals never counts.

`scripts/phase08-soak-qualification.sh status` validates the chain without rewriting it. `resume` reconstructs the derived sample ledger, preserves partial writes separately, reuses only exact completed fault receipts, and continues with the next sequence. Changed source, binary, template, image, host port, physical host, ownership, runtime inventory, or checkpoint data fails before mutation. The required real sleep and full wake must occur in order inside one recorded qualified segment.

The live-runtime portion must execute where the real macOS, OSLog, launchd, SQLite, and Apple `container` boundaries are available. A VM that cannot run that exact Apple-container boundary is not equivalent live-runtime evidence. For isolation from a maintainer's daily machine, use a dedicated physical or remote Apple-silicon Mac; otherwise run resumable segments on the bound Mac and allow normal sleeps or shutdowns between checkpoints.

For full source and sanitizer coverage, use the [supported-suite matrix verifier](supported-suite-qualification.md) to check both compiled test inventories and the separately executed prerequisite-dependent cases.
