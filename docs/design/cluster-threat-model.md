# Multi-Mac cluster threat model

Design and verification requirements for [V3-13](https://github.com/hostwright/hostwright/issues/493).
[V3-57](https://github.com/hostwright/hostwright/issues/539) uses the stable test IDs below to record verification evidence.

## Executive summary

The main risks are unauthorized enrollment, a valid worker identity reaching the wrong project or operation, and stale authority causing effects after partition or restore. The design uses one control Mac, narrowly authorized TLS links, and worker-local admission and fencing. An unreachable worker may continue previously accepted work. A restored control store must reconcile fences and obtain fresh operator authorization for every node and secret grant before it can act on them.

## Scope and assumptions

- [ADR 0018](adr-0018-multi-mac-cluster-mode.md) defines opt-in core clustering on Macs under one operator. Standalone remains the default. The [implementation plan](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#3-architecture-decisions) specifies D1–D20 and the planned contracts.
- The control Mac can be behind NAT. A worker's allowed interface can be internet-reachable, so the network and all peer traffic are untrusted before authentication. The launch configuration assumes a control-source IP allowlist and explicit consent on every participating Mac.
- The control account, its Keychain, and its local state are in the trusted computing base. A worker account is trusted with assignments, data, and secrets expressly delivered to that worker. Its full compromise can expose those assets and defeat its local enforcement. The design still limits what other workers and the control Mac accept from it.
- Separate projects require placement, service, and secret isolation. The supported deployment assumes one operator and owned Macs. A hostile multi-tenant service, hosted control plane, external audit storage, voter election, automatic control failover, volume migration, and cross-host UDP are outside this scope.
- The system model describes the target v0.0.3 design. Source contracts and deterministic tests establish behavior at the boundaries they exercise. Signed installations and multi-Mac rehearsals establish live behavior under D19 and the [evidence rules](../reference/testing-evidence.md). The production artifact must exclude the recording runtime.

The worker interface and required consent affect exposure. V3-14 measures
consent on signed builds, including restart and upgrade, and determines which
D8 channel binding the link can use. V3-91 selects the transport and measures
mutual authentication and control traffic under bulk load.

## System model

### Primary components

- The operator CLI or desktop client uses the local Unix Control API. The control `hostwrightd` owns membership, scheduling, confirmed plans, and operation groups in SQLite. The control Mac is the sole voter. Workers are learners without promotion or authority replacement by quorum.
- Worker `hostwrightd` owns accepted assignments, resource ownership, and the local lifecycle saga. It checks runtime capacity and ownership locally. A node-local audit chain records its effects.
- macOS Keychain holds cluster and node private keys and allowed secret values. Local helpers own gateway and ingress listeners. The daemon carries accepted traffic on the node link under authenticated file-descriptor handoff and receiving-node service policy.

### Data flows and trust boundaries

| Boundary | Flow and input | Enforcement |
|---|---|---|
| B1 | Local client → control or worker daemon over the Unix Control API. Operation arguments, manifests, confirmation, and diagnostic requests. | Current peer authentication checks local credentials and code identity. Planned role and RBAC checks scope reads and effects. The worker refuses local mutation of cluster-owned resources. [ControlPeerAuthenticator](../../Sources/HostwrightControlSecurity/ControlPeerAuthenticator.swift) |
| B2 | Operator → worker through explicitly transferred join credentials, then control → worker through a join-only listener. Token, certificate fingerprint, peer proofs, and worker public keys. | Planned echo-free token input, control-clock expiry, atomic single use, CA pinning, proof bound to the handshake, node name or rejoin UUID, and signing only the worker's proven public keys. [Plan D8](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#d8-identity-join-rotation-revocation) |
| B3 | Control → worker listener over a control-initiated TLS link. Both peers exchange typed frames, status, and streams. | Planned TLS 1.3 with cluster-CA peer and role checks, allowlist, exact version for effects, session proofs, bounded streams and frames, and per-operation authority. [Plan D7](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#d7-one-control-initiated-multiplexed-link-per-worker) |
| B4 | Control assignment → worker admission → local saga, runtime, files, and Keychain. Full canonical manifest, placement map, confirmation hashes, fences, image evidence, and separately authorized secrets. | Planned scope, hash, generation, and idempotency checks before effects. Local admission remains authoritative for capacity and ownership. Secrets and files follow D11–D13 and D20. [Plan D3](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#d3-workers-reconcile-fenced-assignments-locally-the-kubelet-model) |
| B5 | Workload → project gateway helper → local daemon → authenticated node-link stream → receiving daemon → ready replica. Accepted socket, source and endpoint identity, service bytes. | Planned authenticated local handoff, bounded queue, endpoint binding, and receiving-node L4 allowlist on source node, project, service, and port. Project networks and volumes remain node-local. [Plan D10](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#d10-cross-mac-service-traffic-reuses-the-service-tunnel-code) |
| B6 | Worker ledger → control read projection over the link, plus operator → local backup and recovery operations. Redacted events, per-node cursors, store snapshots. | Current local cursor binds event ID and digest. Planned worker projections are separate from the control audit chain. Restore enters a recovery hold and requires explicit reauthorization. [Events contract](../reference/events.md) · [Plan D2](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#d2-one-control-mac-is-the-authority-sqlite-stays-the-store) |
| B7 | macOS Local Network consent on each Mac and explicitly approved external image pulls. | Planned user-visible denial and consent recovery. Cluster state stays on participating Macs. The image registry receives only the explicitly scoped pull. [Plan D12](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#d12-images-are-prepared-per-node-and-verified-on-the-node) · [Plan D16](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#d16-versions-and-compatibility) |
| B8 | Flagged development builds exercise the recording runtime. Release staging verifies the signed production payload. | D19 gives the recorder a compile-time boundary. The release gate inspects the production payload for recorder identifiers or symbols. [Plan D19](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#d19-a-test-only-runtime-for-rehearsal-tiers) |

```mermaid
flowchart LR
    OP["Operator"]
    CTRL["Control daemon"]
    CS["Control SQLite and Keychain"]
    WRK["Worker daemon"]
    WS["Worker SQLite and Keychain"]
    RUNTIME["Local runtime"]
    HELP["Gateway helper"]
    WORKLOAD["Workload"]
    OP -->|local control| CTRL
    OP -->|join consent| WRK
    CTRL -->|local authority| CS
    CTRL -->|mutual TLS dial| WRK
    WRK -->|authorized streams| CTRL
    WRK -->|local admission| WS
    WRK -->|owned effects| RUNTIME
    WORKLOAD -->|service TCP| HELP
    HELP -->|accepted socket| WRK
```

## Assets and security objectives

| Asset | Why it matters | Objective |
|---|---|---|
| Cluster CA, node keys, join token and secret grants | Bind operator intent, peer identity, and permission to receive credentials. | Confidentiality and integrity |
| Placement, plan hashes, membership epochs and worker fences | Bind actions to the approved project, node, generation, replica revision and authority. | Integrity and availability |
| Workload data, images, volumes, and delivered secrets | Exposure or cross-project mutation affects services and local data. | Confidentiality and integrity |
| Worker capacity, control traffic, and accepted local workload state | Preserve local operation when the control path is slow or unavailable. | Availability |
| Node-local audit chains, event cursors, and control backups | Preserve accountable effects and support recovery without reactivating revoked authority. | Integrity and availability |
| Signed release, provider selection, and runtime effect reports | Preserve the production path from confirmed plan to real execution and observation. | Integrity |

## Attacker model

The model includes an on-path or internet client reaching the worker listener,
a peer with a stolen join token or revoked credential, a compromised worker,
an authenticated operator with limited privileges, and a workload or
manifest author who supplies untrusted names, routes or metadata. It also
includes crash, delay, loss, duplication, reordering, clock skew and operator
error. Network access or a single worker credential provides no control
identity, local operator authorization, or authority over another worker.
Full compromise of the control account or operating system is a loss of the
trusted control boundary. Non-exportable keys reduce extraction risk but
cannot stop an attacker who can use an already authorized signing process.

## Entry points and attack surfaces

| Surface | How reached | Boundary | Existing evidence |
|---|---|---|---|
| Unix Control API and daemon configuration | Local signed clients and operator configuration | B1, B4 | [Peer authentication](../../Sources/HostwrightControlSecurity/ControlPeerAuthenticator.swift), [daemon](../architecture/daemon.md) |
| Enrollment, TLS handshake and node frame decoders | Worker listener on its configured network interface | B2, B3, B7 | [Certificate trust contract](../../Sources/HostwrightCluster/ClusterCertificateTrust.swift), [session contract](../../Sources/HostwrightCluster/ClusterSession.swift) |
| Manifest, assignments, remote intents and fault recovery | Local planner and authenticated control messages | B1, B3, B4 | [Remote operation admission](../../Sources/HostwrightCluster/ClusterRemoteOperationAdmission.swift), [mutation fence](../../Sources/HostwrightCluster/ClusterMutationFence.swift) |
| Gateway ingress, host access and service streams | Local listeners, container peers and node-link streams | B3, B5 | [Service tunnel](../../Sources/HostwrightNetworkHelperCore/ServiceTunnelTransport.swift), [D10](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#d10-cross-mac-service-traffic-reuses-the-service-tunnel-code) |
| Events, diagnostics, backups and recovery | Worker event streams and local operator commands | B1, B3, B6 | [Event cursor contract](../reference/events.md), [D14](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#d14-events-audit-logs) |
| Secret and image preparation | Cluster policy, Keychain and approved image pulls | B4, B7 | [D11 and D12](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#d11-secrets-go-only-where-the-operator-allows) |
| Release stage and test-flavor selection | Local development build or trusted release staging | B8 | [D19](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#d19-a-test-only-runtime-for-rehearsal-tiers) |

## Top abuse paths

1. A reusable enrollment credential could let a second worker enter after a
   control restart. Bind it to the intended node and handshake and consume it
   atomically.
2. A peer with a valid credential could request an operation on another
   node, project or replica. Authenticate it first and enforce operation and
   target authorization at admission.
3. A partition can delay authority changes, a duplicate action, or a newer
   readiness observation. Fence new effects and reconcile against the worker's
   persisted generation and observation sequence.
4. A misbound service route, secret grant, image trust record or volume can
   move access across nodes or projects. Validate its exact receiving context.
5. An old backup can resurrect a removed identity or a withdrawn grant.
   Require a recovery hold and explicit reauthorization, including when a
   worker was offline.

## Threats and V3-57 verification

The **existing evidence** column identifies local behavior or source
contracts on the base branch. The **planned control** column identifies
the enforcement to verify at the real boundary. A negative case must assert
the refusal and the absence of the forbidden effect. Use one stable V3-57 ID
per threat, with as many test assertions as the acceptance case requires.
Ratings account for how often the failure condition can arise and its potential
effect on operators and workloads. Live operating-system behavior requires
the linked evidence.

| Threat ID and failure | Existing evidence | Planned control and observable refusal | V3-57 test ID and acceptance | Likelihood / impact → priority |
|---|---|---|---|---|
| **TM-001 Enrollment theft, replay or relay** (B2). A peer collects a join token or presents a different key or handshake. | `ClusterMembership` tracks consumed token IDs. `ClusterCertificateLifecycle` supports non-exportable Keychain keys. | V3-24 binds the single-use token to the expected node, pinned CA, handshake and control-clock 15-minute deadline. The worker reads the token without echo. The control Mac keeps the token secret in Keychain until use or expiry. | **V3-57-enrollment-binding**. Complete one join after a control restart. Reject second use, racing reuse, expiry, wrong node and a proof copied to another handshake. Check that refusal creates no learner or certificate and exposes no token. | Medium (token transfer or LAN exposure) / high (unauthorized enrollment) → high. |
| **TM-002 Wrong peer, role or trust chain** (B3). A listener or dialer sees a certificate for another cluster, node or usage. | `ClusterMutualTLSVerifier` checks certificate trust inputs. `ClusterSessionAuthority` supplies a challenge-and-proof contract. | V3-22 enforces cluster CA, node identity, role, credential and validity at both endpoints. A valid learner credential grants no control-role authority. | **V3-57-peer-identity**. Reject wrong CA, SAN/node and role, expired leaf and replayed proof. Assert no session handoff, mutation or service stream. | High (listener is reachable) / high (peer impersonation) → high. |
| **TM-003 Revoked or stale membership stays active** (B2, B3, B6). A removed learner retains a live stream or returns with old credentials. | `ClusterSessionAuthority.revokeCredential` fences live sessions in its contract. Current membership removal requires adaptation for learners. | V3-51/V3-52 rotate and publish revocation with an epoch increase, close live sessions and streams, and reject reconnects. Rejoin binds an expired worker's existing UUID. Unreachable removed workers need offline reset of only their owned resources. | **V3-57-revocation-live-stream**. Exercise an open stream during removal, old-certificate reconnect, interrupted rotation, and an offline reset. Assert the voter is unchanged, no session survives, and unrelated inventory remains. | Medium (rotation or loss is expected) / high (withdrawn authority persists) → high. |
| **TM-004 Authenticated caller crosses operation scope** (B1, B3, B4). A low-privilege client or learner targets another project, node or resource. | Local peer authentication checks credentials and code identity. `ClusterRemoteOperationAdmissionEvaluator` binds node, project, generation, payload digest and deadline as a contract. | V3-25/V3-50 deny by default and check observation, planning, mutation, cleanup, diagnostics, exec/attach and secret resolution separately. The worker rechecks role, target, ownership and assignment. Its local socket refuses cluster-owned mutation. | **V3-57-operation-scope**. Exercise each operation class with denied permissions and wrong project, target or role. Verify rejections leave state, data and secrets unchanged. | Medium (authenticated but limited clients are routine) / high (cross-project access or mutation) → high. |
| **TM-005 Changed plan or duplicate confirmed effect** (B1, B3, B4). A retry delivers edited bytes, stale readiness, or an unassigned replica index. | Current planner and lifecycle saga are local. `ClusterMutationFenceEvaluator` binds the source record digest, epoch and authority. | D3/D4 plus V3-27/V3-28/V3-87/V3-89 bind confirmation to the recalculated node plan, placement map, revision, generation and operation digest. Persist exact replay and gate progress. Reject stale readiness by generation and observation sequence. | **V3-57-confirmed-slice-replay**. Alter plan data, replay across node or generation, deliver older readiness after newer unhealthy, and crash after one effect before replay. Assert one approved effect and no cleanup of an unowned revision. | High (retry and drift are common) / high (duplicate or unapproved effects) → high. |
| **TM-006 Partition or heartbeat loss allows split effects** (B3, B4, B6). A worker has yet to learn a change of authority, or an old frame arrives after reconnect. | Mutation fence and lease contracts plus simulated skew, delay and replay tests. The harness can give workers the replacement authority immediately. | One control voter and no election (D2). Retain already accepted workload and local recovery. New remote effects require an authenticated session, unexpired worker-local authority and a matching persisted fence. Control uses configurable Ready/NotReady/Unknown grace and does not infer mutation authority from a missed heartbeat. Reconnect reconciles persisted generations before new work. | **V3-57-delayed-authority**. Delay the authenticated replacement snapshot across a partition. Before delivery, verify pending work is bounded by the prior locally valid authority and cannot extend its own lease or claim the replacement. Let the worker-local lease expire and reject the delayed request before receiving the replacement. After delivery and reboot, reject the stale fence independently of expiry. Retain accepted work and refuse stale cleanup. | High (delay, loss, or sleep is expected) / high (duplicate effects or cluster loss) → high. |
| **TM-007 Listener exhaustion or unsafe frame admission** (B3). An untrusted connection or authenticated peer presents too much data or starves heartbeats with bulk traffic. | Existing local node-agent and session codecs have bounded contracts. Their limits do not establish the new link limit. | V3-22/V3-23/V3-56 bind the intended interface and allowlist, cap frame sizes, stream counts and queues, rate-limit and time out handshakes and idle peers, and reserve control progress. | **V3-57-link-bounds**. Feed oversized, truncated and malformed frames through each decoder harness. Exercise stream saturation and a bulk transfer. Verify bounded resources, clean cancellation and progress of control and heartbeats. | High (network-facing) / high (loss of control and visibility) → high. |
| **TM-008 Placement violates failure domain or host ownership** (B4). Stale capacity, misleading labels or a lost node moves stateful or host-bound resources. | Existing scheduler accepts node snapshots, and local admission checks its own capacity. Storage attachment contracts retain node IDs. | D9/D13/D15/D20 use per-node capacity and topology, protect reserved labels, bind volumes by node and co-location, pin bind mounts, `hostAccess`, and file secret references to the control Mac. Keep automatic re-placement off by default, always refuse it for stateful services, and report worker admission refusals. | **V3-57-placement-ownership**. Evaluate skewed capacity, duplicate domains, a partition and a stateful or host-bound workload. Verify refusal or placement on the owning node. With the stateless flag on, verify distinct placement IDs and the documented at-least-once behavior. | Medium (placement drift and outage are plausible) / high (state loss or inappropriate host access) → high. |
| **TM-009 Local Network consent lost or bypassed** (B2, B3, B7). A denial or signed upgrade looks like a dead worker and triggers unintended recovery. | V3-14 spike and signed VM runbook are measurement paths. A loopback link gives no consent evidence. | D8/D16 explicitly enroll on every Mac, distinguish Local Network denial from transport, TLS and ordinary unreachability, and surface the signed-upgrade outcome and re-consent requirement. Preserve configured role and existing placements. | **V3-57-local-network-denied**. Inject the denial condition and verify no unauthorized fallback or automatic replacement. Use V3-14's signed two-account/VM proof to check attribution, denial, enable, restart and update. | Medium (first run and update prompt are unresolved) / medium (availability and consent) → medium. |
| **TM-010 Cloud or telemetry boundary leaks data** (B3, B6, B7). A background relay or diagnostic path transmits cluster data outside the owned Macs. | Local event and diagnostics behavior uses retained SQLite and local reads. ADR 0018 limits control to the local Mac. | D2/D5/D7/D14 retain private local stores and direct links with no hosted control, relay, policy or audit destination. Explicitly scoped image pulls remain a separate operator-authorized external flow. | **V3-57-local-data-boundary**. Observe egress from join, denied mutation, event read and diagnostics on isolated fixtures. Verify that only configured peer traffic leaves the node. Exercise an explicitly approved image pull separately and verify that it carries no cluster credentials or audit data. | Low (no cloud component in scope) / high (secret or audit disclosure) → medium. |
| **TM-011 Cross-node audit spoofing, leakage or lost history** (B1, B3, B6). A worker replays another node's record, supplies secret-bearing text or removes the cursor anchor. | Local event cursor carries event ID and SHA-256 and makes retention gaps explicit. Remote intents exclude raw sensitive inputs. | V3-30/V3-55 scope projections by authenticated node, keep audit chains separate, correlate control intent and actual worker effects with `clusterOperationUUID`, and redact at ingestion and export. Track retention gaps and stop on digest mismatch. | **V3-57-audit-identity-redaction**. Inject a cross-node event, duplicate, modified cursor anchor and redaction markers. Verify refused misattribution, no duplicate semantic event, a visible gap and no sensitive data in either ledger, logs or diagnostics. | Medium (hostile or faulty worker reports are plausible) / high (lost accountability or leakage) → high. |
| **TM-012 Restore resurrects removed authority** (B2, B4, B6). An older snapshot predates a revocation, grant withdrawal or accepted worker generation. | Existing SQLite backup and checked migrations protect local state. Fence evaluator rejects a stale proof against newer locally known authority. | D2/V3-68 enter recovery hold, reconcile reachable workers and fence counters, keep offline workers held, and deny every uncertain node/grant until explicitly reauthorized. Loss of the CA Keychain requires new cluster identity and re-enrollment. | **V3-57-restore-recovery-hold**. Restore after revocation and grant withdrawal with one worker ahead and another offline. Verify mutation and secret delivery stay blocked, explicit reauthorization is scoped, and a store alone cannot restore a lost CA. | Medium (backup restore is a normal recovery path) / high (revival of withdrawn access) → high. |
| **TM-013 Service routing crosses projects** (B3, B5). A workload or peer asks for an unauthorized stream or delivers a misbound socket or endpoint. | Local helper and service tunnel have authenticated local boundaries. Cluster handoff and receiving allowlist require implementation. | V3-42–V3-45/V3-49 bind source node, project, service, port and ready replica at the receiver. Verify helper UID and code identity, reject duplicate gateway port bindings and keep node-local subnets unrouted. | **V3-57-service-stream-binding**. Deny a valid node using another project's endpoint, an unknown helper target, a port collision and UDP. Check no connection to the replica and a scoped denial event. | Medium (peer-owned workloads can request routes) / high (cross-project access) → high. |
| **TM-014 Secret reaches a disallowed node or generation** (B3, B4). A manifest, stale policy or replay redirects a credential. | Remote intents exclude raw secret values. Local lifecycle admission already resolves environment and file references against local boundaries. | D11/V3-53 require an operator grant, hard scheduling filter and separate authorized stream. Bind Keychain entries to project, resource, generation, service and key. Remove them on generation end or leave. Audit names only. | **V3-57-secret-grant-binding**. Refuse delivery to an ungranted node, a different project, or an ended generation. Verify no Keychain entry, injected value or log disclosure. Verify authorized lifecycle cleanup with a disposable binding. | Medium (secrets are needed across nodes) / high (credential disclosure) → high. |
| **TM-015 Untrusted image or replayed trust record** (B3, B4, B7). A mutable reference or another node's attestation is used at create time. | Existing local image trust pre-start check uses evidence for the requested artifact. | V3-29/V3-54 verify the local image digest against a record bound to digest, policy, node, control identity and operation UUID. Lifecycle effects do not pull, and workers do not read controller trust files. | **V3-57-delegated-image-binding**. Refuse unsigned, wrong digest, wrong node, wrong policy and replayed records. Verify zero pulls and zero creates on refusal. | Medium (registries and artifacts are outside the trust boundary) / high (untrusted workload executes) → high. |
| **TM-016 Version skew gains mutation or triggers re-placement** (B3, B4). Different binaries interpret the same messages differently during an upgrade. | The plan defines exact-release gating. Existing session contracts provide source coverage only. | D16/V3-73 permit observation-only skew sessions. Deny assignments, service streams and secrets and exclude skewed workers from re-placement. | **V3-57-skew-observation-only**. Present a supported mismatched release, verify status and heartbeat, then verify denied assignment, secret and service requests. Reopen on equal release and check accepted work is preserved. | High (upgrades are expected) / high (incompatible effects) → high. |
| **TM-017 Test runtime enters a release** (B8). A production payload accidentally includes the recording adapter and can misreport workload effects. | D19 defines a compile-time feature and trusted artifact verification. [Release process](../release/RELEASE_PROCESS.md) | V3-19 limits the recorder to an explicit development build and rejects production payloads containing its provider ID or symbols. | **V3-57-signed-runtime-boundary**. Bind the V3-19 check to the exact signed artifact. Assert it passes for the production payload and fails for a development payload with the recorder. | Low (requires a build or gate error) / high (false runtime effect evidence) → medium. |

### Roadmap coverage

[Section 12 of the implementation plan](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#12-governance-compliance)
defines the platform expansion requirements. Each listed threat maps to its
V3-57 case in the table above.

| Section 12 requirement | Design or verification |
|---|---|
| Product placement, protocol and explicit non-goals | ADR 0018, D1, D7, B3 and scope |
| State authority, locking, idempotency, migration, backup, recovery and rollback | D2–D4, D15, V3-20, V3-64 and V3-68. Apply the checksummed migration in one transaction. Rollback restores a snapshot under the recovery hold. TM-005, TM-006 and TM-012. |
| Host identity, enrollment, membership, revocation and encrypted transport | D7, D8 and D16. TM-001–TM-003, TM-007 and TM-016. |
| Supported and rejected host operations, policy and authorization by operation class | The section 1 capability matrix defines supported and refused operations. D5, D9–D14, D20 and V3-50 define effect and scheduler authorization. TM-004, TM-005, TM-008 and TM-011–TM-015. |
| Resource policy, capacity, placement and failure domains | D9, D13, D15 and D20. TM-006 and TM-008. |
| Trusted computing boundary and operator consent on each Mac | B1–B8, D5, D6, D8 and D16. TM-001, TM-002, TM-004 and TM-009. |
| Heartbeats, partitions, split-brain, leases and manual recovery | D2 and D15. TM-003, TM-006, TM-009 and TM-012. |
| Cloud and telemetry boundary, retention, audit and redaction | D2, D5, D7 and D14. TM-010 and TM-011. |
| Disposable proof, approved image pulls and public support claims | D19, V3-74, the [test strategy](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#7-test-strategy) and the residual risk criteria below. TM-010, TM-015 and TM-017. |
| Maintainer authorization for cluster architecture | [ADR 0018](adr-0018-multi-mac-cluster-mode.md) records V3-12. |

## Verification and residual risk

### Verification evidence

- V3-57 owns the test IDs above. Use deterministic codec and authorization cases and the V3-18 harness for delay, duplication, reordering, restart and skew. Record the end-to-end case when its owning issue supplies the real boundary.
- For TM-006, verify authority delivery over the link and the interval before the worker learns the newer authority. The simulated harness covers local expiry and rejection of the old fence after replacement. A disconnected worker may keep accepted work. Enabling stateless re-placement can temporarily run more than one replica until reconciliation. [Simulated cluster tests](../../Tests/HostwrightDaemonTests/SimulatedClusterHarnessTests.swift)
- For TM-009, use the V3-14 signed proof with fresh consent state on each test account. Prompt attribution and persistence depend on that proof. For TM-001, TM-002, TM-003 and TM-007, verify both directions over the V3-91 transport and retain the exact configuration and denial outcomes.
- For TM-007, V3-56 supplies in-process decoder fuzz and seed replay. The transport, authorization and resource bounds also need their respective behavioral tests. [V3-56 and V3-57](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#6-work-plan)
- Use isolated stores, Keychains and owned fixtures. Follow the named-image approval and obtain separate approval for other pulls. Apply the signed-artifact check under V3-19. [Test strategy](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#7-test-strategy)
- Log bounded denial reason codes and correlation IDs, including the node and operation when authenticated. Treat tokens, secret values and untrusted payload text as sensitive inputs to diagnostics.

### V3-57 regression selectors

Run these with `swift test --filter '<selector>'` on the test-runtime build.
The named cases exercise temporary stores, in-memory credentials, and loopback
transport. Use the matching V3-57 ID when recording the result. The evidence
boundary column identifies what still needs a different environment or artifact.

| Threat | Local selector | What the case verifies | Evidence boundary |
|---|---|---|---|
| TM-001 | `ClusterMembershipTests/testJoinAddsLearnerAndRejectsStaleDuplicateTokensAndIdentityReuse` | Duplicate and stale tokens and reused identity are refused. | Signed enrollment with isolated credentials, including concurrent use and restart. |
| TM-002 | `ClusterCertificateTrustTests/testWrongAuthorityAndRevokedPeerFailClosed` | The trust contract refuses the wrong CA and a revoked peer. | Run both peer roles through the installed enrollment and transport paths. |
| TM-003 | `ClusterWorkerRemovalQUICInMemoryTests/testRevokedWorkerLosesLiveStreamsAndOnlyCleanupCanReconnect` | Removal closes existing streams and restricts a subsequent connection to cleanup. | Verify native reset preserves unrelated workloads on the installed worker. |
| TM-004 | `ClusterRemoteOperationAdmissionTests/testIntentDesiredStateAndSessionBindingsRejectEveryMismatch` | Admission requires exact intent, desired state and session bindings. | Verify operation-class authorization on the signed build. |
| TM-005 | `SimulatedClusterHarnessTests/testCrashAfterRecordingRecoversWithoutRepeatingCreate` | Replay after a crash avoids a second create effect. | Verify persisted native ownership and changed-plan refusal on the installed worker. |
| TM-006 | `SimulatedClusterHarnessTests/testDelayedOldFenceIsRejectedAndScenarioReplaysDeterministically` | A delayed action with a stale fence stays refused through scenario replay. | Measure authority delivery, expiry and replacement across the physical partition. |
| TM-007 | `ClusterQUICLinkTests/testFrameDecoderRequiresAnExactBoundedPayload` and `ClusterListenerDecoderCorpusTests/testListenerDecodersRejectTruncatedFramesAndNoncanonicalRecords` | Frame bounds and canonical listener records are checked before dispatch. | Verify resource bounds while sustained bulk traffic shares the installed link. |
| TM-008 | `ClusterHostBoundPlacementTests/testSchedulerPinsOnlyHostBoundReplicasAndExplainsEveryRejectedFeature` and `ClusterPlacementTests/testWorkerRejectsHostBindAndSplitVolumePlacement` | Host-bound placements are pinned and workers refuse bind mounts and split volumes. | Verify native stateful placement under partition and distinct IDs when stateless replacement is enabled. |
| TM-009 | `ClusterNodeListenerPolicyTests/testBindRequiresAnExplicitAddressOnTheNamedInterface` | Listener configuration requires an explicit address on the named interface. | Signed Local Network attribution, denial, enable, restart and upgrade. |
| TM-010 | `ClusterRemoteEventRepositoryTests/testRemoteEventsPageAndMirrorIndependentWorkerCursors` and `DaemonClusterImagePullTests/testNodeImagePullBindsTheWorkerAndWithholdsAReceiptAfterOperatorChange` | Event cursors are retained per worker and the image path checks current operator and worker scope. | Isolated egress capture of enrollment, denied mutation, event reads, diagnostics and a separately approved pull. |
| TM-011 | `ClusterRemoteEventRepositoryTests/testRemoteEventIngestRejectsWrongDigestAndRotatedLeafWithoutAdvancing` and `testRemoteRetentionGapAndDigestMismatchProduceOnlyControllerNotices` | A digest mismatch or changed credential leaves the cursor in place. Retention loss is surfaced safely. | Scan all signed rehearsal output surfaces for the disposable secret. |
| TM-012 | `DaemonClusterMeasuredRosterTests/testRestoredControlStoresAnAheadWorkersInventoryWithoutRestoringRevokedSecretGrants` and `testRestoredControlCannotReceiveInventoryAfterRevocationDuringAudit` | Recovery reads an ahead worker without restoring a grant and refuses a worker revoked during the attempt. | Verify offline-worker hold, scoped reauthorization and loss of the original CA in the installed rehearsal. |
| TM-013 | `DaemonClusterServiceRelayTests/testRelayUsesExactSourceAssignmentAndClosesBothStreamsOnRevocation` and `ClusterServiceNetworkPreflightTests/testPreviewRejectsInvalidGatewayPlansBeforeDialing` | Enrolled relay enforces project, source assignment and port. Preflight refuses ambiguous gateways and cross-node UDP. | Verify production helper identity and physical scoped handoff. |
| TM-014 | `DaemonClusterSecretDispatchTests/testPolicyGatesPlacementAndValueDeliveryAcrossAnEnrolledLink` and `ClusterWorkerSecretStagingTests/testConfirmedWorkerSecretDeliveryActivatesAndRevokesExactGeneration` | Grant withdrawal holds execution. Lost receipts recover without another stored item. Cleanup removes the exact generation binding. | Verify installed isolated Keychain activation and cleanup. |
| TM-015 | `HostwrightStateTests/testClusterDelegatedImageTrustRejectsReplayAndStaleAssignmentAtomically` and `RegistryTrustExecutionTests/testVerifyPersistsExactEvidenceAndStatusReadsIt` | Replayed records and stale assignment bindings cause no durable change. The controller refuses an unsigned digest after verifying and delegating the signed digest. | Verify the installed image trust path across wrong digest, node and policy cases. |
| TM-016 | `ClusterEnrolledHeartbeatInMemoryTests/testHeartbeatAndEventsRejectMismatchedTracesAndKeepLegacyPeersObservable` and `DaemonClusterVersionSkewTests/testSkewedWorkerKeepsObservationsAndResumesAssignmentsAfterMatchingReconnect` | Legacy and skewed peers remain observable. A skewed worker refuses generation and image requests, then recovers assignment access on a matching release. | Run an installed skew and equal-release recovery with assignment, secret and service requests. |
| TM-017 | `TestRuntimeFlavorTests/testNormalProviderCatalogStaysClosed` and `python3 scripts/check-test-runtime-artifact.py --self-test` | The normal catalog excludes the recording provider. The scanner distinguishes clean and recording fixtures. | Produce and scan an exact signed v0.0.3 archive and retain its digest-bound receipt. |

### Signed network and physical qualification

The local cases use temporary state, isolated Keychains, and loopback QUIC where needed. V3-14 records signed Local Network attribution and consent across installation, restart, and upgrade. Record cross-host transport and partition results for the network path exercised in T3. T4 requires physical Macs, the exact signed artifact digest and node roster, and sealed scenario evidence. [Test strategy](../roadmap/v0.0.3/IMPLEMENTATION_PLAN.md#7-test-strategy) · [Evidence rules](../reference/testing-evidence.md)

## Criticality and review paths

Treat control-CA or control-authority compromise, unauthenticated arbitrary
effects, and broad secret disclosure as critical. Treat cross-project access,
unconfirmed destructive effects, stale membership, or loss of the control
lane as high. Scoped denial, recoverable consent issues and bounded metadata
exposure are medium. Noisy probes that fail before allocating material
resources or local diagnostics that contain only bounded health status are low.

| Path | Review focus |
|---|---|
| [Cluster contracts](../../Sources/HostwrightCluster/) and [tests](../../Tests/HostwrightClusterTests/) | Check certificate identity, role, deadlines, revocation, replay and fence inputs before wiring the network transport. TM-001–TM-007, TM-012 and TM-016. |
| [Local peer authentication](../../Sources/HostwrightControlSecurity/ControlPeerAuthenticator.swift) and [runtime activation](../../Sources/HostwrightRuntime/RuntimeActivationAuthority.swift) | Preserve local credential and effect checks in standalone and worker modes. TM-004 and TM-005. |
| [Hostwright daemon](../../Sources/HostwrightDaemon/) and [simulated cluster tests](../../Tests/HostwrightDaemonTests/SimulatedClusterHarnessTests.swift) | Review session-to-runtime handoff, authority delivery, scheduling and recovery on both peers. TM-004–TM-009, TM-012 and TM-016. |
| [Runtime sources](../../Sources/HostwrightRuntime/) and [reconciler sources](../../Sources/HostwrightReconciler/) | Check local ownership, image trust and the exact unit of assignment and cleanup. TM-005, TM-008, TM-014 and TM-015. |
| [Events contract](../reference/events.md) and [networking boundary](../architecture/networking-boundary.md) | Check locally retained evidence, diagnostic egress, and service isolation. TM-010, TM-011 and TM-013. |
