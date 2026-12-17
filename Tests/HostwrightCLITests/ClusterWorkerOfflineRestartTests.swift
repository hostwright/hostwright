import CryptoKit
import Foundation
import HostwrightControlPlane
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightObservability
import HostwrightReconciler
import HostwrightRuntime
import HostwrightSecrets
import HostwrightStorage
import Synchronization
@testable import HostwrightState
@testable import HostwrightCLI
import XCTest

final class ClusterWorkerOfflineRestartTests: XCTestCase {
    func testOfflineWorkerRestartsOneExactExitAndHoldsOtherReplicas() throws {
        try withFixture { fixture in
            let offline = try OfflineRestartFixture(fixture: fixture)
            let steady = try XCTUnwrap(fixture.store.ownership.loadAll().first { $0.serviceName == "steady" })
            let runtime = try offline.environment.runtimeAdapterForProvider(.appleContainerization)
            let before = try fixture.wait { try await runtime.inventory() }
            let running = try XCTUnwrap(before.containers.first { $0.name == steady.resourceIdentifier })
            XCTAssertEqual(running.lifecycle, .running)

            let reopened = SQLiteStateStore(configuration: fixture.store.configuration)
            XCTAssertEqual(try fixture.wait {
                try await ClusterWorkerLifecyclePlanning.resumePersistedProjects(
                    store: reopened, after: nil, credential: offline.credential, requireOrdinaryMode: {}
                ) { _ in ClusterWorkerLifecyclePlanning(environment: offline.environment) }
            }, offline.project)
            XCTAssertFalse(try fixture.wait { try await offline.reconcile() })
            let starts = try fixture.wait { await offline.helper.starts() }
            XCTAssertEqual(starts.count, 1)
            let start = try XCTUnwrap(starts.first)
            XCTAssertEqual(start.payload.expectedExitedInstance, offline.exactExit)
            XCTAssertEqual(start.payload.resourceUUID, offline.exactOwner.resourceUUID)
            XCTAssertEqual(start.payload.expectedOwnership?.fencingToken, offline.exactOwner.fencingToken)
            XCTAssertEqual(start.mutationContext?.fencingToken, offline.exactOwner.fencingToken)
            let attempts = try fixture.store.restartAttempts.loadProject("project-demo")
            XCTAssertEqual(attempts.filter(\.admitted).map(\.serviceName), ["api"])
            XCTAssertEqual(attempts.first?.operationID, start.mutationContext?.operationID)

            let after = try fixture.wait { try await runtime.inventory() }
            let restarted = try XCTUnwrap(after.containers.first { $0.name == offline.exactOwner.resourceIdentifier })
            XCTAssertEqual(restarted.lifecycle, .running)
            XCTAssertNotEqual(restarted.runtimeID, offline.exactExit.runtimeInstanceID)
            XCTAssertEqual(after.containers.first { $0.name == steady.resourceIdentifier }, running)
        }
    }

    func testServiceEndpointRequiresTheDeclaredPortAndExactRunningAssignment() throws {
        try withFixture { fixture in
            let offline = try OfflineRestartFixture(fixture: fixture, steadyServicePort: true)
            let current = try XCTUnwrap(ClusterWorkerAssignmentJournal(store: fixture.store).current(project: offline.project))
            let steady = try XCTUnwrap(fixture.store.ownership.loadAll().first { $0.serviceName == "steady" })
            let placement = try XCTUnwrap(steady.clusterPlacement)
            let target = try ClusterDependencyTarget(projectUUID: offline.project, nodeUUID: current.nodeUUID,
                placementID: placement.placementID, placementEpoch: placement.epoch, assignmentGeneration: current.binding.generation)
            let collector = ClusterAssignedReadinessCollection(store: fixture.store, runtime: offline.environment.runtimeAdapterForProvider)
            func endpoint(service: String, port: UInt16, source: UUID = offline.authority.controlNodeUUID) throws
                -> ClusterAssignedReadinessCollection.VerifiedServiceEndpoint {
                try fixture.wait {
                    try await collector.serviceEndpoint(target, binding: current.binding, operationUUID: current.clusterOperationUUID,
                        sourceNodeUUID: source, serviceName: service, port: port, authority: offline.authority)
                }
            }
            XCTAssertThrowsError(try endpoint(service: "steady", port: 81)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
            }
            XCTAssertThrowsError(try endpoint(service: "api", port: 80)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
            }
            XCTAssertThrowsError(try endpoint(service: "steady", port: 80, source: UUID())) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
            }
            let verified = try endpoint(service: "steady", port: 80)
            XCTAssertEqual(verified.owner, steady)
            XCTAssertEqual(verified.native.lifecycle, .running)
            XCTAssertEqual(verified.assignment.binding, current.binding)
            XCTAssertFalse(verified.requiresReadiness)
            XCTAssertEqual(try fixture.wait { await offline.helper.regularObservations() }, 0)

            let journal = ClusterWorkerAssignmentJournal(store: fixture.store)
            try journal.recordServiceStreamDenial(binding: current.binding, operation: current.clusterOperationUUID,
                authority: offline.authority, requireLiveSession: {})
            let forgedOperation = UUID()
            try journal.recordServiceStreamDenial(binding: current.binding, operation: forgedOperation,
                authority: offline.authority, requireLiveSession: {})
            XCTAssertThrowsError(try journal.recordServiceStreamDenial(binding: current.binding, operation: current.clusterOperationUUID,
                authority: offline.authority, requireLiveSession: { throw CancellationError() }))
            let denials = try fixture.store.events.loadAll().filter { $0.type == ClusterEventKind.serviceStreamDenied.rawValue }
                .compactMap(ClusterEventPayload.decode)
            XCTAssertEqual(denials.count, 2)
            XCTAssertTrue(denials.contains { $0.clusterOperationUUID == current.clusterOperationUUID })
            XCTAssertFalse(denials.contains { $0.clusterOperationUUID == forgedOperation })
            XCTAssertEqual(Set(denials.map(\.nodeUUID)), [offline.authority.nodeUUID])
        }
    }

    func testOfflineRestartSkipsAnOpenedDisruptionAndRestartsTheOtherReplica() throws {
        try withFixture { fixture in
            let offline = try OfflineRestartFixture(fixture: fixture, steadyExited: true)
            let current = try XCTUnwrap(ClusterWorkerAssignmentJournal(store: fixture.store).current(project: offline.project))
            let steady = try XCTUnwrap(fixture.store.ownership.loadAll().first { $0.serviceName == "steady" })
            let timestamp = Int64(Date().timeIntervalSince1970 * 1_000)
            let openedPermit = UUID().canonical
            let expiredPermit = UUID().canonical
            let seal = String(repeating: "d", count: 64)
            for (permit, owner) in [(openedPermit, offline.exactOwner), (expiredPermit, steady)] {
                let placement = try XCTUnwrap(owner.clusterPlacement)
                let opened = permit == openedPermit
                try fixture.store.withValidatedConnection { connection in
                    try connection.run("""
                        INSERT INTO cluster_worker_disruption_receipts (
                            permit_uuid, assignment_uuid, placement_id, mode, dispatch_sha256,
                            previous_resource_uuid, opened_at_ms, expired_unopened_at_ms
                        ) VALUES (?, ?, ?, 'rollout', ?, ?, ?, ?)
                        """, bindings: [.text(permit), .text(current.binding.assignmentUUID.canonical), .text(placement.placementID.canonical),
                            .text(seal), .text(owner.resourceUUID), opened ? .int64(timestamp) : .null, opened ? .null : .int64(timestamp)])
                }
            }
            XCTAssertTrue(try fixture.wait { try await offline.reconcile() })
            XCTAssertFalse(try fixture.wait { try await offline.reconcile() })
            XCTAssertEqual(try fixture.wait { await offline.helper.starts().map(\.payload.resourceUUID) }, [steady.resourceUUID])
            XCTAssertEqual(try fixture.store.restartAttempts.loadProject("project-demo").filter(\.admitted).map(\.serviceName), ["steady"])
            let runtime = try offline.environment.runtimeAdapterForProvider(.appleContainerization)
            let inventory = try fixture.wait { try await runtime.inventory() }
            let held = try XCTUnwrap(inventory.containers.first { $0.name == offline.exactOwner.resourceIdentifier })
            XCTAssertEqual(held.runtimeID, offline.exactExit.runtimeInstanceID)
            XCTAssertEqual(held.lifecycle, .exited)
            let receipt = try fixture.store.withValidatedConnection(readOnly: true) {
                try $0.query("SELECT opened_at_ms FROM cluster_worker_disruption_receipts WHERE permit_uuid = ?", bindings: [.text(openedPermit)])
            }
            XCTAssertEqual(receipt, [[String(timestamp)]])
        }
    }

    func testPartitionedWorkerRestartsIndependentReplicaFromPlanWithRemoteReadinessGate() throws {
        try withFixture { fixture in
            let offline = try OfflineRestartFixture(fixture: fixture, withRemoteDependency: true)
            let journal = ClusterWorkerAssignmentJournal(store: fixture.store)
            let accepted = try XCTUnwrap(journal.current(project: offline.project))
            let group = try XCTUnwrap(fixture.store.operationGroups.latest(groupIdempotencyKey: accepted.binding.nodePlanSHA256))
            let plan = try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted)
            XCTAssertEqual(plan.clusterScope?.remoteGates.count, 1)
            let owners = try fixture.store.ownership.loadAll()
            let gated = try XCTUnwrap(owners.first { $0.serviceName == "gated" })
            let steady = try XCTUnwrap(owners.first { $0.serviceName == "steady" })
            let runtime = try offline.environment.runtimeAdapterForProvider(.appleContainerization)
            let before = try fixture.wait { try await runtime.inventory() }
            let gatedExit = try XCTUnwrap(before.containers.first { $0.name == gated.resourceIdentifier })
            let running = try XCTUnwrap(before.containers.first { $0.name == steady.resourceIdentifier })
            XCTAssertEqual(gatedExit.lifecycle, .exited)
            XCTAssertEqual(running.lifecycle, .running)

            XCTAssertTrue(try fixture.wait { try await offline.reconcile() })
            XCTAssertFalse(try fixture.wait { try await offline.reconcile() })

            let starts = try fixture.wait { await offline.helper.starts() }
            XCTAssertEqual(starts.map(\.payload.resourceUUID), [offline.exactOwner.resourceUUID])
            XCTAssertEqual(starts.first?.payload.expectedExitedInstance, offline.exactExit)
            let after = try fixture.wait { try await runtime.inventory() }
            XCTAssertEqual(after.containers.first { $0.name == steady.resourceIdentifier }, running)
            XCTAssertEqual(after.containers.first { $0.name == gated.resourceIdentifier }, gatedExit)
            XCTAssertEqual(after.containers.first { $0.name == offline.exactOwner.resourceIdentifier }?.lifecycle, .running)
        }
    }

    func testOfflineRestartCanResumeAfterInventoryFailsBeforeHelperDispatch() throws {
        try withFixture { fixture in
            let offline = try OfflineRestartFixture(fixture: fixture)
            try fixture.wait { await offline.helper.failInventoryRequest(2) }
            XCTAssertThrowsError(try fixture.wait { try await offline.reconcile() })
            XCTAssertTrue(try fixture.wait { await offline.helper.starts().isEmpty })
            let reopened = ClusterWorkerExitedRestart(
                store: SQLiteStateStore(configuration: fixture.store.configuration), environment: offline.environment
            )
            XCTAssertTrue(try fixture.wait {
                try await reopened.reconcile(project: offline.project, credential: offline.credential, requireOrdinaryMode: {})
            })
            let starts = try fixture.wait { await offline.helper.starts() }
            XCTAssertEqual(starts.count, 1)
            XCTAssertEqual(starts.first?.payload.expectedExitedInstance, offline.exactExit)
            XCTAssertEqual(try fixture.store.restartAttempts.loadProject("project-demo").filter(\.admitted).count, 1)
        }
    }

    func testClaimedOfflineRestartWithUncertainReplyDoesNotDispatchAgain() throws {
        try withFixture { fixture in
            let offline = try OfflineRestartFixture(fixture: fixture, startReply: .lostBeforeEffect)
            XCTAssertThrowsError(try fixture.wait { try await offline.reconcile() })
            _ = try? fixture.wait { try await offline.reconcile() }
            let starts = try fixture.wait { await offline.helper.starts() }
            XCTAssertEqual(starts.count, 1)
            XCTAssertEqual(starts.first?.payload.expectedExitedInstance, offline.exactExit)
            let attempts = try fixture.store.restartAttempts.loadProject("project-demo")
            XCTAssertEqual(attempts.filter(\.admitted).map(\.serviceName), ["api"])
        }
    }

    func testConsumedOfflineRestartSkipsItsOldBudgetAndRestartsIndependentReplica() throws {
        try withFixture { fixture in
            let offline = try OfflineRestartFixture(fixture: fixture, startReply: .lostBeforeFirstEffect, steadyExited: true)
            let steady = try XCTUnwrap(fixture.store.ownership.loadAll().first { $0.serviceName == "steady" })
            XCTAssertThrowsError(try fixture.wait { try await offline.reconcile() })
            XCTAssertEqual(try fixture.wait { await offline.helper.starts() }.map(\.payload.resourceUUID),
                           [offline.exactOwner.resourceUUID])
            try fixture.store.withValidatedConnection { connection in
                try connection.run("""
                    UPDATE restart_policy_state SET status = 'operatorHold', hold_token = ?
                    WHERE project_id = 'project-demo' AND service_name = 'api'
                    """, bindings: [.text(String(repeating: "a", count: 64))])
            }
            let reopened = ClusterWorkerExitedRestart(
                store: SQLiteStateStore(configuration: fixture.store.configuration), environment: offline.environment
            )
            XCTAssertTrue(try fixture.wait {
                try await reopened.reconcile(project: offline.project, credential: offline.credential, requireOrdinaryMode: {})
            })
            XCTAssertFalse(try fixture.wait { try await offline.reconcile() })
            XCTAssertEqual(try fixture.wait { await offline.helper.starts() }.map(\.payload.resourceUUID),
                           [offline.exactOwner.resourceUUID, steady.resourceUUID])
        }
    }

    func testOfflineRestartPreservesItsReservationUntilTheSignedAuditIsAvailable() throws {
        try withFixture { fixture in
            let offline = try OfflineRestartFixture(fixture: fixture, startReply: .lostAfterEffect)
            let audit = RecoveryAuditRecorder(trail: TamperEvidentAuditTrail(
                store: fixture.store, keyStore: InMemoryAuditSigningKeyStore()
            ))
            let runner = ClusterWorkerExitedRestart(store: fixture.store, environment: offline.environment, auditRecorder: audit)
            let assignment = try XCTUnwrap(ClusterWorkerAssignmentJournal(store: fixture.store).current(project: offline.project))
            func reconcile() throws -> Bool {
                try fixture.wait {
                    try await runner.reconcile(project: offline.project, credential: offline.credential, requireOrdinaryMode: {})
                }
            }
            XCTAssertThrowsError(try reconcile()) { XCTAssertEqual($0 as? RecoveryAuditRecorder.Refusal, .unavailable) }
            XCTAssertTrue(try fixture.wait { await offline.helper.starts() }.isEmpty)
            XCTAssertTrue(try reconcile())
            XCTAssertFalse(try reconcile())
            let starts = try fixture.wait { await offline.helper.starts() }
            XCTAssertEqual(starts.count, 1)
            let start = try XCTUnwrap(starts.first)
            let attempts = try fixture.store.restartAttempts.loadProject("project-demo").filter(\.admitted)
            XCTAssertEqual(attempts.count, 1)
            let exported = try audit.trail.exportVerified()
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(exported).health, .healthy)
            let records = try JSONDecoder().decode(AuditExportBundle.self, from: exported).records.map(\.record)
                .filter { $0.reasonCode.hasPrefix("cluster.assignment.offline-restart.") }
            XCTAssertEqual(records.map(\.outcome), ["accepted", "restarted"])
            XCTAssertEqual(Set(records.compactMap(\.requestID)), [try XCTUnwrap(start.mutationContext?.operationID)])
            XCTAssertEqual(Set(records.compactMap(\.operationRef)), [assignment.clusterOperationUUID.uuidString.lowercased()])
            XCTAssertEqual(Set(records.compactMap(\.planRef)), ["sha256:\(assignment.binding.nodePlanSHA256)"])
            let digestInput = try JSONSerialization.data(withJSONObject: [
                "binding": JSONSerialization.jsonObject(with: ControlPlaneCanonicalJSON.encode(assignment.binding)),
                "resourceUUID": offline.exactOwner.resourceUUID,
                "resourceGeneration": offline.exactOwner.resourceGeneration,
                "fencingToken": offline.exactOwner.fencingToken,
                "expectedExitedInstance": JSONSerialization.jsonObject(with: ControlPlaneCanonicalJSON.encode(offline.exactExit)),
            ], options: [.sortedKeys, .withoutEscapingSlashes])
            let digest = SHA256.hash(data: digestInput).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(records.map(\.payloadDigest), ["sha256:\(digest)", "sha256:\(digest)"])
        }
    }

    func testOfflineRestartCannotReportSuccessAfterRemovalHoldBegins() throws {
        for startReply in [OfflineRestartHelper.StartReply.received, .lostAfterEffect] {
            try withFixture { fixture in
                let ordinary = Mutex(true)
                let offline = try OfflineRestartFixture(fixture: fixture, startReply: startReply, afterStart: {
                    ordinary.withLock { $0 = false }
                })
                let audit = TamperEvidentAuditTrail(store: fixture.store, keyStore: InMemoryAuditSigningKeyStore())
                let runner = ClusterWorkerExitedRestart(store: fixture.store, environment: offline.environment, auditRecorder: audit)
                func reconcile() throws -> Bool {
                    try fixture.wait {
                        try await runner.reconcile(project: offline.project, credential: offline.credential, requireOrdinaryMode: {
                            guard ordinary.withLock({ $0 }) else { throw ClusterAssignmentStateError.invalidAuthority }
                        })
                    }
                }
                XCTAssertThrowsError(try reconcile()) {
                    XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
                }
                let records = try JSONDecoder().decode(AuditExportBundle.self, from: audit.exportVerified()).records.map(\.record)
                    .filter { $0.reasonCode.hasPrefix("cluster.assignment.offline-restart.") }
                XCTAssertEqual(records.map(\.outcome), ["accepted", "unconfirmed"])

                ordinary.withLock { $0 = true }
                XCTAssertFalse(try reconcile())
                XCTAssertEqual(try fixture.wait { await offline.helper.starts().count }, 1)
            }
        }
    }

    func testLostOfflineRestartReplyVerifiesTheExactRunningSuccessorWithoutAnotherStart() throws {
        try withFixture { fixture in
            let offline = try OfflineRestartFixture(fixture: fixture, startReply: .lostAfterEffect)
            XCTAssertTrue(try fixture.wait { try await offline.reconcile() })
            XCTAssertFalse(try fixture.wait { try await offline.reconcile() })
            let starts = try fixture.wait { await offline.helper.starts() }
            let start = try XCTUnwrap(starts.first)
            XCTAssertEqual(starts.count, 1)
            let operation = try XCTUnwrap(start.mutationContext?.operationID)
            let successor = try XCTUnwrap(offline.exactExit.restartSuccessorID(
                resourceUUID: offline.exactOwner.resourceUUID, operationID: operation
            ))
            let runtime = try offline.environment.runtimeAdapterForProvider(.appleContainerization)
            let inventory = try fixture.wait { try await runtime.inventory() }
            let restarted = try XCTUnwrap(inventory.containers.first { $0.runtimeID == successor })
            XCTAssertEqual(restarted.lifecycle, .running)
            XCTAssertEqual(restarted.ownership?.fencingToken, offline.exactOwner.fencingToken)
            XCTAssertEqual(try fixture.store.restartAttempts.loadProject("project-demo").filter(\.admitted).count, 1)
        }
    }

    func testRebindingAnUnchangedWorkerPreservesEveryNativeInstanceAndOfflineRestart() throws {
        try assertOfflineRestartAfterRebind(lostReply: false)
    }

    func testUncertainStartIsNotDispatchedAgainAfterTheAssignmentAdvances() throws {
        try assertOfflineRestartAfterRebind(lostReply: true)
    }

    private func assertOfflineRestartAfterRebind(lostReply: Bool) throws {
        try withFixture { fixture in
            let offline = try OfflineRestartFixture(fixture: fixture, startReply: lostReply ? .lostBeforeEffect : .received,
                                                    withRemoteDependency: true, foreignOwnershipMatches: true)
            if lostReply { XCTAssertThrowsError(try fixture.wait { try await offline.reconcile() }) }
            let startsBeforeRebind = try fixture.wait { await offline.helper.starts().map(\.payload.resourceUUID) }
            XCTAssertEqual(startsBeforeRebind, lostReply ? [offline.exactOwner.resourceUUID] : [])
            let journal = ClusterWorkerAssignmentJournal(store: fixture.store)
            let original = try XCTUnwrap(journal.current(project: offline.project))
            let originalMap = try ClusterSupersededStopPlan.placementMap(original.inputs, project: offline.project)
            let destination = UUID()
            func offer(moving service: String) throws -> ClusterAssignmentOffer {
                let replicas = originalMap.replicas.map { replica in
                    guard replica.serviceName == service else { return replica }
                    return ClusterReplicaPlacement(serviceName: service, replicaIndex: replica.replicaIndex,
                                                   nodeUUID: destination, epoch: replica.epoch + 1)
                }
                let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: original.inputs.canonicalManifest,
                    canonicalPlacementMapJSON: String(decoding: try ControlPlaneCanonicalJSON.encode(
                        ClusterPlacementMap(projectUUID: offline.project, replicas: replicas)), as: UTF8.self))
                return try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: offline.project, generation: 2,
                                                  fencingToken: UUID(), inputs: inputs)
            }
            let unrelated = try offer(moving: "remote")
            let unsafe = try offer(moving: "api")
            let operation = UUID()
            let runtime = try offline.environment.runtimeAdapterForProvider(.appleContainerization)
            let worker = ClusterWorkerSupersededStop(store: fixture.store, environment: offline.environment)
            let inventory = try fixture.wait { try await runtime.inventory() }
            let regularObservations = try fixture.wait { await offline.helper.regularObservations() }
            let owners = try fixture.store.ownership.loadAll()
            XCTAssertThrowsError(try fixture.wait {
                try await worker.preview(unsafe, operation: operation, predecessor: original.binding, previousOperation: original.clusterOperationUUID,
                                         timeoutSeconds: 30, authority: offline.authority, retainsLocalPlacements: true)
            }) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidBinding)
            }
            let plan = try fixture.wait {
                try await worker.preview(unrelated, operation: operation, predecessor: original.binding, previousOperation: original.clusterOperationUUID,
                                         timeoutSeconds: 30, authority: offline.authority, retainsLocalPlacements: true)
            }
            XCTAssertEqual(Set(plan.nodes.map(\.resourceUUID)), Set(owners.map(\.resourceUUID)))
            XCTAssertTrue(plan.nodes.allSatisfy { $0.action == .verify })
            for expected: LifecycleSagaExecutionStatus in [.succeeded, .alreadySucceeded] {
                let reopened = ClusterWorkerSupersededStop(store: SQLiteStateStore(configuration: fixture.store.configuration), environment: offline.environment)
                let result = try fixture.wait {
                    try await reopened.execute(unrelated, operation: operation, predecessor: original.binding,
                                               previousOperation: original.clusterOperationUUID, timeoutSeconds: 30, confirmation: plan.planSHA256,
                                               authority: offline.authority, retainsLocalPlacements: true, requireLiveSession: {})
                }
                XCTAssertEqual(result.status, expected)
            }
            XCTAssertEqual(try journal.current(project: offline.project)?.binding.generation, 2)
            XCTAssertEqual(try fixture.store.ownership.loadAll(), owners)
            XCTAssertEqual(try fixture.wait { await offline.helper.regularObservations() }, regularObservations)
            XCTAssertEqual(try fixture.wait { try await runtime.inventory() }.containers, inventory.containers)
            XCTAssertTrue(try fixture.wait { await offline.helper.stops().isEmpty })
            XCTAssertEqual(try fixture.wait { await offline.helper.starts().map(\.payload.resourceUUID) }, startsBeforeRebind)
            if lostReply {
                XCTAssertThrowsError(try fixture.wait { try await offline.reconcile() })
            } else {
                XCTAssertTrue(try fixture.wait { try await offline.reconcile() })
                XCTAssertTrue(try fixture.wait { try await offline.reconcile() })
            }
            XCTAssertFalse(try fixture.wait { try await offline.reconcile() })
            let restarts = try fixture.wait { await offline.helper.starts() }
            let foreign = try XCTUnwrap(owners.first { $0.serviceName == "foreign" })
            XCTAssertEqual(restarts.map(\.payload.resourceUUID), [offline.exactOwner.resourceUUID, foreign.resourceUUID])
            XCTAssertEqual(restarts.map(\.payload.expectedOwnership?.fencingToken),
                           [offline.exactOwner.fencingToken, foreign.fencingToken])
            XCTAssertEqual(try journal.current(project: offline.project)?.binding.generation, 2)
        }
    }

    func testDrainStopsLastReplicaWithoutGrantingReadinessAuthorityOnDestination() throws {
        try withFixture { fixture in
            let offline = try OfflineRestartFixture(fixture: fixture, manifest: """
            version: 3
            project: demo
            services:
              api:
                image: local/demo:latest
                restart: {policy: on-failure}
                resources:
                  requests: {cpus: 1, memory: 512MiB}
                  limits: {cpus: 1, memory: 512MiB}
            """)
            XCTAssertTrue(try fixture.wait { try await offline.reconcile() })
            let journal = ClusterWorkerAssignmentJournal(store: fixture.store)
            let prior = try XCTUnwrap(journal.current(project: offline.project))
            let replacement = ClusterPlacementMap(projectUUID: offline.project, replicas: [
                ClusterReplicaPlacement(serviceName: "api", replicaIndex: 0, nodeUUID: prior.controlNodeUUID, epoch: 2)
            ])
            let inputs = try ClusterAssignmentRecoveryInputs(
                canonicalManifest: prior.inputs.canonicalManifest,
                canonicalPlacementMapJSON: String(decoding: try ControlPlaneCanonicalJSON.encode(replacement), as: UTF8.self)
            )
            let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: offline.project, generation: 2,
                                                   fencingToken: UUID(), inputs: inputs)
            let operation = UUID()
            let worker = ClusterWorkerSupersededStop(store: fixture.store, environment: offline.environment)
            let plan = try fixture.wait {
                try await worker.preview(offer, operation: operation, predecessor: prior.binding,
                                         previousOperation: prior.clusterOperationUUID, timeoutSeconds: 30, authority: offline.authority)
            }
            XCTAssertEqual(plan.nodes.map(\.resourceUUID), [offline.exactOwner.resourceUUID])
            for expected in [LifecycleSagaExecutionStatus.succeeded, .alreadySucceeded] {
                let result = try fixture.wait {
                    let reopened = ClusterWorkerSupersededStop(
                        store: SQLiteStateStore(configuration: fixture.store.configuration), environment: offline.environment
                    )
                    return try await reopened.execute(offer, operation: operation, predecessor: prior.binding,
                        previousOperation: prior.clusterOperationUUID, timeoutSeconds: 30, confirmation: plan.planSHA256,
                        authority: offline.authority, requireLiveSession: {})
                }
                XCTAssertEqual(result.status, expected)
            }
            XCTAssertEqual(try fixture.wait { await offline.helper.stops().count }, 1)
            let current = try XCTUnwrap(journal.current(project: offline.project))
            XCTAssertThrowsError(try ClusterDependencyFactScope(assignment: current, targets: [])) {
                XCTAssertEqual($0 as? ClusterDependencyFactError, .unauthorizedSource)
            }
        }
    }

    func testReconnectStopReusesExactReceiptWhenTheHelperReplyWasLost() throws {
        try withFixture { fixture in
            let offline = try OfflineRestartFixture(fixture: fixture, loseStopReply: true)
            XCTAssertTrue(try fixture.wait { try await offline.reconcile() })
            let journal = ClusterWorkerAssignmentJournal(store: fixture.store)
            let prior = try XCTUnwrap(journal.current(project: offline.project))
            let map = try ClusterSupersededStopPlan.placementMap(prior.inputs, project: offline.project)
            let destination = UUID()
            let replicas = map.replicas.map { replica in
                guard replica.serviceName == "steady" else { return replica }
                return ClusterReplicaPlacement(serviceName: replica.serviceName, replicaIndex: replica.replicaIndex,
                                               nodeUUID: destination, epoch: replica.epoch + 1)
            }
            let inputs = try ClusterAssignmentRecoveryInputs(
                canonicalManifest: prior.inputs.canonicalManifest,
                canonicalPlacementMapJSON: String(decoding: try ControlPlaneCanonicalJSON.encode(
                    ClusterPlacementMap(projectUUID: offline.project, replicas: replicas)
                ), as: UTF8.self)
            )
            let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: offline.project, generation: 2,
                                                   fencingToken: UUID(), inputs: inputs)
            let operation = UUID()
            let worker = ClusterWorkerSupersededStop(store: fixture.store, environment: offline.environment)
            let runtime = try offline.environment.runtimeAdapterForProvider(.appleContainerization)
            let runningOwner = try XCTUnwrap(fixture.store.ownership.loadAll().first { $0.serviceName == "steady" })
            let before = try fixture.wait { try await runtime.inventory() }
            let running = try XCTUnwrap(before.containers.first { $0.name == runningOwner.resourceIdentifier })
            let plan = try fixture.wait {
                try await worker.preview(offer, operation: operation, predecessor: prior.binding,
                                         previousOperation: prior.clusterOperationUUID, timeoutSeconds: 30, authority: offline.authority)
            }
            XCTAssertEqual(plan.nodes.map(\.resourceUUID), [runningOwner.resourceUUID])
            XCTAssertEqual(try plan.nodes.first?.supersededStopWitness().runtimeInstanceID, running.runtimeID)
            XCTAssertEqual(try journal.current(project: offline.project), prior)

            XCTAssertThrowsError(try fixture.wait {
                try await worker.execute(offer, operation: operation, predecessor: prior.binding,
                                         previousOperation: prior.clusterOperationUUID, timeoutSeconds: 30,
                                         confirmation: String(repeating: "f", count: 64), authority: offline.authority, requireLiveSession: {})
            })
            XCTAssertTrue(try fixture.wait { await offline.helper.stops().isEmpty })
            XCTAssertEqual(try journal.current(project: offline.project), prior)

            enum AuthorizationError: Error { case withdrawn }
            let checks = Mutex(0)
            let groupsBefore = try fixture.store.operationGroups.loadAll()
            XCTAssertThrowsError(try fixture.wait {
                try await RuntimeActivationAuthority.$validator.withValue({
                    let count = checks.withLock {
                        $0 += 1
                        return $0
                    }
                    if count > 1 { throw AuthorizationError.withdrawn }
                }) {
                    try await worker.execute(offer, operation: operation, predecessor: prior.binding, previousOperation: prior.clusterOperationUUID,
                                             timeoutSeconds: 30, confirmation: plan.planSHA256, authority: offline.authority, requireLiveSession: {})
                }
            }) {
                XCTAssertEqual($0 as? AuthorizationError, .withdrawn)
            }
            XCTAssertEqual(checks.withLock { $0 }, 2)
            XCTAssertEqual(try journal.current(project: offline.project), prior)
            XCTAssertEqual(try fixture.store.operationGroups.loadAll(), groupsBefore)
            XCTAssertTrue(try fixture.wait { await offline.helper.stops().isEmpty })

            let result = try fixture.wait {
                try await worker.execute(offer, operation: operation, predecessor: prior.binding, previousOperation: prior.clusterOperationUUID,
                                         timeoutSeconds: 30, confirmation: plan.planSHA256, authority: offline.authority, requireLiveSession: {})
            }
            XCTAssertEqual(result.status, .succeeded)
            let current = try XCTUnwrap(journal.current(project: offline.project))
            let collector = ClusterAssignedReadinessCollection(store: fixture.store, runtime: offline.environment.runtimeAdapterForProvider)
            func target(_ owner: OwnershipRecord) throws -> ClusterDependencyTarget {
                let placement = try XCTUnwrap(owner.clusterPlacement)
                return try .init(projectUUID: offline.project, nodeUUID: placement.nodeUUID, placementID: placement.placementID,
                                 placementEpoch: placement.epoch, assignmentGeneration: current.binding.generation)
            }
            let retained = try target(offline.exactOwner)
            let observed = try fixture.wait {
                try await collector.collect([retained], binding: current.binding, operationUUID: operation, authority: offline.authority)
            }
            XCTAssertEqual(observed.first?.target, retained)
            XCTAssertEqual(observed.first?.state, .ready)
            XCTAssertEqual(observed.first?.resourceUUID?.canonical, offline.exactOwner.resourceUUID)
            let moved = try target(runningOwner)
            XCTAssertThrowsError(try fixture.wait {
                try await collector.collect([moved], binding: current.binding, operationUUID: operation, authority: offline.authority)
            }) {
                XCTAssertEqual($0 as? ClusterDependencyFactError, .unauthorizedSource)
            }
            try fixture.store.withValidatedConnection {
                try $0.run("UPDATE operation_groups SET checkpoint = 'intent-persisted' WHERE plan_hash = ?", bindings: [.text(plan.planSHA256)])
            }
            XCTAssertThrowsError(try journal.verifiedStopOwnershipSource(current, authority: offline.authority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertThrowsError(try fixture.wait {
                try await collector.collect([retained], binding: current.binding, operationUUID: operation, authority: offline.authority)
            }) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            try fixture.store.withValidatedConnection {
                try $0.run("UPDATE operation_groups SET checkpoint = 'verified' WHERE plan_hash = ?", bindings: [.text(plan.planSHA256)])
            }
            let reopened = ClusterWorkerSupersededStop(
                store: SQLiteStateStore(configuration: fixture.store.configuration), environment: offline.environment
            )
            let replay = try fixture.wait {
                try await reopened.execute(offer, operation: operation, predecessor: prior.binding, previousOperation: prior.clusterOperationUUID,
                                            timeoutSeconds: 30, confirmation: plan.planSHA256, authority: offline.authority, requireLiveSession: {})
            }
            XCTAssertEqual(replay.status, .alreadySucceeded)
            let completionEvents = try SQLiteStateStore(configuration: fixture.store.configuration).events.loadAll()
                .filter { $0.type == ClusterEventKind.assignmentCompleted.rawValue }
                .compactMap(ClusterEventPayload.decode)
                .filter { $0.clusterOperationUUID == operation }
            XCTAssertEqual(completionEvents.map(\.nodeUUID), [current.nodeUUID])
            XCTAssertEqual(try fixture.wait { await offline.helper.stops().map(\.payload.resourceUUID) }, [runningOwner.resourceUUID])
            let after = try fixture.wait { try await runtime.inventory() }
            let stopped = try XCTUnwrap(after.containers.first { $0.name == runningOwner.resourceIdentifier })
            XCTAssertEqual(stopped.runtimeID, running.runtimeID)
            XCTAssertEqual(stopped.lifecycle, .stopped)
            XCTAssertEqual(stopped.ownership?.fencingToken, offer.fencingToken.canonical)
            XCTAssertEqual(try fixture.store.ownership.loadAll().first { $0.id == runningOwner.id }?.fencingToken, offer.fencingToken.canonical)
            XCTAssertEqual(after.containers.filter { $0.name != runningOwner.resourceIdentifier },
                           before.containers.filter { $0.name != runningOwner.resourceIdentifier })

            let previousCapability = OfflineRestartHelper.capability(qualified: false)
            let changedCapability = RuntimeCapabilitySnapshot(
                descriptor: previousCapability.descriptor,
                host: .init(macOSVersion: previousCapability.host.macOSVersion, macOSBuild: "updated",
                            architecture: previousCapability.host.architecture),
                features: previousCapability.features
            )
            try fixture.wait { await offline.helper.setCapability(changedCapability) }
            let negotiated = try fixture.wait { try await runtime.capabilitySnapshot() }
            XCTAssertNotEqual(negotiated.canonicalSHA256, plan.capabilitySHA256)
            XCTAssertThrowsError(try fixture.wait {
                try await reopened.execute(offer, operation: operation, predecessor: prior.binding, previousOperation: prior.clusterOperationUUID,
                                            timeoutSeconds: 30, confirmation: plan.planSHA256, authority: offline.authority, requireLiveSession: {})
            })
            XCTAssertEqual(try fixture.wait { await offline.helper.stops().count }, 1)
            try fixture.wait { await offline.helper.setCapability(previousCapability) }
            _ = try fixture.wait { try await runtime.capabilitySnapshot() }

            try fixture.wait { await offline.helper.replaceNativeInstance(for: runningOwner.resourceUUID) }
            XCTAssertThrowsError(try fixture.wait {
                try await reopened.execute(offer, operation: operation, predecessor: prior.binding, previousOperation: prior.clusterOperationUUID,
                                            timeoutSeconds: 30, confirmation: plan.planSHA256, authority: offline.authority, requireLiveSession: {})
            })
            XCTAssertEqual(try fixture.wait { await offline.helper.stops().count }, 1)

            try fixture.wait { await offline.helper.restoreStoppedInstance(for: runningOwner.resourceUUID, fence: offer.fencingToken.canonical) }
            let secondOperation = UUID()
            let secondPlacement = ClusterPlacementMap(projectUUID: offline.project, replicas: replicas.map { replica in
                guard replica.serviceName == "api" else { return replica }
                return .init(serviceName: replica.serviceName, replicaIndex: replica.replicaIndex, nodeUUID: destination, epoch: replica.epoch + 1)
            })
            let secondInputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: inputs.canonicalManifest,
                canonicalPlacementMapJSON: String(decoding: try ControlPlaneCanonicalJSON.encode(secondPlacement), as: UTF8.self))
            let secondOffer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: offline.project, generation: 3,
                                                        fencingToken: UUID(), inputs: secondInputs)
            let secondPlan = try fixture.wait {
                try await reopened.preview(secondOffer, operation: secondOperation, predecessor: current.binding, previousOperation: operation,
                                           timeoutSeconds: 30, authority: offline.authority)
            }
            XCTAssertEqual(secondPlan.nodes.map(\.resourceUUID), [offline.exactOwner.resourceUUID])
            XCTAssertEqual(secondPlan.clusterScope?.supersededStop?.retainedOwnershipFence, prior.binding.fencingToken)
            let second = try fixture.wait {
                try await reopened.execute(secondOffer, operation: secondOperation, predecessor: current.binding, previousOperation: operation,
                                           timeoutSeconds: 30, confirmation: secondPlan.planSHA256, authority: offline.authority, requireLiveSession: {})
            }
            XCTAssertEqual(second.status, .succeeded)
            let secondReplay = try fixture.wait {
                try await reopened.execute(secondOffer, operation: secondOperation, predecessor: current.binding, previousOperation: operation,
                                           timeoutSeconds: 30, confirmation: secondPlan.planSHA256, authority: offline.authority, requireLiveSession: {})
            }
            XCTAssertEqual(secondReplay.status, .alreadySucceeded)
            XCTAssertEqual(try journal.current(project: offline.project)?.binding.generation, 3)
            XCTAssertEqual(try fixture.wait { await offline.helper.stops().map(\.payload.resourceUUID) },
                           [runningOwner.resourceUUID, offline.exactOwner.resourceUUID])
        }
    }

    func testOlderSupersededStopReceiptRechecksAnOmittedDepartingReplica() throws {
        try withFixture { fixture in
            let offline = try OfflineRestartFixture(fixture: fixture)
            let store = fixture.store
            let journal = ClusterWorkerAssignmentJournal(store: store)
            let source = try XCTUnwrap(journal.current(project: offline.project))
            let placement = try ClusterSupersededStopPlan.placementMap(source.inputs, project: offline.project)
            let destination = UUID()
            let replicas = placement.replicas.map { replica in
                guard ["api", "steady"].contains(replica.serviceName) else { return replica }
                return ClusterReplicaPlacement(serviceName: replica.serviceName, replicaIndex: replica.replicaIndex,
                                               nodeUUID: destination, epoch: replica.epoch + 1)
            }
            let inputs = try ClusterAssignmentRecoveryInputs(
                canonicalManifest: source.inputs.canonicalManifest,
                canonicalPlacementMapJSON: String(decoding: try ControlPlaneCanonicalJSON.encode(
                    ClusterPlacementMap(projectUUID: offline.project, replicas: replicas)
                ), as: UTF8.self)
            )
            let operation = UUID()
            let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: offline.project, generation: 2,
                                                   fencingToken: UUID(), inputs: inputs)
            let worker = ClusterWorkerSupersededStop(store: store, environment: offline.environment)
            let plan = try fixture.wait {
                try await worker.preview(offer, operation: operation, predecessor: source.binding, previousOperation: source.clusterOperationUUID,
                                         timeoutSeconds: 30, authority: offline.authority)
            }
            let omitted = offline.exactOwner.resourceUUID
            XCTAssertEqual(Set(plan.nodes.map(\.serviceName)), ["demo/api", "demo/steady"])
            let legacy = try LifecyclePlan(
                command: plan.command, projectID: plan.projectID, projectName: plan.projectName,
                projectResourceUUID: plan.projectResourceUUID, projectGeneration: plan.projectGeneration,
                providerID: plan.providerID, providerGeneration: plan.providerGeneration, manifestSHA256: plan.manifestSHA256,
                observationSHA256: plan.observationSHA256, capabilitySHA256: plan.capabilitySHA256,
                nodes: plan.nodes.filter { $0.resourceUUID != omitted }, clusterScope: plan.clusterScope
            )
            let binding = try offer.confirmed(nodePlanSHA256: legacy.planSHA256)
            _ = try journal.acceptSupersededStop(
                binding, replacing: source.binding, previousOperation: source.clusterOperationUUID, inputs: inputs,
                operationUUID: operation, authority: offline.authority, intent: LifecycleSagaExecutor.acceptedWorkerIntent(legacy),
                requireLiveSession: {}
            )
            func execute(_ worker: ClusterWorkerSupersededStop) throws -> LifecycleSagaExecutionResult {
                try fixture.wait {
                    try await worker.execute(offer, operation: operation, predecessor: source.binding,
                                             previousOperation: source.clusterOperationUUID, timeoutSeconds: 30,
                                             confirmation: legacy.planSHA256, authority: offline.authority, requireLiveSession: {})
                }
            }

            let confirmed = try execute(worker)
            XCTAssertEqual(confirmed.status, .succeeded)
            let stoppedResources = try fixture.wait { await offline.helper.stops().map(\.payload.resourceUUID) }
            XCTAssertEqual(stoppedResources, legacy.nodes.map(\.resourceUUID))
            try fixture.wait { await offline.helper.replaceNativeInstance(for: omitted) }
            let reopened = ClusterWorkerSupersededStop(store: SQLiteStateStore(configuration: store.configuration), environment: offline.environment)
            XCTAssertThrowsError(try execute(reopened)) { XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment) }
            XCTAssertEqual(try fixture.wait { await offline.helper.stops().map(\.payload.resourceUUID) }, stoppedResources)

            try fixture.wait { await offline.helper.restoreStoppedInstance(for: omitted, fence: source.binding.fencingToken.canonical) }
            let replayed = try execute(reopened)
            XCTAssertEqual(replayed.status, .alreadySucceeded)
            XCTAssertEqual(replayed.groupID, confirmed.groupID)
            XCTAssertEqual(try fixture.wait { await offline.helper.stops().map(\.payload.resourceUUID) }, stoppedResources)
        }
    }

    func testScaleDownRetiresOnlyTheConfirmedWorkerReplicaAndItsSecretAfterReopen() throws {
        try withFixture { fixture in
            let offline = try OfflineRestartFixture(fixture: fixture, foreignOwnershipMatches: true, scaleDownReplicas: true)
            XCTAssertTrue(try fixture.wait { try await offline.reconcile() })
            let store = fixture.store
            let journal = ClusterWorkerAssignmentJournal(store: store)
            let prior = try XCTUnwrap(journal.current(project: offline.project))
            let original = try ManifestValidator.validated(prior.inputs.canonicalManifest)
            let map = try ClusterSupersededStopPlan.placementMap(prior.inputs, project: offline.project)
            var desired = original
            let service = try XCTUnwrap(desired.services.firstIndex { $0.name == "steady" })
            desired.services[service].replicas = 1
            let reduced = try XCTUnwrap(map.scaleDown(from: original, to: desired, controlNodeUUID: prior.controlNodeUUID))
            let retiring = try XCTUnwrap(map.replicas.first { $0.serviceName == "steady" && $0.replicaIndex == 1 })
            let retained = try XCTUnwrap(reduced.replicas.first { $0.serviceName == "steady" })
            let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: offline.project, generation: 2, fencingToken: UUID(),
                inputs: .init(canonicalManifest: ManifestCanonicalEncoder.encode(desired),
                              canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(reduced), as: UTF8.self)))
            func binding(_ replica: ClusterReplicaPlacement) throws -> ClusterSecretBindingScope {
                try .init(assignmentUUID: prior.binding.assignmentUUID, projectUUID: offline.project, nodeUUID: prior.nodeUUID,
                          workloadUUID: XCTUnwrap(UUID(uuidString: replica.placementID(projectUUID: offline.project))), generation: 1,
                          serviceName: replica.serviceName, name: "TOKEN")
            }
            let retiredSecret = try binding(retiring)
            let retainedSecret = try binding(retained)
            let secrets = ClusterSecretBindingRepository(store: store)
            for scope in [retiredSecret, retainedSecret] {
                XCTAssertEqual(try secrets.reserve(scope, for: prior, authority: offline.authority, requireLiveSession: {}), .reserved)
                try secrets.markInstalled(scope, for: prior, authority: offline.authority, requireLiveSession: {})
            }
            let removed = Mutex<[UUID]>([])
            var configured = offline.environment
            let storageRoot = URL(fileURLWithPath: store.path).deletingLastPathComponent().appendingPathComponent("storage")
            let secretStore = UnavailableKeychainSecretStore()
            let storage = try LocalStorageProvider(rootURL: storageRoot,
                backupKeyResolver: StorageBackupSecretStoreKeyResolver(store: secretStore), backupRemoteSecretStore: secretStore)
            configured.storageProvider = { storage }
            configured.storageProviderRootURL = { storageRoot }
            configured.clusterWorkerSecretStorage = .init(read: { _, _ in throw ClusterSecretBindingError.missing },
                create: { _, _, _ in throw ClusterSecretBindingError.invalidScope }, delete: { _, item in removed.withLock { $0.append(item) } })
            let environment = configured
            let worker = ClusterWorkerSupersededStop(store: store, environment: environment)
            let operation = UUID()
            let plan = try fixture.wait {
                try await worker.preview(offer, operation: operation, predecessor: prior.binding, previousOperation: prior.clusterOperationUUID,
                                         timeoutSeconds: 30, authority: offline.authority, retiresLocalPlacements: true)
            }
            XCTAssertEqual(plan.nodes.filter { $0.action == .stop }.map(\.resourceUUID), [retiredSecret.workloadUUID.canonical])
            let runtime = try environment.runtimeAdapterForProvider(.appleContainerization)
            let before = try fixture.wait { try await runtime.inventory() }
            for expected: LifecycleSagaExecutionStatus in [.interrupted, .succeeded, .alreadySucceeded] {
                let reopened = ClusterWorkerSupersededStop(store: SQLiteStateStore(configuration: store.configuration), environment: environment)
                let result = try fixture.wait {
                    try await reopened.execute(offer, operation: operation, predecessor: prior.binding, previousOperation: prior.clusterOperationUUID,
                                               timeoutSeconds: 30, confirmation: plan.planSHA256, authority: offline.authority,
                                               retiresLocalPlacements: true, requireLiveSession: {})
                }
                XCTAssertEqual(result.status, expected)
            }
            let after = try fixture.wait { try await runtime.inventory() }
            XCTAssertEqual(after.containers, before.containers.filter { $0.ownership?.resourceUUID != retiredSecret.workloadUUID.canonical })
            XCTAssertEqual(try fixture.wait { await offline.helper.deleted() }, [retiredSecret.workloadUUID.canonical])
            XCTAssertEqual(removed.withLock { $0 }, [retiredSecret.bindingUUID])
            let current = try XCTUnwrap(journal.current(project: offline.project))
            XCTAssertEqual(current.binding.generation, 2)
            XCTAssertEqual(try journal.verifiedStopOwnershipSource(current, authority: offline.authority), prior)

            let graph = try ClusterReplicaActionGraph(manifest: desired, placements: reduced, controlNodeUUID: prior.controlNodeUUID)
            let schedule = try graph.downReplicaSchedule()
            let scheduleHash = try schedule.sha256()
            let downOperation = UUID()
            let downOffer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: offline.project,
                generation: 3, fencingToken: UUID(), inputs: current.inputs)
            let generations = [current.nodeUUID: downOffer.generation]
            let planner = ClusterWorkerLifecyclePlanning(environment: environment)
            let manifestPath = fixture.manifestPath
            let previewOptions = LifecycleCLIOptions(command: .down, manifestPath: manifestPath, stateDatabasePath: store.path,
                dryRun: true, cluster: true, runtimeProvider: .containerization, timeoutSeconds: 30, parallelism: 4)
            let downPlan = try planner.previewDown(options: previewOptions, offer: downOffer, operationUUID: downOperation,
                assignmentGenerations: generations, predecessor: current.binding, previousOperation: operation,
                scheduleSHA256: scheduleHash, authority: offline.authority)
            let confirmedDown = LifecycleCLIOptions(command: .down, manifestPath: manifestPath, stateDatabasePath: store.path,
                confirmationPlanSHA256: downPlan.planSHA256, dryRun: false, cluster: true, runtimeProvider: .containerization,
                timeoutSeconds: 30, parallelism: 4)
            let result = try fixture.wait {
                await offline.helper.allowOrdinaryDown()
                var result: LifecycleSagaExecutionResult?
                for wave in schedule.waves.indices {
                    result = try await planner.executeDownOffer(options: confirmedDown, offer: downOffer, operationUUID: downOperation,
                        assignmentGenerations: generations, previousOperation: operation, scheduleSHA256: scheduleHash,
                        wave: .init(predecessor: current.binding, index: wave), authority: offline.authority, requireLiveSession: {})
                }
                return try XCTUnwrap(result)
            }
            let stops = try fixture.wait { await offline.helper.stops() }
            let steps = try store.operationGroupSteps.load(groupID: result.groupID)
            let stopped = try fixture.wait { try await runtime.inventory() }
            XCTAssertEqual(result.status, .succeeded,
                "\(result.checkpoint) \(result.recoveryHintRedacted) Native stops: \(stops.map(\.payload.resourceIdentifier))"
                + " State: \(stopped.containers.map { ($0.name, $0.lifecycle) }) Steps: \(steps.map { ($0.stepKey, $0.status, $0.lastErrorRedacted) })")
            XCTAssertEqual(removed.withLock { $0 }, [retiredSecret.bindingUUID, retainedSecret.bindingUUID])
            XCTAssertEqual(Set(stopped.containers.map(\.lifecycle)), [.stopped])
        }
    }

    func testLostOfflineRestartReplyCannotVerifyAnUnrelatedRunningInstance() throws {
        try withFixture { fixture in
            let offline = try OfflineRestartFixture(fixture: fixture, startReply: .lostWithDifferentInstance)
            XCTAssertThrowsError(try fixture.wait { try await offline.reconcile() })
            XCTAssertFalse(try fixture.wait { try await offline.reconcile() })
            XCTAssertEqual(try fixture.wait { await offline.helper.starts().count }, 1)
        }
    }
}

final class RecoveryAuditRecorder: ControlSecurityAuditRecording {
    enum Refusal: Error { case unavailable }

    let trail: TamperEvidentAuditTrail
    private let unavailable = Mutex(true)

    init(trail: TamperEvidentAuditTrail) { self.trail = trail }

    func record(_ event: ControlSecurityAuditEvent) throws -> AuditRecord {
        let refused = unavailable.withLock { unavailable in
            let refused = unavailable
            unavailable = false
            return refused
        }
        if refused { throw Refusal.unavailable }
        return try trail.record(event)
    }
}

private struct OfflineRestartFixture: Sendable {
    let project: UUID
    let credential: ClusterWorkerMembershipRepository.Credential
    let authority: ClusterWorkerAssignmentAuthority
    let runner: ClusterWorkerExitedRestart
    let helper: OfflineRestartHelper
    let exactOwner: OwnershipRecord
    let exactExit: RuntimeExitedInstance
    let environment: CLIEnvironment

    init(
        fixture: LifecycleLiveDriverFixture, manifest: String? = nil, startReply: OfflineRestartHelper.StartReply = .received,
        withRemoteDependency: Bool = false, steadyExited: Bool = false, loseStopReply: Bool = false, foreignOwnershipMatches: Bool = false,
        steadyServicePort: Bool = false, scaleDownReplicas: Bool = false, afterStart: @escaping @Sendable () -> Void = {}
    ) throws {
        let store = fixture.store
        let node = UUID()
        let control = UUID()
        let cluster = UUID()
        let credentialOwner = UUID()
        let project = UUID()
        let fence = UUID()
        let expiry = Date().addingTimeInterval(600)
        let authorityDER = Data([1, 2, 3])
        let fingerprint = Self.digest(authorityDER)
        try store.withValidatedConnection { connection in
            try connection.run(
                "INSERT INTO cluster_worker_credential_owners VALUES (?, ?, ?, 1)",
                bindings: [.text(credentialOwner.canonical), .text(cluster.canonical), .text(node.canonical)]
            )
            try connection.run(
                """
                INSERT INTO cluster_membership (singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                    certificate_generation, membership_epoch, credential_owner_uuid, server_certificate_sha256,
                    client_certificate_sha256, leaf_expires_at_ms, ca_der_base64)
                VALUES (1, ?, ?, ?, ?, 1, 1, ?, ?, ?, ?, ?)
                """,
                bindings: [
                    .text(cluster.canonical), .text(node.canonical), .text(control.canonical), .text(fingerprint),
                    .text(credentialOwner.canonical), .text(String(repeating: "a", count: 64)),
                    .text(String(repeating: "b", count: 64)), .int64(Int64(expiry.timeIntervalSince1970 * 1_000)),
                    .text(authorityDER.base64EncodedString())
                ]
            )
        }
        let credential = try ClusterWorkerMembershipRepository(store: store).workerCredential()
        let authority = try ClusterWorkerAssignmentAuthority(
            clusterUUID: cluster, nodeUUID: node, controlNodeUUID: control, caSHA256: fingerprint,
            certificateGeneration: 1, membershipEpoch: 1, controlRelease: HostwrightIdentity.version, expiresAt: expiry
        )
        var source = manifest ?? Self.manifest
        if scaleDownReplicas {
            source += "\n    replicas: 2\n    secretEnv: {TOKEN: 'keychain://fixture/scale-down'}\n"
        }
        if steadyServicePort {
            source += """

                ports: ["8080:80"]
              client:
                image: local/client:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """
        }
        if withRemoteDependency { source += "\n" + Self.remoteReadinessServices }
        let manifest = try ManifestValidator.validated(source)
        let canonical = try ManifestCanonicalEncoder.encode(manifest)
        let remote = UUID()
        let placementMap = ClusterPlacementMap(projectUUID: project, replicas: manifest.services.flatMap { service in
            let owner: UUID = switch service.name {
            case "remote": remote
            case "client": control
            default: node
            }
            return (0..<service.replicas).map { ClusterReplicaPlacement(serviceName: service.name, replicaIndex: $0, nodeUUID: owner, epoch: 1) }
        })
        let localReplicas = placementMap.replicas.filter { $0.nodeUUID == node }
        var generations = withRemoteDependency ? [node: Int64(1), remote: 1] : [node: Int64(1)]
        if steadyServicePort { generations[control] = 1 }
        let operation = UUID()
        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: canonical, canonicalPlacementMapJSON: String(decoding: try ControlPlaneCanonicalJSON.encode(placementMap), as: UTF8.self)
        )
        let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: fence, inputs: inputs)
        let input = ClusterAssignmentPlanningInput(offer: offer, operationUUID: operation, authority: authority)
        let scope = try ClusterWorkerPlacementPlanner.placement(
            for: input, assignmentGenerations: generations, mode: .up,
            namedVolumeSources: { _, _ in ["data": "/private/tmp/hostwright-offline-restart-volume"] }
        ).scope
        let capability = OfflineRestartHelper.capability(qualified: scaleDownReplicas)
        let nodes = try localReplicas.map { replica in
            let placementID = replica.placementID(projectUUID: project)
            let placement = try ClusterOwnershipPlacement(
                nodeUUID: node, placementID: XCTUnwrap(UUID(uuidString: placementID)), epoch: replica.epoch
            )
            let identity = RuntimeServiceIdentity(projectName: "demo", serviceName: replica.serviceName,
                instanceName: replica.replicaIndex == 0 ? nil : "replica-\(replica.replicaIndex)")
            let key = "start-\(replica.serviceName)" + (identity.instanceName.map { "-\($0)" } ?? "")
            return try LifecyclePlanNode(
                key: key, action: .start, serviceName: identity.displayName,
                resourceIdentifier: RuntimeManagedResourceIdentity.resourceIdentifier(for: identity),
                resourceUUID: placementID, resourceGeneration: 1, fencingToken: fence.canonical, clusterPlacement: placement
            )
        }
        let plan = try LifecyclePlan(
            command: .up, projectID: "project-demo", projectName: "demo", projectResourceUUID: project.canonical,
            projectGeneration: 1, providerID: .appleContainerization, providerGeneration: 1,
            manifestSHA256: Self.digest(Data(canonical.utf8)), observationSHA256: String(repeating: "c", count: 64),
            capabilitySHA256: capability.canonicalSHA256, nodes: nodes,
            clusterScope: scope
        )
        let binding = try offer.confirmed(nodePlanSHA256: plan.planSHA256)
        let intent = try LifecycleSagaExecutor.acceptedWorkerIntent(plan)
        _ = try ClusterWorkerAssignmentJournal(store: store).accept(
            binding, inputs: inputs, operationUUID: operation, authority: authority, intent: intent
        )
        let timestamp = ISO8601DateFormatter().string(from: Date())
        try store.desiredStates.saveManifestSnapshot(
            projectID: plan.projectID, manifestPath: fixture.manifestPath, manifestHash: plan.manifestSHA256,
            desiredGeneration: plan.projectGeneration, manifest: manifest, timestamp: timestamp,
            mutationProvider: plan.providerID.rawValue, projectResourceUUID: plan.projectResourceUUID
        )
        _ = try store.operationGroups.resumeInterrupted(
            groupID: intent.id, expectedFencingToken: intent.fencingToken, lockOwner: "offline-restart-fixture",
            lockExpiresAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(60)), updatedAt: timestamp
        )
        for node in nodes {
            try store.operationGroupSteps.append(
                .init(id: UUID().canonical, groupID: intent.id, stepKey: node.key, direction: .forward,
                      plannedActionType: node.action.rawValue, serviceName: node.serviceName, resourceIdentifier: node.resourceIdentifier,
                      stepIdempotencyKey: "\(node.idempotencyKey):forward:1", status: .succeeded, startedAt: timestamp,
                      updatedAt: timestamp, finishedAt: timestamp, lastErrorRedacted: nil, manualRecoveryHintRedacted: "",
                      metadataJSONRedacted: #"{"attempt":1,"planNodeIdempotencyKey":"\#(node.idempotencyKey)"}"#),
                expectedFencingToken: intent.fencingToken
            )
        }
        try store.operationGroups.finish(groupID: intent.id, status: .succeeded, checkpoint: "verified",
                                         manualRecoveryHintRedacted: "", updatedAt: timestamp, metadataJSONRedacted: "{}")
        let replicas = try zip(nodes, localReplicas).map { node, placement in
            let service = placement.serviceName
            let owner = OwnershipRecord(
                id: UUID().canonical, resourceIdentifier: try XCTUnwrap(node.resourceIdentifier), resourceType: "container",
                projectID: plan.projectID, serviceName: service, runtimeAdapter: plan.providerID.rawValue,
                createdAt: timestamp, observedAt: timestamp, cleanupEligible: true, metadataJSONRedacted: "{}",
                identityVersion: RuntimeManagedResourceIdentity.currentVersion, resourceUUID: node.resourceUUID,
                resourceGeneration: node.resourceGeneration, projectResourceUUID: plan.projectResourceUUID,
                projectGeneration: plan.projectGeneration, providerGeneration: plan.providerGeneration,
                fencingToken: node.fencingToken, clusterPlacement: node.clusterPlacement
            )
            try store.ownership.upsert(owner)
            return OfflineRestartHelper.Replica(
                owner: owner, foreignFence: service == "foreign" && !foreignOwnershipMatches ? UUID().canonical : nil,
                instanceID: UUID().canonical, startOperationID: UUID().canonical,
                exitCode: (service == "steady" && !steadyExited) || (scaleDownReplicas && service != "api") ? nil : 17,
                replicaIndex: placement.replicaIndex
            )
        }
        let api = try XCTUnwrap(replicas.first { $0.owner.serviceName == "api" })
        let helper = OfflineRestartHelper(replicas: replicas, startReply: startReply, loseStopReply: loseStopReply,
                                          snapshot: capability, afterStart: afterStart)
        let inertRoot = URL(fileURLWithPath: "/private/tmp/hw-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let client = ContainerizationHelperClient(
            configuration: try ContainerizationHelperClientConfiguration(
                executableURL: inertRoot.appendingPathComponent("helper"),
                configurationURL: inertRoot.appendingPathComponent("config.json"),
                runtimeDirectoryURL: inertRoot, requestTimeoutMilliseconds: 2_000
            ),
            launcher: ContainerizationHelperProcessLauncher { _ in throw ContainerizationHelperClientError.helperLaunchFailed },
            transport: ContainerizationHelperClientTransport { frame, _, _, _ in try await helper.exchange(frame) }
        )
        let runtime = AppleContainerizationRuntimeAdapter(client: client)
        var environment = try fixture.localSchedulerEnvironment(nodeID: node)
        environment.runtimeProviderProbes = { [.available(capability)] }
        environment.runtimeAdapterForProvider = { provider in
            guard provider == .appleContainerization else { throw RuntimeProviderSelectionError.providerUnavailable(provider) }
            return runtime
        }
        self.project = project
        self.credential = credential
        self.authority = authority
        self.helper = helper
        self.environment = environment
        runner = ClusterWorkerExitedRestart(store: SQLiteStateStore(configuration: store.configuration), environment: environment)
        exactOwner = api.owner
        exactExit = try XCTUnwrap(api.exit)
    }

    func reconcile() async throws -> Bool {
        try await runner.reconcile(project: project, credential: credential, requireOrdinaryMode: {})
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static let remoteReadinessServices = """
      gated:
        image: local/demo:latest
        restart: {policy: on-failure}
        resources:
          requests: {cpus: 1, memory: 512MiB}
          limits: {cpus: 1, memory: 512MiB}
        dependsOn:
          remote: ready
      remote:
        image: local/demo:latest
        resources:
          requests: {cpus: 1, memory: 512MiB}
          limits: {cpus: 1, memory: 512MiB}
    """

    private static let manifest = """
    version: 3
    project: demo
    volumes:
      data:
        capacity: 256MiB
    services:
      api:
        image: local/demo:latest
        restart: {policy: on-failure}
        resources:
          requests: {cpus: 1, memory: 512MiB}
          limits: {cpus: 1, memory: 512MiB}
      foreign:
        image: local/demo:latest
        restart: {policy: on-failure}
        resources:
          requests: {cpus: 1, memory: 512MiB}
          limits: {cpus: 1, memory: 512MiB}
      stateful:
        image: local/demo:latest
        restart: {policy: on-failure}
        resources:
          requests: {cpus: 1, memory: 512MiB}
          limits: {cpus: 1, memory: 512MiB}
        volumes:
          - type: volume
            source: data
            target: /data
      steady:
        image: local/demo:latest
        restart: {policy: on-failure}
        resources:
          requests: {cpus: 1, memory: 512MiB}
          limits: {cpus: 1, memory: 512MiB}
    """
}

private actor OfflineRestartHelper {
    enum StartReply { case received, lostBeforeEffect, lostBeforeFirstEffect, lostAfterEffect, lostWithDifferentInstance }

    struct Replica: Sendable {
        let owner: OwnershipRecord
        let foreignFence: String?
        let instanceID: String
        let startOperationID: String
        let exitCode: Int32?
        let replicaIndex: Int

        var exit: RuntimeExitedInstance? {
            guard let exitCode else { return nil }
            return .init(runtimeInstanceID: instanceID, initExit: .init(operationID: startOperationID, exitCode: exitCode))
        }
    }

    private struct Route: Decodable { let operation: ContainerizationHelperOperation }
    private let replicas: [Replica]
    private let startReply: StartReply
    private let loseStopReply: Bool
    private let afterStart: @Sendable () -> Void
    private var requestedStops: [ContainerizationHelperRequest<ContainerizationHelperMutationPayload>] = []
    private var stoppedFences: [String: String] = [:]
    private var requestedStarts: [ContainerizationHelperRequest<ContainerizationHelperMutationPayload>] = []
    private var replacementInstances: [String: String] = [:]
    private let initialCapability: RuntimeCapabilitySnapshot
    private var currentCapability: RuntimeCapabilitySnapshot
    private var regularInventoryRequests = 0
    private var failingInventoryRequest: Int?
    private var removedResources: [String] = []
    private var ordinaryDownAllowed = false

    init(replicas: [Replica], startReply: StartReply, loseStopReply: Bool, snapshot: RuntimeCapabilitySnapshot,
         afterStart: @escaping @Sendable () -> Void) {
        self.replicas = replicas
        self.startReply = startReply
        self.loseStopReply = loseStopReply
        self.afterStart = afterStart
        self.initialCapability = snapshot
        self.currentCapability = snapshot
    }

    func stops() -> [ContainerizationHelperRequest<ContainerizationHelperMutationPayload>] { requestedStops }

    func allowOrdinaryDown() { ordinaryDownAllowed = true }

    func replaceNativeInstance(for resource: String) {
        stoppedFences.removeValue(forKey: resource)
        replacementInstances[resource] = UUID().canonical
    }

    func restoreStoppedInstance(for resource: String, fence: String) {
        replacementInstances.removeValue(forKey: resource)
        stoppedFences[resource] = fence
    }

    func starts() -> [ContainerizationHelperRequest<ContainerizationHelperMutationPayload>] { requestedStarts }
    func deleted() -> [String] { removedResources }
    func regularObservations() -> Int { regularInventoryRequests }
    func setCapability(_ capability: RuntimeCapabilitySnapshot) { currentCapability = capability }
    func failInventoryRequest(_ number: Int) { failingInventoryRequest = number }

    func exchange(_ frame: Data) throws -> ContainerizationHelperTransportResponse {
        let bytes = try ContainerizationHelperFraming.decodeSingleFrame(frame)
        switch try JSONDecoder().decode(Route.self, from: bytes).operation {
        case .negotiate:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperEmptyPayload.self, from: bytes)
            return try response(request, result: currentCapability)
        case .observe:
            regularInventoryRequests += 1
            if regularInventoryRequests == failingInventoryRequest {
                throw ContainerizationHelperClientError.invalidResponse
            }
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperObservePayload.self, from: bytes)
            return try response(request, result: ContainerizationHelperObservation(inventory: inventory()))
        case .observePassive:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperEmptyPayload.self, from: bytes)
            return try response(request, result: ContainerizationHelperObservation(inventory: inventory()))
        case .start:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperMutationPayload.self, from: bytes)
            requestedStarts.append(request)
            guard let replica = replicas.first(where: { $0.owner.resourceUUID == request.payload.resourceUUID }),
                  replica.foreignFence == nil, replacementInstances[replica.owner.resourceUUID] == nil, let exit = replica.exit,
                  request.payload.expectedExitedInstance == exit,
                  request.payload.expectedOwnership?.fencingToken == replica.owner.fencingToken,
                  request.mutationContext?.fencingToken == replica.owner.fencingToken else {
                throw ContainerizationHelperClientError.invalidResponse
            }
            if startReply == .lostBeforeEffect || (startReply == .lostBeforeFirstEffect && requestedStarts.count == 1) {
                throw ContainerizationHelperClientError.connectionFailed
            }
            let operation = try XCTUnwrap(request.mutationContext?.operationID)
            let successor = try XCTUnwrap(exit.restartSuccessorID(resourceUUID: replica.owner.resourceUUID, operationID: operation))
            replacementInstances[replica.owner.resourceUUID] = startReply == .lostWithDifferentInstance ? UUID().canonical : successor
            afterStart()
            if startReply == .lostAfterEffect || startReply == .lostWithDifferentInstance {
                throw ContainerizationHelperClientError.truncatedResponse
            }
            return try response(request, result: ContainerizationHelperMutationResult(
                resourceIdentifier: replica.owner.resourceIdentifier, lifecycle: .running, verified: true
            ))
        case .stop:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperMutationPayload.self, from: bytes)
            requestedStops.append(request)
            guard let replica = replicas.first(where: { $0.owner.resourceUUID == request.payload.resourceUUID }),
                  let fence = request.mutationContext?.fencingToken, fence != replica.owner.fencingToken,
                  replica.exit == nil || replacementInstances[replica.owner.resourceUUID] != nil,
                  replica.foreignFence == nil, stoppedFences[replica.owner.resourceUUID] == nil,
                  request.payload.expectedOwnership?.fencingToken == replica.owner.fencingToken,
                  (ordinaryDownAllowed && request.payload.stopWitness == nil ||
                   request.payload.stopWitness == .init(runtimeInstanceID: replacementInstances[replica.owner.resourceUUID] ?? replica.instanceID,
                                                       sourceFencingToken: replica.owner.fencingToken))
            else {
                if ordinaryDownAllowed { XCTFail("The fixture refused a native Down stop for \(request.payload.resourceIdentifier).") }
                throw ContainerizationHelperClientError.invalidResponse
            }
            stoppedFences[replica.owner.resourceUUID] = fence
            if loseStopReply { throw ContainerizationHelperClientError.truncatedResponse }
            return try response(request, result: ContainerizationHelperMutationResult(
                resourceIdentifier: replica.owner.resourceIdentifier, lifecycle: .stopped, verified: true
            ))
        case .deleteExact:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperInstancePayload.self, from: bytes)
            let resource = request.payload.expectedOwnership.resourceUUID
            guard !removedResources.contains(resource),
                  let instance = try inventory().containers.first(where: { $0.ownership?.resourceUUID == resource }),
                  instance.name == request.payload.resourceIdentifier, instance.lifecycle == .stopped,
                  UUID(uuidString: instance.runtimeID) == request.payload.runtimeInstanceUUID,
                  instance.ownership == request.payload.expectedOwnership else { throw ContainerizationHelperClientError.invalidResponse }
            removedResources.append(resource)
            throw ContainerizationHelperClientError.truncatedResponse
        default:
            throw ContainerizationHelperClientError.invalidResponse
        }
    }

    private func inventory() throws -> RuntimeInventory {
        let containers = try replicas.filter { !removedResources.contains($0.owner.resourceUUID) }.map { replica in
            let owner = replica.owner
            let service = try XCTUnwrap(owner.serviceName)
            let replaced = replacementInstances[owner.resourceUUID]
            let exit = replaced == nil ? replica.exit : nil
            let stopped = stoppedFences[owner.resourceUUID]
            let context = RuntimeMutationContext(
                providerID: .appleContainerization, capabilitySHA256: initialCapability.canonicalSHA256,
                operationID: replica.startOperationID, resourceUUID: owner.resourceUUID,
                resourceGeneration: owner.resourceGeneration, projectResourceUUID: try XCTUnwrap(owner.projectResourceUUID),
                projectGeneration: owner.projectGeneration, providerGeneration: owner.providerGeneration,
                fencingToken: stopped ?? replica.foreignFence ?? owner.fencingToken
            )
            let labels = try RuntimeManagedResourceIdentity.labels(
                for: RuntimeServiceIdentity(projectName: "demo", serviceName: service,
                    instanceName: replica.replicaIndex == 0 ? nil : "replica-\(replica.replicaIndex)"),
                resourceIdentifier: owner.resourceIdentifier, context: context
            )
            return RuntimeInventoryContainer(
                runtimeID: replaced ?? replica.instanceID, name: owner.resourceIdentifier,
                imageReference: "local/demo:latest", lifecycle: stopped != nil ? .stopped : (exit == nil ? .running : .exited),
                health: .init(availability: .unsupported),
                labels: labels.map { RuntimeInventoryLabel(key: $0.key, value: $0.value) },
                ownership: try RuntimeManagedResourceIdentity.ownershipEvidence(from: labels, expectedProviderID: .appleContainerization),
                initExit: stopped == nil ? exit?.initExit : nil,
                initConfiguration: .init(executable: "/bin/false", arguments: [], environment: []),
                ports: [], mounts: [], networks: [], services: []
            )
        }
        return try RuntimeInventoryBuilder.build(
            machine: RuntimeInventoryMachine(
                state: .running, operatingSystem: "macOS", architecture: "arm64", runtimeVersion: "0.35.0",
                services: [.init(identifier: "hostwright-containerization-helper", state: .running, required: true)]
            ),
            containers: containers, images: [], networks: [], volumes: []
        )
    }

    private func response<Payload: Codable & Sendable, Result: Codable & Sendable>(
        _ request: ContainerizationHelperRequest<Payload>, result: Result
    ) throws -> ContainerizationHelperTransportResponse {
        let bytes = try ContainerizationHelperCanonicalJSON.encode(ContainerizationHelperResultEnvelope(
            requestID: request.requestID, operation: request.operation, result: result
        ))
        return ContainerizationHelperTransportResponse(frame: try ContainerizationHelperFraming.frame(bytes), peerProcessID: 7)
    }

    static func capability(qualified: Bool) -> RuntimeCapabilitySnapshot {
        let supported: Set<RuntimeProviderFeature> = [
            .observation, .lifecycle, .processControl, .images, .timeouts, .cancellation, .errors, .cleanup
        ]
        return RuntimeCapabilitySnapshot(
            descriptor: RuntimeProviderDescriptor(
                providerID: .appleContainerization,
                components: [
                    .init(identifier: .appleContainerizationHelper, version: "0.0.2", build: "test", fingerprint: String(repeating: "a", count: 64)),
                    .init(identifier: .containerizationHelperProtocolV1, version: "1", build: "test", fingerprint: String(repeating: "b", count: 64)),
                    .init(identifier: .appleContainerizationFramework, version: "0.35.0", build: "test", fingerprint: String(repeating: "c", count: 64))
                ],
                minimumMacOSVersion: .init(major: 26), supportedArchitectures: [.arm64]
            ),
            host: RuntimeProviderHostPlatform(macOSVersion: .init(major: 26), macOSBuild: "test", architecture: .arm64),
            features: RuntimeProviderFeature.knownValues.map {
                supported.contains($0)
                    ? RuntimeProviderFeatureStatus(feature: $0, state: qualified ? .available : .experimental,
                        reason: qualified ? .implemented : .qualificationIncomplete)
                    : RuntimeProviderFeatureStatus(feature: $0, state: .unavailable, reason: .notImplemented)
            }
        )
    }
}

private extension UUID {
    var canonical: String { uuidString.lowercased() }
}
