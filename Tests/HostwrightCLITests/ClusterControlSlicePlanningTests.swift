import Foundation
@testable import HostwrightCLI
import HostwrightControlPlane
import HostwrightManifest
import HostwrightObservability
import HostwrightReconciler
import HostwrightRuntime
@testable import HostwrightState
import XCTest

final class ClusterControlSlicePlanningTests: XCTestCase {
    func testConfirmedControlUpAndDownExecuteExactEffectsOnce() throws {
        try withFixture { fixture in
            let store = fixture.store
            let identity = try ClusterControlIdentityRepository(store: store).initialize(
                productVersion: "0.0.3", hasPersistedCredentials: { false }, recover: { _, _ in nil }
            ) { cluster, node in
                try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: Data([1, 2, 3]))
            }
            let authority = try XCTUnwrap(ClusterWorkerRemovalRepository(store: store).controlAuthority())
            let node = identity.controlNodeUUID
            let environment = try fixture.localSchedulerEnvironment(nodeID: node)
            let fresh = try XCTUnwrap(environment.lifecycleScheduler).refresh()
            let roster = ClusterNodeRepository(store: store)
            let controlIdentity = try XCTUnwrap(roster.localControlIdentity())
            try roster.recordLocalControlReport(.init(capacity: fresh.capacity, pressure: fresh.pressure),
                                                identity: controlIdentity, now: Date())
            let status = try XCTUnwrap(roster.load(nameOrUUID: node.uuidString))
            let pin = ClusterNodeRepository.PlacementPin(
                name: status.name, metadataDigest: try XCTUnwrap(status.placementMetadataDigest()), report: try XCTUnwrap(status.capacity)
            )
            let project = UUID()
            let operation = UUID()
            let bindSource = fixture.directory.appendingPathComponent("control-data", isDirectory: true)
            try FileManager.default.createDirectory(at: bindSource, withIntermediateDirectories: false)
            let placement = ClusterPlacementMap(projectUUID: project, replicas: [
                .init(serviceName: "api", replicaIndex: 0, nodeUUID: node, epoch: 1)
            ])
            let manifest = try ManifestCanonicalEncoder.encode(ManifestValidator.validated("""
                version: 3
                project: demo
                services:
                  api:
                    image: registry.example/api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                    volumes:
                      - {type: bind, source: ./control-data, target: /control, readOnly: true}
                """))
            let inputs = try ClusterAssignmentRecoveryInputs(
                canonicalManifest: manifest,
                canonicalPlacementMapJSON: String(decoding: try ControlPlaneCanonicalJSON.encode(placement), as: UTF8.self)
            )
            let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: inputs)
            let planner = ClusterWorkerLifecyclePlanning(environment: environment)
            let preview = fixture.options(command: .up, dryRun: true)
            let plan = try planner.previewControlUp(options: preview, offer: offer, operationUUID: operation,
                                                    assignmentGenerations: [node: 1], authority: authority)
            let binding = try offer.confirmed(nodePlanSHA256: plan.planSHA256)
            let confirmed = fixture.options(command: .up, dryRun: false, confirmation: plan.planSHA256)
            let journal = ClusterInitialUpJournal(store: store)
            func tracedNodes(_ kind: ClusterEventKind, operation: UUID, store: SQLiteStateStore) throws -> [UUID] {
                try store.events.loadAll().filter { $0.type == kind.rawValue }
                    .compactMap(ClusterEventPayload.decode).filter { $0.clusterOperationUUID == operation }.map(\.nodeUUID)
            }
            _ = try journal.begin(operation: operation, project: project, planSHA256: plan.planSHA256, inputs: inputs,
                options: .init(authority: authority, subject: "owner", timeoutSeconds: confirmed.timeoutSeconds,
                               parallelism: confirmed.parallelism, controlManifestPath: confirmed.manifestPath),
                assignments: [node: binding], placementPins: [node: pin], authority: authority)
            let otherPath = LifecycleCLIOptions(
                command: .up, manifestPath: fixture.directory.appendingPathComponent("other.yaml").path,
                stateDatabasePath: fixture.databasePath, confirmationPlanSHA256: plan.planSHA256, dryRun: false, runtimeProvider: .appleCLI,
                timeoutSeconds: confirmed.timeoutSeconds, parallelism: confirmed.parallelism
            )
            func execute(_ options: LifecycleCLIOptions) throws -> LifecycleSagaExecutionResult {
                try hostwrightWaitForAsync {
                    try await planner.executeControlUp(options: options, binding: binding, operationUUID: operation,
                                                       assignmentGenerations: [node: 1], authority: authority, authorize: {})
                }
            }
            XCTAssertThrowsError(try execute(otherPath)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
            XCTAssertEqual(try tracedNodes(.assignmentPlanned, operation: operation, store: store), [node])
            XCTAssertTrue(try tracedNodes(.assignmentAccepted, operation: operation, store: store).isEmpty)
            XCTAssertEqual(try execute(confirmed).status, .succeeded)
            let afterUp = try fixture.adapterSnapshot()
            let applied = afterUp.mutations
            XCTAssertEqual(applied, [.create, .start])
            let mounts = afterUp.observationDesiredStates.flatMap(\.services)
                .filter { $0.logicalServiceName == "api" }.flatMap(\.mounts)
            XCTAssertTrue(mounts.contains {
                $0.kind == .bind && $0.source == bindSource.path && $0.target == "/control" && $0.access == .readOnly
            })
            XCTAssertEqual(try execute(confirmed).status, .alreadySucceeded)
            XCTAssertEqual(try tracedNodes(.assignmentAccepted, operation: operation, store: store), [node])
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, applied)
            let downOffer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 2,
                                                       fencingToken: UUID(), inputs: inputs)
            let downOperation = UUID()
            let schedule = try ClusterReplicaActionGraph(manifest: ManifestValidator.validated(manifest), placements: placement,
                                                         controlNodeUUID: node).downReplicaSchedule()
            let placementTarget = try XCTUnwrap(schedule.waves.first?.first)
            let upTarget = try ClusterDependencyTarget(projectUUID: project, nodeUUID: node, placementID: placementTarget.placementID,
                placementEpoch: placementTarget.epoch, assignmentGeneration: binding.generation)
            let wrongEpoch = try ClusterDependencyTarget(projectUUID: project, nodeUUID: node, placementID: placementTarget.placementID,
                placementEpoch: placementTarget.epoch + 1, assignmentGeneration: binding.generation)
            let controlReadiness = ClusterAssignedReadinessCollection(store: store, runtime: environment.runtimeAdapterForProvider)
            func collectUp(_ target: ClusterDependencyTarget) throws -> ClusterDependencyFact? {
                try hostwrightWaitForAsync {
                    try await controlReadiness.collectControlUp([target], binding: binding, operation: operation,
                        authority: authority, authorize: {}).first
                }
            }
            try hostwrightWaitForAsync { await fixture.adapter.useAuthoritativeInventory() }
            XCTAssertThrowsError(try collectUp(wrongEpoch)) {
                XCTAssertEqual($0 as? ClusterDependencyFactError, .unauthorizedSource)
            }
            let ready = try XCTUnwrap(collectUp(upTarget))
            XCTAssertEqual(ready.state, .ready)
            XCTAssertEqual(ready.clusterOperationUUID, operation)
            XCTAssertNotNil(ready.resourceUUID)
            XCTAssertEqual(try collectUp(upTarget)?.sequence, ready.sequence + 1)
            try hostwrightWaitForAsync { await fixture.adapter.useAuthoritativeInventory(false) }
            let scheduleHash = try schedule.sha256()
            let down = fixture.options(command: .down, dryRun: true)
            func previewDown(_ hash: String) throws -> LifecyclePlan {
                try planner.previewControlDown(options: down, offer: downOffer, operationUUID: downOperation,
                    assignmentGenerations: [node: 2], predecessor: binding, previousOperation: operation,
                    scheduleSHA256: hash, authority: authority)
            }
            XCTAssertThrowsError(try previewDown(scheduleHash)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            try journal.record(operation: operation, project: project, node: node, outcome: .init(status: .executed), authority: authority)
            XCTAssertEqual(try journal.load(project: project)?.outcomes[node]?.status, .executed)
            XCTAssertThrowsError(try previewDown(String(repeating: "0", count: 64))) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidBinding)
            }
            let downPlan = try previewDown(scheduleHash)
            XCTAssertEqual(downPlan.clusterScope?.down?.previousAssignmentUUID, binding.assignmentUUID)
            XCTAssertEqual(downPlan.clusterScope?.down?.scheduleSHA256, scheduleHash)
            XCTAssertEqual(downPlan.clusterScope?.operationUUID, downOperation)
            XCTAssertEqual(downPlan.nodes.filter { $0.action == .stop }.count, 1)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, applied)
            let previous = try XCTUnwrap(journal.load(project: project))
            let downBinding = try downOffer.confirmed(nodePlanSHA256: downPlan.planSHA256)
            let intent = try LifecycleSagaExecutor.acceptedWorkerIntent(downPlan)
            func beginDown(_ intent: OperationGroupRecord?, leaves: [UUID: String] = [:]) throws -> ClusterInitialUpJournal.Teardown {
                try journal.beginTeardown(operation: downOperation, previous: previous, planSHA256: downPlan.planSHA256,
                    options: previous.options, assignments: [node: downBinding], leaves: leaves, schedule: schedule,
                    authority: authority, controlIntent: intent)
            }
            XCTAssertThrowsError(try beginDown(nil))
            XCTAssertThrowsError(try beginDown(LifecycleSagaExecutor.acceptedWorkerIntent(plan)))
            XCTAssertThrowsError(try beginDown(intent, leaves: [node: String(repeating: "a", count: 64)]))
            XCTAssertNil(try journal.loadTeardown(project: project, schedule: schedule, authority: authority))
            XCTAssertNil(try store.operationGroups.latest(groupIdempotencyKey: downPlan.planSHA256))
            XCTAssertTrue(try tracedNodes(.assignmentPlanned, operation: downOperation, store: store).isEmpty)
            XCTAssertTrue(try tracedNodes(.assignmentAccepted, operation: downOperation, store: store).isEmpty)
            let saved = try beginDown(intent)
            XCTAssertEqual(saved.nextWave, 0)
            XCTAssertThrowsError(try collectUp(upTarget)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            let reopenedStore = SQLiteStateStore(configuration: store.configuration)
            XCTAssertEqual(try ClusterInitialUpJournal(store: reopenedStore).loadTeardown(project: project, schedule: schedule,
                                                                                          authority: authority), saved)
            XCTAssertEqual(try reopenedStore.operationGroups.latest(groupIdempotencyKey: downPlan.planSHA256)?.id, intent.id)
            XCTAssertEqual(try beginDown(intent), saved)
            XCTAssertEqual(try tracedNodes(.assignmentPlanned, operation: downOperation, store: reopenedStore), [node])
            XCTAssertEqual(try tracedNodes(.assignmentAccepted, operation: downOperation, store: reopenedStore), [node])
            func requireDown(_ operation: UUID, path: String, wave: Int = 0) throws -> ClusterAcceptedAssignment {
                try ClusterInitialUpJournal(store: reopenedStore).requireControlTeardownAssignment(
                    binding: downBinding, operation: operation, predecessor: binding, previousOperation: previous.operationUUID,
                    wave: wave, schedule: schedule, manifestPath: path, authority: authority)
            }
            XCTAssertThrowsError(try requireDown(downOperation, path: otherPath.manifestPath)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertThrowsError(try requireDown(UUID(), path: down.manifestPath)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertThrowsError(try requireDown(downOperation, path: down.manifestPath, wave: 1)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidBinding)
            }
            XCTAssertEqual(try requireDown(downOperation, path: down.manifestPath).binding, downBinding)
            XCTAssertThrowsError(try execute(confirmed)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, applied)
            let confirmedDown = fixture.options(command: .down, dryRun: false, confirmation: downPlan.planSHA256)
            let downAuthority = ClusterControlDownWave(wave: .init(predecessor: binding, index: 0), schedule: schedule,
                previousOperation: previous.operationUUID, manifestPath: down.manifestPath, operatorGeneration: nil)
            let evidence = ClusterAssignedReadinessCollection(store: reopenedStore, runtime: environment.runtimeAdapterForProvider)
            func recordDown() throws -> ClusterInitialUpJournal.Teardown {
                try hostwrightWaitForAsync {
                    try await evidence.recordControlTeardownWave(binding: downBinding, operation: downOperation,
                        down: downAuthority, authority: authority, authorize: {})
                }
            }
            XCTAssertThrowsError(try recordDown()) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            func executeDown(wave: Int) throws -> LifecycleSagaExecutionResult {
                try hostwrightWaitForAsync {
                    try await planner.executeControlDown(options: confirmedDown, binding: downBinding, operationUUID: downOperation,
                        assignmentGenerations: [node: 2], down: .init(wave: .init(predecessor: binding, index: wave),
                            schedule: schedule, previousOperation: previous.operationUUID, manifestPath: down.manifestPath,
                            operatorGeneration: nil), authority: authority, authorize: {})
                }
            }
            XCTAssertThrowsError(try executeDown(wave: 1))
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, applied)
            XCTAssertEqual(try executeDown(wave: 0).status, .succeeded)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, applied + [.stop])
            XCTAssertEqual(try executeDown(wave: 0).status, .alreadySucceeded)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, applied + [.stop])
            XCTAssertThrowsError(try recordDown()) {
                XCTAssertEqual($0 as? RuntimeInventoryError, .invalidAuthority)
            }
            try hostwrightWaitForAsync { await fixture.adapter.useAuthoritativeInventory() }
            let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: node, placementID: placementTarget.placementID,
                placementEpoch: placementTarget.epoch, assignmentGeneration: downBinding.generation)
            func collectDown() throws -> ClusterDependencyFact? {
                try hostwrightWaitForAsync {
                    try await evidence.collectControlDown([target], binding: downBinding, operation: downOperation,
                        predecessor: binding, previousOperation: operation, schedule: schedule, authority: authority, authorize: {}).first
                }
            }
            XCTAssertThrowsError(try collectDown()) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            let complete = try recordDown()
            XCTAssertEqual(complete.nextWave, 1)
            XCTAssertEqual(complete.entry.outcomes[node]?.status, .executed)
            XCTAssertEqual(try journal.loadTeardown(project: project, schedule: schedule, authority: authority), complete)
            let stoppedStatus = try XCTUnwrap(journal.projectStatus(project: project, authority: authority))
            let stopped = try XCTUnwrap(collectDown())
            XCTAssertEqual(stopped.state, .stopped)
            XCTAssertEqual(stopped.clusterOperationUUID, downOperation)
            XCTAssertEqual(stopped.resourceUUID, ready.resourceUUID)
            XCTAssertGreaterThan(stopped.sequence, ready.sequence)
            let observation = try hostwrightWaitForAsync {
                try await evidence.observeControlReplicas([target], expected: stoppedStatus, authority: authority, authorize: {})
            }
            XCTAssertEqual(observation.map(\.target), [target])
            XCTAssertEqual(observation.first?.observation?.lifecycle, .stopped)
            XCTAssertThrowsError(try executeDown(wave: 0))
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, applied + [.stop])
        }
    }

    func testMixedPreviewCompilesOnlyTheControlSliceAndResolvesItsRelativeBind() throws {
        try withFixture { fixture in
            let identity = try ClusterControlIdentityRepository(store: fixture.store).initialize(
                productVersion: "0.0.3", hasPersistedCredentials: { false }, recover: { _, _ in nil }
            ) { cluster, node in
                try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: Data([1, 2, 3]))
            }
            let membership = ClusterWorkerRemovalRepository(store: fixture.store)
            let authority = try XCTUnwrap(membership.controlAuthority())
            let project = UUID()
            let remoteNode = UUID()
            let placement = ClusterPlacementMap(projectUUID: project, replicas: [
                .init(serviceName: "local", replicaIndex: 0, nodeUUID: identity.controlNodeUUID, epoch: 1),
                .init(serviceName: "remote", replicaIndex: 0, nodeUUID: remoteNode, epoch: 1),
            ])
            let manifest = try ManifestCanonicalEncoder.encode(ManifestValidator.validated("""
                version: 3
                project: demo
                services:
                  local:
                    image: registry.example/api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                    volumes:
                      - type: bind
                        source: ./data
                        target: /data
                  remote:
                    image: registry.example/api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                """))
            let input = try ClusterAssignmentRecoveryInputs(
                canonicalManifest: manifest, canonicalPlacementMapJSON: String(decoding: try ControlPlaneCanonicalJSON.encode(placement), as: UTF8.self)
            )
            let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: input)
            let operation = UUID()
            let directory = fixture.directory.appendingPathComponent("manifest-root", isDirectory: true)
            let data = directory.appendingPathComponent("data", isDirectory: true)
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            let options = LifecycleCLIOptions(
                command: .up, manifestPath: directory.appendingPathComponent("hostwright.yaml").path,
                stateDatabasePath: fixture.databasePath, dryRun: true, runtimeProvider: .appleCLI
            )
            let planner = ClusterWorkerLifecyclePlanning(environment: fixture.environment)
            let generations: [UUID: Int64] = [identity.controlNodeUUID: 1, remoteNode: 1]
            let plan = try planner.previewControlUp(
                options: options, offer: offer, operationUUID: operation, assignmentGenerations: generations, authority: authority
            )
            XCTAssertEqual(plan.clusterScope?.operationUUID, operation)
            XCTAssertEqual(plan.clusterScope?.nodeUUID, identity.controlNodeUUID)
            XCTAssertEqual(plan.clusterScope?.fencingToken, offer.fencingToken)
            let creates = plan.nodes.filter { $0.action == .create }
            XCTAssertEqual(creates.count, 1)
            let create = try XCTUnwrap(creates.first)
            let desired = try LifecycleRevisionCodec.decodeRedactedDesiredJSON(create.desiredSpecificationJSONRedacted)
            XCTAssertEqual(desired.logicalServiceName, "local")
            XCTAssertEqual(desired.mounts.first?.source, data.path)
            XCTAssertNil(try ClusterInitialUpJournal(store: fixture.store).load(project: project))
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
        }
    }
}
