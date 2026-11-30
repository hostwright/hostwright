# Hostwright v0.0.2 release process

The active target is signed downloads and `brew install hostwright/tap/hostwright`.
Official Homebrew acceptance is deferred under [ADR 0017](../design/adr-0017-focused-v002-qualification.md).
The [issue manifest](../roadmap/v0.0.2/issues.json) records release dispositions.

## Prepare and verify

1. Preserve unique local work and use one clean reviewed source commit on main.
2. Resolve demonstrated product defects with targeted regressions. Run the trusted
   staging regression and qualification gates described below.
3. Build signed/notarized final-version archive/package artifacts through the
   reviewed workflow. Verify runtime provenance and corresponding source; reuse
   native ingredients only through authenticated supported checkpoints.
4. Complete the five [focused qualification groups](../design/adr-0017-focused-v002-qualification.md):
   source, artifact integrity, installation, working product and documentation.
   One lifecycle per declared provider is sufficient. No separate timed soak,
   full sanitizer/fuzz campaign or agent-review receipt is required.
5. Retain raw results, actual source/version/environment, exact inventory bindings
   and verified owned-resource cleanup. Failures and skipped work are not passes.

### Trusted staging regression and qualification

Trusted staging can reuse PR regression results from a successful protected
`ci.yml` push to `main` on the exact reviewed source commit. The `test` job
must succeed on the original attempt that completed the regression and retained
its results. Staging checks its run ID, attempt, source SHA and artifact digest,
then verifies the fast XCTest and Swift Testing results, the parallel XCTest
results, and every passing durable-lifecycle sentinel named by `scripts/test.sh`.
The receipt records expected opt-in XCTest skips separately from passing cases.

Staging requires a completed passing regression step even when the
`docs-qualification` or native-reuse run is green. When evidence is unavailable
or invalid, staging runs `scripts/test.sh pr` once on the release source,
including Docker proxy and integration checks. Historical source commits that
predate the reuse verifier still run `scripts/test.sh full` once.

For source with the verifier, staging runs `scripts/test.sh qualification all`,
`scripts/test.sh qualification homebrew`, and `scripts/check-docs.sh` after the
reused or local PR regressions. Staging retains the evidence with that stage
run and attempt. This reuse affects source regression execution only. All five
focused artifact acceptance groups still apply.

The reviewed source revision declares the release line in
`HostwrightIdentity.releaseTarget`. Trusted dispatch, runtime ingredients, and
staging use the matching directory under `contracts/`. Stable versions publish
on the stable channel. Development and release-candidate versions publish as
prereleases. Published artifacts keep their original verification inputs when
the development line moves.

## Accept and publish

Use [staged promotion](../reference/release-promotion.md) to retain the evidence,
obtain protected acceptance and promote the exact accepted bytes without rebuilding.
Verify public downloads against staging, publish the matching vendor-tap formula
and exercise installation/upgrade from that public channel.

Close #271 after provider compatibility checks, #277 after state/workload recovery,
#279 after signed quickstarts and documentation, and #281 after publication verification.
Close deferred #282 as not planned. Close #283 and #284 after their required children.
Required closures retain the existing `<!-- hostwright-evidence-gate:v1 -->` record
and `status:verification`; deferrals reference the merged scope decision.

## Artifact policy

Retain signed/notarized archives and package, checksums, SPDX SBOMs, provenance,
corresponding source, verification metadata and digest-bound vendor formula.
Published releases and evidence are immutable. Protected staging retention is
90 days; retain the final release's necessary source/evidence permanently.
Never advertise fresh-machine `brew install hostwright` as an official channel.

## Immutable Historical Releases

`docs/release/IMMUTABLE_RELEASES.json` records the hashes of historical release notes. Preserve their original bytes. Current references can explain their status; Git history retains superseded planning and development narratives.
