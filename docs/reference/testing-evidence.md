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
for the T2, T3, and T4 network sample. Use the same script revision on both
hosts. Start the bounded TCP probe on a dedicated test endpoint. Route a
separate Hostwright service address through the relay to that same probe.
Measure both paths from the same client and retain the report with the
qualification topology and the SHA-256 of the artifact under test.

```bash
python3 scripts/qualification/cluster-network-measurement.py serve --bind "$probe_endpoint"
python3 scripts/qualification/cluster-network-measurement.py measure \
  --direct "$direct_endpoint" --relayed "$relay_endpoint" \
  --tier T3 --artifact-sha256 "$artifact_sha256" --output measurement.json
```

Set the probe connection limit to at least twice the client connection sample
count plus six. The client `--duration` bounds both paths together. Each
connection has its own `--timeout`, from dial through its final response.

The JSON records round-trip latency, upload and download throughput,
acknowledged short connections per second, and the change in median latency
through the relay. Every connection must reach the same probe instance. The
report omits endpoint addresses and credentials. Transfers check bytes at their
expected block positions. The harness publishes a report only after both paths
finish and the complete file is ready. v0.0.3 records results without a pass
threshold.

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

Use the [cluster proof scenarios](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#proof-scenarios-v3-80)
for operator-run checks. `python3 scripts/qualification/cluster-proof-evidence.py
preflight --tier T3` lists the release and topology inputs and reports the
conditions that block the rehearsal. The script accepts T2b and T3 rehearsals and
T4 live evidence. Supply the exact signed artifact and digest, release directory,
signing team, control node UUID, and one or two worker UUIDs. The verifier checks
the artifact against `hostwright-dist verify-release`.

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
from the readiness and version checks. For S12, save the control's
`node remove <worker> --json` output as `node-remove.json` for
`credentials-revoked`. Save the worker's `node reset --dry-run --json` and
`node reset --confirm-plan <sha256> --json` outputs as `node-reset-preview.json`
and `node-reset-completion.json`. Capture the control and worker ledger
evidence, stream closure, reconnect refusal, and scoped cleanup observations
separately from those CLI receipts.

For S4, deploy one replica on an enrolled worker and route HTTP and WebSocket
through the control Mac's ingress listener to that service. Configure the
worker workload with a fresh, nonsecret 64-digit lowercase hex challenge. Have
`GET /proof-http` return the challenge as the complete HTTP 200 body and
`GET /proof-ws` upgrade and send it in a single text frame immediately. Serve
the challenge only from that workload. Run `observe-s4 --project <project-uuid>
--ingress-host <route-host> --ingress-port <control-listener-port>
--ingress-challenge <challenge>` on the control Mac with the same release and
topology arguments as preflight. Save the output as
`S4/ingress-observation.json` and reference it from both S4 checks. The probe
uses the control Mac's IPv4 loopback address and the configured route Host
header. It verifies the WebSocket upgrade and both response bodies, and
compares the running native worker replica before and after. Include the
control and observed worker in `nodeEvidence`.

For S5, save the JSON from
`hostwright cluster policy secrets allow --node <worker> --project <project> --json`
as `S5/secret-grant.json`. Use one disposable randomly generated canary for
the scenario and both node scans. On each node, collect the scenario's actual
logs, exported events, and diagnostics in a private local directory as
`logs.txt`, `events.jsonl`, and `diagnostics.txt`. Save a SQLite snapshot as
`state.sqlite3`. If copying the database files after the daemon has stopped,
include its WAL and rollback journal when present as `state.sqlite3-wal` and
`state.sqlite3-journal`. Keep these raw inputs outside the proof capture
directory.

Run `cluster-proof-evidence.py scan-s5` with the same release and topology
options as sealing, plus `--surface-dir <local-directory>`,
`--scan-node <this-node-uuid>`, and `--scan-project <project-uuid>`. Enter the
canary at the hidden prompt. Save the successful outputs as
`S5/control-redaction.json` and `S5/worker-redaction.json`. Reference
`control-redaction.json` for `redacted-surfaces`. The reports contain file
sizes and SHA-256 digests. The scanner rejects files containing the canary in
plain text, base64, or UTF-16. Capture the pre-grant refusal separately.

Run the S5 project with two replicas on the granted worker. Save the full
`hostwright status --cluster --project <project-uuid> --json` result before
and after reducing the replica count as `secret-status-before.json` and
`secret-status-after.json`. Save the confirmed `up --confirm-plan <sha256>
--json` response as `secret-scale-down.json` and reference it for
`removed-on-scale-down`. Capture a local `hostwright cluster events --json`
page on the worker as `secret-worker-events.json` for
`delivered-after-grant`. Include the delivery event for the original
operation and the revocation event for the scale-down operation. The verifier
matches the worker and secret name across the two events, confirms that the
original peer is still running, and checks that the replica count fell.

For S7, save `hostwright logs <service> --cluster --project <project-uuid>
--replica <index> --tail <count> --json` as `replica-logs.json`. Save the
control daemon's retained `hostwright cluster events --node <worker-uuid>
--json` page containing that assignment's acceptance event as
`worker-events.json`. Run `hostwright daemon audit-export` on the control and
worker and save their outputs as `control-audit.json` and `worker-audit.json`.
Set the logs, events, and correlated audit check
references to `replica-logs.json`, `worker-events.json`, and `control-audit.json`,
respectively. Attach the remote exec observation separately. The bundle
checks the log request UUID and the assignment operation UUID in both audit
exports. The worker event's retained payload must name the same worker and
assignment, and its cursor and event reference must match the event digest.
Verify audit signatures with Hostwright before capture.

For S8, use a fresh project with two `web` replicas on distinct nodes.
Configure an exec readiness probe that tests the workload inside each
container. Set `scheduling.disruption.minAvailable: 1` for the service
and configure rolling update with `maxSurge: 0` and `maxUnavailable: 1`.
Every wave preview reports its effective `minimumAvailable` floor. The
verifier checks that all in-wave observations meet that floor.
Save the deploy preview, completed deploy receipt, and baseline project
status as `deployment-preview.json`, `deployment-completed.json`, and
`before.json` in a raw capture directory outside the evidence bundle.
Save each dry run, completed confirmation, and post-wave project status
as `wave-1-preview.json`, `wave-1-confirmation.json`, and `wave-1-after.json`.
Use the same filenames with the `wave-2-` prefix for the second wave.
Capture project status with
`hostwright status --cluster --project <project-uuid> --json`. Save each
status sample taken while confirmation is in progress as one compact JSON
object per line in `wave-1-during.jsonl` or `wave-2-during.jsonl`, in the
order observed. Keep 1 through 256 samples per wave and use one replica
per approval.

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
replaced. The final completion and status must agree on the committed
revision. Retain the screen recording and transcript for review of the
sampling interval and workload availability between samples.

For a two-Mac topology, include the control and worker names in the
`hostwright.io/node` required affinity for `web`. Check that the deploy
preview assigns one replica to each node before confirming it. Record an
observed failure if the release cannot provide the required health evidence.
The verifier also accepts a placement across two distinct enrolled workers.

For S10, start with one `web` replica and one stateful `queue` replica on the
worker under test. The control Mac can serve as the stateless replacement
destination when it has measured capacity and a compatible runtime. A separate
enrolled worker can also provide the destination.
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
native queue observations across the transition separately and include the
control, source and destination nodes in `nodeEvidence`.

For S11, save the original deploy preview as `S11/restart-preview.json`.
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
Use the native `containerization` provider for S11. The verifier requires a
live `runtimeInstanceUUID` from cluster status for every running replica. Each
replica already running before the restart must report the same native
instance afterward with a newer observation timestamp.

For S9 use two existing projects on the same enrolled worker. Place one
portable replica with an explicit disruption budget allowing its move in one
project. Place a single `queue` replica backed by a worker-owned named volume
in the other. Keep the worker cordoned for both drain attempts.

| Capture under `S9/` | Operator command or result |
| --- | --- |
| `drain-before.json` | `hostwright status --cluster --project <portable-project> --json` before the drain |
| `drain-preview.json` | `hostwright node drain <worker> --project <portable-project> --dry-run --json` |
| `drain-completed.json` | Repeat the drain with `--confirm-plan <confirmationSHA256> --json` |
| `drain-after.json` | Portable project status after its replica is observed running at the new placement |
| `queue-before.json` | `hostwright status --cluster --project <queue-project> --json` before attempting the queue drain |
| `queue-refusal.json` | JSON stderr from `hostwright node drain <worker> --project <queue-project> --dry-run --json` |
| `queue-after.json` | Queue project status after a fresh observation on the source worker |
| `uncordon.json` | `hostwright node uncordon <worker> --json` |
| `uncordoned-up-preview.json` | `hostwright up <manifest> --dry-run --json` for a new portable project whose placement includes the worker |

Use `drain-completed.json`, `queue-refusal.json`, and `uncordon.json` as the
attachments for `stateless-moved`, `stateful-refusal`, and `uncordon`,
respectively. Sealing checks the confirmation digest, the old and new
placement identities, an unchanged running queue assignment, and a new
scheduling preview on the uncordoned worker.

S14 uses the direct and relayed measurement report as `S14/measurement.json`.
With one worker, S15 is recorded as unproved. With two enrolled workers,
use `S15/relay-observation.json` for `worker-to-worker-via-control`. Its
`schemaVersion` is 1, its `kind` is
`hostwright-cluster-star-relay-observation`, and its `receiptBinding` matches
`S15/scenario.json`. Record `sourceWorkerUUID`, `destinationWorkerUUID`,
`operationUUID` (assignment), `requestUUID` (service open), and the SHA-256
of `S15/relay-response.txt` in `responseSHA256`. Use a nonsecret challenge
and retain the returned bytes in that response file.

Run `hostwright daemon audit-export > control-audit.json` on the controller
and `hostwright daemon audit-export > worker-audit.json` on the destination
worker. Place both files in `S15/`. The CLI verifies the signed audit export
before writing it. Sealing
checks the exported heads and correlates the controller's issued and verified
records with the destination worker's accepted and prepared records for the
same request, operation, request digest, and plan digest. Use the transcript
and screen recording to review the source invocation and challenge response.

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
Reference it from both `all-replicas-ready` and `placement-explanations`. The
capture requires a fresh running observation with readiness evidence for each
exact replica and a confirmed placement explanation for every service. Each
status page must identify the confirmed Up operation for the same project,
including the final sample after the placement explanations.

After the proof, run `teardown --manifest <path> --project <project-uuid>` with
the same tier, release, and topology inputs. Use the S2 project UUID and the
original manifest. Review the Down operation and plan in the preview, then
repeat the command with `--operation <operation-uuid> --confirm-plan <sha256>`.
The script prints the exact worker outcomes. If a result is incomplete, keep
the receipt and repeat the same confirmed command after the required workers
are reachable. A retry must preserve each node already reported as executed.
Teardown receipts record cleanup separately from scenario results.

Use `rehearse --capture` to check partial captures, `seal --capture --bundle` to
write the archive, and `verify --bundle --prompt-canary` to recheck it on the
control Mac. Pass the same tier, release, and topology inputs to each command.
Sealing prompts for the disposable S5 canary, hashes each member, and rejects
known credential markers and the canary. Pause capture for token issuance and
handoff, and review recordings for visible secrets before sealing. The script
checks evidence files and records outcomes. Operators run the scenarios and
review the observations. Synthetic fixtures exercise the verifier and are
ineligible for rehearsal or live qualification.

## Evidence Storage

Schemas, runners, and sanitized reviewed evidence may be committed. Machine-local paths, hostnames, account names, credentials, raw secrets, and unrelated resource identifiers must not be committed. CI or release artifacts retain full command logs after redaction; public docs summarize only evidence that passed for the exact reviewed commit.

## Historical Phase 08 Cumulative Soak Checkpoints

This section preserves the closed Phase 08 gate, not the current Phase 15 release budget. The Phase 08 single-host soak is a cumulative checkpointed qualification. It requires exactly 864 committed five-minute intervals, totaling 259,200 qualified seconds. Each checkpoint is hash-chained to its predecessor and binds the qualification, physical host, source, executables, configuration, state integrity, project, exact owned runtime, and immutable runtime-inventory evidence. A process exit, reboot, power loss, or operator pause ends the current segment; it does not invalidate earlier checkpoints whose complete chain still validates. Time between segments and incomplete intervals never counts.

`scripts/phase08-soak-qualification.sh status` validates the chain without rewriting it. `resume` reconstructs the derived sample ledger, preserves partial writes separately, reuses only exact completed fault receipts, and continues with the next sequence. Changed source, binary, template, image, host port, physical host, ownership, runtime inventory, or checkpoint data fails before mutation. The required real sleep and full wake must occur in order inside one recorded qualified segment.

The live-runtime portion must execute where the real macOS, OSLog, launchd, SQLite, and Apple `container` boundaries are available. A VM that cannot run that exact Apple-container boundary is not equivalent live-runtime evidence. For isolation from a maintainer's daily machine, use a dedicated physical or remote Apple-silicon Mac; otherwise run resumable segments on the bound Mac and allow normal sleeps or shutdowns between checkpoints.

For full source and sanitizer coverage, use the [supported-suite matrix verifier](supported-suite-qualification.md) to check both compiled test inventories and the separately executed prerequisite-dependent cases.
