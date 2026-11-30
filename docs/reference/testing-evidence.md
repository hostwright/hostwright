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

Use the [cluster proof scenarios](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#proof-scenarios-v3-80)
for operator-run checks. `python3 scripts/qualification/cluster-proof-evidence.py
preflight --tier T3` lists the release and topology inputs and reports the
conditions that block the rehearsal. The script accepts T2b and T3 rehearsals and
T4 live evidence. Supply the exact signed artifact and digest, release directory,
signing team, control node UUID, and one or two worker UUIDs. The verifier checks
the artifact against `hostwright-dist verify-release`.

Keep the captures in a private directory with one `S1` through `S15` subdirectory
per applicable scenario. Each directory contains a `transcript.txt` and
`scenario.json`. The receipt records an `outcome`, `durationMilliseconds`,
`checks` mapping the required check names from preflight to attachment filenames,
and `nodeEvidence` keyed by node UUID with `stateSHA256`, `auditHeadSHA256`, and
`eventCursor`. A passing capture includes a reviewed `screen.mp4` or `screen.mov`.
S1 also requires the `observe-s1` output saved as `S1/node-readiness.json` and linked
from the readiness and version checks. S14 uses the direct and relayed measurement
report as `S14/measurement.json`. With one worker, S15 is recorded as unproved.

Use `rehearse --capture` to check partial captures, `seal --capture --bundle` to
write the archive, and `verify --bundle --prompt-canary` to recheck it on the
control Mac. Pass the same tier, release, and topology inputs to each command.
Sealing prompts for the disposable S5 canary, hashes each member, and rejects
known credential markers and the canary. Pause capture for token issuance and
handoff, and review recordings for visible secrets before sealing. The script
checks evidence files and records outcomes. Operators run the scenarios and
review the observations.

## Evidence Storage

Schemas, runners, and sanitized reviewed evidence may be committed. Machine-local paths, hostnames, account names, credentials, raw secrets, and unrelated resource identifiers must not be committed. CI or release artifacts retain full command logs after redaction; public docs summarize only evidence that passed for the exact reviewed commit.

## Historical Phase 08 Cumulative Soak Checkpoints

This section preserves the closed Phase 08 gate, not the current Phase 15 release budget. The Phase 08 single-host soak is a cumulative checkpointed qualification. It requires exactly 864 committed five-minute intervals, totaling 259,200 qualified seconds. Each checkpoint is hash-chained to its predecessor and binds the qualification, physical host, source, executables, configuration, state integrity, project, exact owned runtime, and immutable runtime-inventory evidence. A process exit, reboot, power loss, or operator pause ends the current segment; it does not invalidate earlier checkpoints whose complete chain still validates. Time between segments and incomplete intervals never counts.

`scripts/phase08-soak-qualification.sh status` validates the chain without rewriting it. `resume` reconstructs the derived sample ledger, preserves partial writes separately, reuses only exact completed fault receipts, and continues with the next sequence. Changed source, binary, template, image, host port, physical host, ownership, runtime inventory, or checkpoint data fails before mutation. The required real sleep and full wake must occur in order inside one recorded qualified segment.

The live-runtime portion must execute where the real macOS, OSLog, launchd, SQLite, and Apple `container` boundaries are available. A VM that cannot run that exact Apple-container boundary is not equivalent live-runtime evidence. For isolation from a maintainer's daily machine, use a dedicated physical or remote Apple-silicon Mac; otherwise run resumable segments on the bound Mac and allow normal sleeps or shutdowns between checkpoints.

For full source and sanitizer coverage, use the [supported-suite matrix verifier](supported-suite-qualification.md) to check both compiled test inventories and the separately executed prerequisite-dependent cases.
