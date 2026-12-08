import CryptoKit
import Foundation
import HostwrightControlPlane
@testable import HostwrightCLI
import HostwrightCore
import HostwrightManifest
import HostwrightObservability
import HostwrightReconciler
import HostwrightRuntime
import HostwrightSecrets
import Synchronization
@testable import HostwrightState
import HostwrightStorage
import XCTest

final class ClusterWorkerPlacementPlannerTests: XCTestCase {
    func testAcceptedFullManifestProducesOnlyAssignedReplicasAndExactRemoteGates() throws {
        try withWorker { fixture in
            let binding = try fixture.accept(generation: 1)
            let planned = try fixture.plan(binding)
            XCTAssertEqual(planned.binding, binding)
            XCTAssertEqual(planned.operationUUID, fixture.operation)
            XCTAssertEqual(planned.slice.mapping.desiredState.services.map(\.replicaIndex), [1])

            let create = try XCTUnwrap(planned.localPlan.nodes.first { $0.action == .create })
            XCTAssertEqual(planned.localPlan.nodes.filter { $0.action == .create }.count, 1)
            XCTAssertEqual(create.desiredService?.logicalServiceName, "web")
            let ownership = try XCTUnwrap(create.clusterPlacement)
            XCTAssertEqual(ownership.nodeUUID, fixture.worker)
            XCTAssertEqual(ownership.epoch, 3)
            XCTAssertEqual(planned.remoteGates.count, 1)
            let gate = try XCTUnwrap(planned.remoteGates.first)
            XCTAssertEqual(gate.waitingPlacementID, ownership.placementID)
            XCTAssertEqual(gate.required.projectUUID, fixture.project)
            XCTAssertEqual(gate.required.nodeUUID, fixture.control)
            XCTAssertEqual(gate.required.placementEpoch, 2)
            XCTAssertEqual(gate.required.assignmentGeneration, 7)
            XCTAssertEqual(gate.condition, .ready)
        }
    }

    func testLifecycleCompilerUsesThePlacementIDForTheFirstRevisionAndBindsRemoteGates() throws {
        try withWorker { fixture in
            let binding = try fixture.accept(generation: 1)
            let first = try fixture.compile(binding, remoteGeneration: 7)
            let scope = try XCTUnwrap(first.clusterScope)
            let create = try XCTUnwrap(first.nodes.first { $0.action == .create })
            let placement = try XCTUnwrap(create.clusterPlacement)
            XCTAssertEqual(scope.nodeUUID, fixture.worker)
            XCTAssertEqual(scope.fencingToken, binding.fencingToken)
            XCTAssertEqual(scope.placementMapSHA256, binding.placementMapSHA256)
            XCTAssertEqual(create.resourceUUID, placement.placementID.uuidString.lowercased())
            XCTAssertEqual(scope.remoteGates.first?.waitingPlacementID, placement.placementID)
            XCTAssertEqual(try fixture.compile(binding, remoteGeneration: 7).planSHA256, first.planSHA256)
            XCTAssertNotEqual(try fixture.compile(binding, remoteGeneration: 8).planSHA256, first.planSHA256)
            XCTAssertEqual(try JSONDecoder().decode(LifecyclePlan.self, from: Data(first.canonicalJSON().utf8)), first)
            XCTAssertFalse(try first.canonicalJSON().contains("\"down\""))
        }
    }

    func testDownPlanBindsThePreviousOperationAndRecomputedSchedule() throws {
        try withWorker { fixture in
            let previous = try fixture.accept(generation: 1)
            let operation = UUID()
            let down = try fixture.accept(generation: 2, operation: operation)
            let journal = ClusterWorkerAssignmentJournal(store: fixture.store)
            let current = try XCTUnwrap(journal.current(project: fixture.project))
            let input = ClusterAssignmentPlanningInput(accepted: current)
            let manifest = try ManifestValidator.validated(input.inputs.canonicalManifest)
            let map = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(input.inputs.canonicalPlacementMapJSON.utf8))
            let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: map, controlNodeUUID: fixture.control)
            let digest = try graph.downReplicaSchedule().sha256()
            let generations: [UUID: Int64] = [fixture.control: 8, fixture.worker: 2]
            func scope(previousOperation: UUID, digest: String, mode: MultiServiceReconciliationMode = .down) throws -> ClusterLifecyclePlanScope {
                try ClusterWorkerPlacementPlanner.placement(for: input, assignmentGenerations: generations, mode: mode,
                    down: .init(assignmentUUID: down.assignmentUUID, previousAssignmentUUID: previous.assignmentUUID, previousOperationUUID: previousOperation,
                                scheduleSHA256: digest)).scope
            }
            func plan(_ scope: ClusterLifecyclePlanScope, command: LifecycleCommand = .down) throws -> LifecyclePlan {
                try LifecyclePlan(command: command, projectID: "project-demo", projectName: "demo",
                                  projectResourceUUID: fixture.project.uuidString.lowercased(), projectGeneration: 2,
                                  providerID: .appleContainerCLI, providerGeneration: 1,
                                  manifestSHA256: down.manifestSHA256, observationSHA256: digest, capabilitySHA256: digest,
                                  parallelism: 1, nodes: [], clusterScope: scope)
            }
            let confirmedScope = try scope(previousOperation: fixture.operation, digest: digest)
            let confirmed = try plan(confirmedScope)
            XCTAssertEqual(confirmedScope.down?.previousAssignmentUUID, previous.assignmentUUID)
            XCTAssertEqual(try JSONDecoder().decode(LifecyclePlan.self, from: Data(confirmed.canonicalJSON().utf8)), confirmed)
            XCTAssertNotEqual(try plan(scope(previousOperation: UUID(), digest: digest)).planSHA256, confirmed.planSHA256)
            XCTAssertThrowsError(try scope(previousOperation: fixture.operation, digest: String(repeating: "c", count: 64))) {
                XCTAssertEqual($0 as? ClusterPlanCommitmentError, .confirmationMismatch)
            }
            XCTAssertThrowsError(try scope(previousOperation: fixture.operation, digest: digest, mode: .up))
            XCTAssertThrowsError(try plan(confirmedScope, command: .up))
            XCTAssertThrowsError(try plan(scope(previousOperation: operation, digest: digest)))
        }
    }

    func testResumedPlacementUsesStoredRevisionUUIDAndPlacementEpoch() throws {
        try withWorker { fixture in
            let binding = try fixture.accept(generation: 1)
            let first = try fixture.compile(binding, remoteGeneration: 7)
            let create = try XCTUnwrap(first.nodes.first { $0.action == .create })
            let placement = try XCTUnwrap(create.clusterPlacement)
            let resource = try fixture.storeStoppedRevision(placement: placement)
            let resumed = try fixture.compile(binding, remoteGeneration: 7, stoppedRevision: resource)
            let start = try XCTUnwrap(resumed.nodes.first { $0.action == .start })
            XCTAssertFalse(resumed.nodes.contains { $0.action == .create })
            XCTAssertEqual(start.clusterPlacement, placement)
            XCTAssertEqual(start.resourceUUID, resource.resourceUUID)
            XCTAssertNotEqual(start.resourceUUID, create.resourceUUID)
            XCTAssertEqual(start.resourceGeneration, 2)
        }
    }

    func testAssignedUpdateBindsCandidateAndRetiredRevisionsToTheSamePlacement() throws {
        try withWorker { fixture in
            let first = try fixture.accept(generation: 1)
            let previous = try fixture.plan(first).slice.mapping.desiredState
            let placement = try XCTUnwrap(fixture.plan(first).localPlan.nodes.first { $0.action == .create }?.clusterPlacement)
            let current = try fixture.storeStoppedRevision(placement: placement)
            let updateOperation = UUID()
            let updated = try fixture.accept(generation: 2, webTag: "next", operation: updateOperation)
            let plan = try fixture.compile(updated, remoteGeneration: 7, stoppedRevision: current, previous: previous,
                                           operation: updateOperation)
            let scope = try XCTUnwrap(plan.clusterScope)
            let candidate = try XCTUnwrap(plan.nodes.first { $0.action == .create })
            let retired = try XCTUnwrap(plan.nodes.first { $0.action == .retire })

            XCTAssertEqual(plan.command, .update)
            XCTAssertEqual(scope.assignmentGeneration, 2)
            XCTAssertEqual(scope.operationUUID, updateOperation)
            XCTAssertEqual(scope.remoteGates.first?.required.nodeUUID, fixture.control)
            XCTAssertEqual(scope.remoteGates.first?.waitingPlacementID, placement.placementID)
            XCTAssertTrue(plan.nodes.allSatisfy { $0.clusterPlacement == placement })
            XCTAssertEqual(retired.resourceUUID, current.resourceUUID)
            XCTAssertNotEqual(candidate.resourceUUID, current.resourceUUID)
            XCTAssertEqual(candidate.resourceGeneration, current.resourceGeneration + 1)
            XCTAssertFalse(plan.nodes.flatMap(\.preconditions).contains { $0.subject == "demo/db" })
        }
    }

    func testAssignedConfirmationRequiresBothTheAcceptedAndRecompiledPlanHash() throws {
        try withWorker { preview in
            let unsigned = try preview.accept(generation: 1)
            let hash = try preview.compile(unsigned, remoteGeneration: 7).planSHA256

            let confirmedStore = SQLiteStateStore(path: URL(fileURLWithPath: preview.store.path)
                .deletingLastPathComponent().appendingPathComponent("confirmed.sqlite").path)
            let worker = try Worker(store: confirmedStore, matching: preview)
            let accepted = try worker.accept(generation: 1, fence: unsigned.fencingToken, nodePlanSHA256: hash)

            XCTAssertEqual(try worker.compile(accepted, remoteGeneration: 7, confirmation: hash).planSHA256, hash)
            let wrong = String(repeating: "e", count: 64)
            XCTAssertThrowsError(try worker.compile(accepted, remoteGeneration: 7, confirmation: wrong)) {
                XCTAssertEqual($0 as? LifecycleCommandRunnerError, .confirmationMismatch(expected: hash, provided: wrong))
            }
            let drifted = try worker.compile(accepted, remoteGeneration: 8).planSHA256
            XCTAssertNotEqual(drifted, hash)
            XCTAssertThrowsError(try worker.compile(accepted, remoteGeneration: 8, confirmation: hash)) {
                XCTAssertEqual($0 as? LifecycleCommandRunnerError, .confirmationMismatch(expected: drifted, provided: hash))
            }
        }
    }

    func testAssignedSagaWaitsAtTheGateAndResumesTheSameOperation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("v385-gated-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let preview = try Worker(store: SQLiteStateStore(path: root.appendingPathComponent("preview.sqlite").path))
        let offered = try preview.accept(generation: 1, configureReadiness: true)
        let previewPlan = try preview.compile(offered, remoteGeneration: 7)
        let worker = try Worker(store: SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path), matching: preview)
        let accepted = try worker.accept(
            generation: 1, fence: offered.fencingToken, nodePlanSHA256: previewPlan.planSHA256, configureReadiness: true
        )
        let plan = try worker.compile(accepted, remoteGeneration: 7, confirmation: accepted.nodePlanSHA256)
        try worker.registerProject()
        let gate = try XCTUnwrap(plan.clusterScope?.remoteGates.first)
        let delivery = ClusterAssignedReadinessDelivery(store: worker.store)
        let authority = try worker.sessionAuthority()
        let effects = RecordingGateEffects()
        let saga = LifecycleSagaExecutor(store: worker.store, effects: effects, validator: effects)
        let groupID = UUID().uuidString.lowercased()

        func publish(
            _ state: ClusterDependencyState, sequence: Int64, at now: Date, target: ClusterDependencyTarget? = nil
        ) throws {
            let fact = ClusterDependencyFact(
                clusterOperationUUID: worker.operation, target: target ?? gate.required, sequence: sequence, state: state,
                observedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000),
                resourceUUID: state == .unavailable ? nil : gate.required.placementID, restartVerified: nil
            )
            try delivery.receive([fact], binding: accepted, operationUUID: worker.operation, authority: authority, now: now)
        }
        func execute() async throws -> LifecycleSagaExecutionResult {
            try await saga.executeAssigned(
                plan: plan, binding: accepted, authority: authority, groupID: groupID, lockOwner: "worker-test"
            )
        }
        XCTAssertThrowsError(try publish(.ready, sequence: 1, at: Date())) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
        }
        let held = try await execute()
        XCTAssertEqual(held.status, .interrupted)
        XCTAssertTrue(held.checkpoint.hasSuffix(":remote-dependency-wait"))
        let firstEffects = await effects.applied
        XCTAssertTrue(firstEffects.isEmpty)

        let now = Date()
        let wrongGeneration = try ClusterDependencyTarget(
            projectUUID: gate.required.projectUUID, nodeUUID: gate.required.nodeUUID,
            placementID: gate.required.placementID, placementEpoch: gate.required.placementEpoch,
            assignmentGeneration: gate.required.assignmentGeneration + 1
        )
        XCTAssertThrowsError(try publish(.ready, sequence: 1, at: now, target: wrongGeneration)) {
            XCTAssertEqual($0 as? ClusterDependencyFactError, .unauthorizedSource)
        }
        try publish(.ready, sequence: 1, at: now.addingTimeInterval(-1))
        try publish(.unavailable, sequence: 3, at: now)
        try publish(.ready, sequence: 2, at: now)
        let stillHeld = try await execute()
        XCTAssertEqual(stillHeld.status, .interrupted)
        XCTAssertEqual(stillHeld.groupID, held.groupID)
        let heldEffects = await effects.applied
        XCTAssertTrue(heldEffects.isEmpty)

        try publish(.ready, sequence: 4, at: Date())
        let finished = try await execute()
        XCTAssertEqual(finished.status, .succeeded)
        XCTAssertEqual(finished.groupID, held.groupID)
        let applied = await effects.applied
        XCTAssertEqual(Set(applied), Set(plan.nodes.map(\.key)))
        XCTAssertEqual(applied.count, plan.nodes.count)

        let created = try XCTUnwrap(plan.nodes.first { $0.action == .create })
        let placement = try XCTUnwrap(created.clusterPlacement)
        let resource = try XCTUnwrap(UUID(uuidString: created.resourceUUID))
        let identifier = try XCTUnwrap(created.resourceIdentifier)
        let target = try ClusterDependencyTarget(
            projectUUID: worker.project, nodeUUID: worker.worker, placementID: placement.placementID,
            placementEpoch: placement.epoch, assignmentGeneration: accepted.generation
        )
        let identity = RuntimeServiceIdentity(projectName: "demo", serviceName: "web", instanceName: "replica-1")
        let owner = OwnershipRecord(
            id: created.resourceUUID, resourceIdentifier: identifier, resourceType: "container",
            projectID: "project-demo", serviceName: "web", runtimeAdapter: plan.providerID.rawValue,
            createdAt: "2026-12-02T12:00:00Z", observedAt: "2026-12-02T12:00:00Z",
            cleanupEligible: true, metadataJSONRedacted: "{}", identityVersion: RuntimeManagedResourceIdentity.currentVersion,
            resourceUUID: created.resourceUUID, resourceGeneration: created.resourceGeneration,
            projectResourceUUID: plan.projectResourceUUID, projectGeneration: plan.projectGeneration,
            providerGeneration: plan.providerGeneration, fencingToken: created.fencingToken, clusterPlacement: placement
        )
        try worker.store.ownership.upsert(owner)
        let localBinding = try LifecycleResourceBinding(record: owner, identity: identity, providerID: plan.providerID)
        let image = RuntimeLocalImageEvidence(
            reference: "local/web:latest", descriptorDigest: "sha256:" + String(repeating: "a", count: 64),
            variantDigest: "sha256:" + String(repeating: "c", count: 64), architecture: "arm64", operatingSystem: "linux"
        )
        func collect(
            lifecycle: RuntimeInventoryLifecycleState, exactOwner: Bool, health: RuntimeInventoryHealth,
            probeReady: Bool = true, verifiedInstance: Bool = true
        ) async throws -> ClusterDependencyFact {
            let adapter = LifecycleLiveTestAdapter(
                capability: lifecycleLiveCapability(build: "25F90"),
                resources: [LifecycleLiveTestResource(
                    desired: DesiredRuntimeService(identity: identity, image: image.reference), resourceIdentifier: identifier,
                    runtimeID: verifiedInstance ? UUID().uuidString.lowercased() : identifier,
                    lifecycle: lifecycle, ownership: exactOwner ? localBinding.ownershipEvidence : nil
                )], imageEvidence: image, stateDatabasePath: worker.store.path, projectID: "project-demo"
            )
            await adapter.useAuthoritativeInventory()
            await adapter.setInventoryHealth(health)
            let collector = ClusterAssignedReadinessCollection(store: worker.store, runtime: { _ in adapter }, probe: { context in
                XCTAssertTrue(verifiedInstance, "A reusable name alone must not authorize an active probe")
                XCTAssertEqual(context.owner.resourceUUID, created.resourceUUID)
                XCTAssertNotNil(context.desired.probes.readiness)
                return probeReady
            })
            let facts = try await collector.collect([target], binding: accepted, operationUUID: worker.operation, authority: authority)
            return try XCTUnwrap(facts.first)
        }
        let noNativeProbes = RuntimeInventoryHealth(availability: .unsupported)
        let ready = try await collect(lifecycle: .running, exactOwner: true, health: noNativeProbes)
        XCTAssertEqual(ready.state, .ready)
        XCTAssertEqual(ready.resourceUUID, resource)
        let unidentified = try await collect(lifecycle: .running, exactOwner: true, health: noNativeProbes, verifiedInstance: false)
        XCTAssertEqual(unidentified.state, .started)
        XCTAssertGreaterThan(unidentified.sequence, ready.sequence)
        let failedProbe = try await collect(lifecycle: .running, exactOwner: true, health: noNativeProbes, probeReady: false)
        XCTAssertEqual(failedProbe.state, .started)
        XCTAssertGreaterThan(failedProbe.sequence, unidentified.sequence)
        let unhealthy = try await collect(
            lifecycle: .running, exactOwner: true, health: RuntimeInventoryHealth(availability: .available, state: .unhealthy)
        )
        XCTAssertEqual(unhealthy.state, .started)
        XCTAssertGreaterThan(unhealthy.sequence, ready.sequence)
        let unowned = try await collect(lifecycle: .running, exactOwner: false, health: noNativeProbes)
        XCTAssertEqual(unowned.state, .unavailable)
        XCTAssertNil(unowned.resourceUUID)
        XCTAssertGreaterThan(unowned.sequence, unhealthy.sequence)
        let unverifiedExit = try await collect(lifecycle: .exited, exactOwner: true, health: noNativeProbes)
        XCTAssertEqual(unverifiedExit.state, .unavailable)
        XCTAssertNil(unverifiedExit.resourceUUID)
    }

    func testAssignedDownRunsOnlyTheConfirmedWaveAndResumesWithoutRepeatingStops() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cluster-down-wave-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("worker.sqlite").path
        let worker = try Worker(store: SQLiteStateStore(path: database))
        try worker.registerProject()
        let authority = try worker.sessionAuthority()
        let journal = ClusterWorkerAssignmentJournal(store: worker.store)
        let before = try worker.offer(generation: 1, includeIndependentService: true, independentJob: true)
        let previous = try before.confirmed(nodePlanSHA256: String(repeating: "a", count: 64))
        _ = try journal.accept(previous, inputs: before.inputs, operationUUID: worker.operation, authority: authority)
        let manifest = try ManifestValidator.validated(before.inputs.canonicalManifest)
        let map = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(before.inputs.canonicalPlacementMapJSON.utf8))
        let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: map, controlNodeUUID: worker.control)
        let schedule = try graph.downReplicaSchedule()
        let digest = try schedule.sha256()
        let first = try XCTUnwrap(schedule.waves[0].first { $0.nodeUUID == worker.worker })
        let second = try XCTUnwrap(schedule.waves[1].first { $0.nodeUUID == worker.worker })
        let operation = UUID()
        let assignment = UUID()
        let fence = UUID()
        let actions = try [("stop-web", first), ("stop-audit", second)].map { key, placement in
            try LifecyclePlanNode(key: key, action: .stop, resourceUUID: placement.placementID.uuidString.lowercased(),
                                  resourceGeneration: 1, fencingToken: fence.uuidString.lowercased(), clusterPlacement: placement)
        }
        let plan = try LifecyclePlan(
            command: .down, projectID: "project-demo", projectName: "demo", projectResourceUUID: worker.project.uuidString.lowercased(),
            projectGeneration: 1, providerID: .appleContainerCLI, providerGeneration: 1,
            manifestSHA256: before.inputs.manifestSHA256, observationSHA256: digest, capabilitySHA256: digest,
            nodes: actions, clusterScope: .init(nodeUUID: worker.worker, assignmentGeneration: 2,
                placementMapSHA256: before.inputs.placementMapSHA256, fencingToken: fence, operationUUID: operation, remoteGates: [],
                down: .init(assignmentUUID: assignment, previousAssignmentUUID: previous.assignmentUUID,
                            previousOperationUUID: worker.operation, scheduleSHA256: digest))
        )
        let binding = try ClusterAssignmentBinding(
            assignmentUUID: assignment, projectUUID: worker.project, generation: 2, fencingToken: fence,
            manifestSHA256: before.inputs.manifestSHA256, placementMapSHA256: before.inputs.placementMapSHA256, nodePlanSHA256: plan.planSHA256
        )
        let intent = try LifecycleSagaExecutor.acceptedWorkerIntent(plan)
        _ = try journal.acceptDown(binding, replacing: previous, previousOperation: worker.operation, inputs: before.inputs,
                                   operationUUID: operation, authority: authority, intent: intent, requireLiveSession: {})
        let effects = RecordingGateEffects()
        func execute(_ wave: ClusterAssignedDownWave?) async throws -> LifecycleSagaExecutionResult {
            try await LifecycleSagaExecutor(store: SQLiteStateStore(path: database), effects: effects, validator: effects).executeAssigned(
                plan: plan, binding: binding, authority: authority, groupID: intent.id, lockOwner: "worker-down-test", downWave: wave
            )
        }
        let invalidWaves: [ClusterAssignedDownWave?] = [nil, .init(predecessor: previous, index: schedule.waves.count)]
        for wave in invalidWaves {
            do {
                _ = try await execute(wave)
                XCTFail("A missing or invalid wave must be refused before any stop.")
            } catch {
                XCTAssertEqual(error as? ClusterAssignmentStateError, .invalidBinding)
            }
        }
        let premature = try await execute(.init(predecessor: previous, index: 1))
        XCTAssertEqual(premature.status, .interrupted)
        XCTAssertTrue(premature.completedNodeKeys.isEmpty)
        let prematureEffects = await effects.applied
        XCTAssertTrue(prematureEffects.isEmpty)
        let outcome = try await execute(.init(predecessor: previous, index: 0))
        XCTAssertEqual(outcome.status, .interrupted)
        XCTAssertTrue(outcome.checkpoint.hasSuffix(":cluster-teardown-wave-wait"))
        let replay = try await execute(.init(predecessor: previous, index: 0))
        XCTAssertEqual(replay.completedNodeKeys, outcome.completedNodeKeys)
        let firstEffects = await effects.applied
        XCTAssertEqual(firstEffects, ["stop-web"])
        func completionOperations() throws -> [UUID] {
            let reopened = SQLiteStateStore(path: database)
            return try reopened.events.loadAll()
                .filter { $0.type == ClusterEventKind.assignmentCompleted.rawValue }
                .map { try XCTUnwrap(ClusterEventPayload.decode($0)?.clusterOperationUUID) }
        }
        XCTAssertTrue(try completionOperations().isEmpty)
        let completed = try await execute(.init(predecessor: previous, index: 1))
        XCTAssertEqual(completed.status, .succeeded)
        XCTAssertEqual(completed.groupID, outcome.groupID)
        XCTAssertEqual(try completionOperations(), [operation])
        let finalReplay = try await execute(.init(predecessor: previous, index: 1))
        XCTAssertEqual(finalReplay.status, .alreadySucceeded)
        XCTAssertEqual(try completionOperations(), [operation])
        let allEffects = await effects.applied
        XCTAssertEqual(allEffects, ["stop-web", "stop-audit"])
    }

    func testRemoteGateDoesNotHoldIndependentWorkInTheSameWorkerSlice() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("v385-independent-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let preview = try Worker(store: SQLiteStateStore(path: root.appendingPathComponent("preview.sqlite").path))
        let offered = try preview.accept(generation: 1, includeIndependentService: true)
        let previewPlan = try preview.compile(offered, remoteGeneration: 7, parallelism: 4)
        let worker = try Worker(store: SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path), matching: preview)
        let accepted = try worker.accept(
            generation: 1, fence: offered.fencingToken, nodePlanSHA256: previewPlan.planSHA256, includeIndependentService: true
        )
        let plan = try worker.compile(accepted, remoteGeneration: 7, confirmation: accepted.nodePlanSHA256, parallelism: 4)
        try worker.registerProject()
        let effects = RecordingGateEffects()
        let result = try await LifecycleSagaExecutor(store: worker.store, effects: effects, validator: effects).executeAssigned(
            plan: plan, binding: accepted, authority: worker.sessionAuthority(),
            groupID: UUID().uuidString.lowercased(), lockOwner: "worker-test"
        )
        XCTAssertEqual(result.status, .interrupted)
        XCTAssertTrue(result.checkpoint.hasSuffix(":remote-dependency-wait"))
        let auditPlacement = ClusterOwnershipPlacement.identifier(
            projectUUID: worker.project, service: "audit", replicaIndex: 0, nodeUUID: worker.worker, epoch: 1
        )
        let independent = plan.nodes.filter {
            $0.clusterPlacement?.placementID.uuidString.lowercased() == auditPlacement
        }.map(\.key)
        XCTAssertFalse(independent.isEmpty)
        let applied = await effects.applied
        XCTAssertEqual(Set(applied), Set(independent))
    }

    func testWorkerMembershipChangeStopsTheNextEffect() async throws {
        try await assertWorkerMembershipChangeHolds(beforeFinalizer: false)
    }

    func testWorkerMembershipChangeBeforeFinalizationCannotReportSuccess() async throws {
        try await assertWorkerMembershipChangeHolds(beforeFinalizer: true)
    }

    private func assertWorkerMembershipChangeHolds(beforeFinalizer: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("v385-epoch-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let preview = try Worker(store: SQLiteStateStore(path: root.appendingPathComponent("preview.sqlite").path))
        let offered = try preview.accept(generation: 1)
        let previewPlan = try preview.compile(offered, remoteGeneration: 7)
        let worker = try Worker(store: SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path), matching: preview)
        let accepted = try worker.accept(generation: 1, fence: offered.fencingToken, nodePlanSHA256: previewPlan.planSHA256)
        let plan = try worker.compile(accepted, remoteGeneration: 7, confirmation: accepted.nodePlanSHA256)
        try worker.registerProject()
        let gate = try XCTUnwrap(plan.clusterScope?.remoteGates.first)
        let assignment = try XCTUnwrap(ClusterWorkerAssignmentJournal(store: worker.store).current(project: worker.project))
        let now = Date()
        try ClusterDependencyFactRepository(store: worker.store).receiveFromControl([
            ClusterDependencyFact(
                clusterOperationUUID: worker.operation, target: gate.required, sequence: 1, state: .ready,
                observedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000), resourceUUID: gate.required.placementID,
                restartVerified: nil
            )
        ], scope: ClusterDependencyFactScope(assignment: assignment, targets: [gate.required]), now: now)
        let effectCount = beforeFinalizer ? plan.nodes.count : 1
        let effects = RecordingGateEffects(afterApply: { count in
            guard count == effectCount else { return }
            do {
                try worker.store.withValidatedConnection {
                    try $0.run("UPDATE cluster_membership SET membership_epoch = 2 WHERE singleton = 1")
                }
            } catch {
                XCTFail("Fixture could not advance worker membership: \(error)")
            }
        })
        let saga = LifecycleSagaExecutor(store: worker.store, effects: effects, validator: effects, finalizer: effects)
        let outcome = try await saga.executeAssigned(
            plan: plan, binding: accepted, authority: worker.sessionAuthority(),
            groupID: UUID().uuidString.lowercased(), lockOwner: "worker-test"
        )
        XCTAssertEqual(outcome.status, .safeHold)
        XCTAssertEqual(outcome.checkpoint, "cluster:context-stale")
        let applied = await effects.applied
        let finalized = await effects.finalized
        XCTAssertFalse(finalized)
        XCTAssertEqual(applied.count, effectCount)
        XCTAssertEqual(outcome.completedNodeKeys, applied)
    }

    func testWorkerLivePlanningObservesOnlyTheAcceptedSliceAndIgnoresTheLocalManifest() throws {
        try withFixture { fixture in
            let worker = try Worker(store: fixture.store)
            let image = "registry.example/api@sha256:" + String(repeating: "a", count: 64)
            let binding = try worker.accept(generation: 1, webImage: image)
            var environment = fixture.environment
            environment.readTextFile = { _ in
                XCTFail("Worker planning must read the accepted manifest from the journal.")
                throw CocoaError(.fileReadNoSuchFile)
            }
            let planner = ClusterWorkerLifecyclePlanning(environment: environment)
            let options = fixture.options(command: .up, dryRun: true)
            let generations: [UUID: Int64] = [worker.worker: binding.generation, worker.control: 7]
            XCTAssertThrowsError(try planner.plan(
                options: options, binding: binding, operationUUID: UUID(), assignmentGenerations: generations
            )) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertTrue(try fixture.adapterSnapshot().observationDesiredStates.isEmpty)

            let plan = try planner.plan(
                options: options, binding: binding, operationUUID: worker.operation, assignmentGenerations: generations
            )
            let runtime = try fixture.adapterSnapshot()
            let observed = try XCTUnwrap(runtime.observationDesiredStates.last)
            XCTAssertEqual(observed.services.map(\.logicalServiceName), ["web"])
            XCTAssertEqual(observed.services.map(\.replicaIndex), [1])
            XCTAssertEqual(plan.clusterScope?.nodeUUID, worker.worker)
            XCTAssertEqual(plan.clusterScope?.remoteGates.first?.required.nodeUUID, worker.control)
            let create = try XCTUnwrap(plan.nodes.first { $0.action == .create })
            XCTAssertTrue(create.desiredSpecificationJSONRedacted.contains(image))
            XCTAssertTrue(runtime.mutations.isEmpty)
        }
    }

    func testInitialOfferIsReadOnlyAndMatchesThePlanAfterAcceptance() throws {
        try withFixture { fixture in
            let worker = try Worker(store: fixture.store)
            let offer = try worker.offer(
                generation: 1, webImage: "registry.example/api@sha256:" + String(repeating: "a", count: 64)
            )
            let planner = ClusterWorkerLifecyclePlanning(environment: fixture.environment)
            let options = fixture.options(command: .up, dryRun: true)
            let generations: [UUID: Int64] = [worker.worker: 1, worker.control: 7]
            let journal = ClusterWorkerAssignmentJournal(store: worker.store)
            let authority = try worker.sessionAuthority()

            let preview = try planner.preview(
                options: options, offer: offer, operationUUID: worker.operation,
                assignmentGenerations: generations, authority: authority
            )
            XCTAssertNil(try journal.current(project: worker.project))
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)

            let binding = try offer.confirmed(nodePlanSHA256: preview.planSHA256)
            XCTAssertEqual(try journal.accept(binding, inputs: offer.inputs, operationUUID: worker.operation, authority: authority), .accepted)
            let accepted = try planner.plan(
                options: options, binding: binding, operationUUID: worker.operation, assignmentGenerations: generations
            )
            XCTAssertEqual(accepted, preview)
            XCTAssertThrowsError(try planner.preview(
                options: options, offer: offer, operationUUID: worker.operation,
                assignmentGenerations: generations, authority: authority
            )) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
        }
    }

    func testDownPreviewRequiresTheCurrentPredecessorAndLeavesTheFenceUnchanged() throws {
        try withFixture { fixture in
            let worker = try Worker(store: fixture.store)
            let prior = try worker.accept(generation: 1)
            let offer = try worker.offer(generation: 2)
            let manifest = try ManifestValidator.validated(offer.inputs.canonicalManifest)
            let map = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(offer.inputs.canonicalPlacementMapJSON.utf8))
            let schedule = try ClusterReplicaActionGraph(manifest: manifest, placements: map, controlNodeUUID: worker.control)
                .downReplicaSchedule().sha256()
            let planner = ClusterWorkerLifecyclePlanning(environment: fixture.environment)
            let authority = try worker.sessionAuthority()
            let options = fixture.options(command: .down, dryRun: true)
            let operation = UUID()
            func preview(_ previousOperation: UUID, scheduleSHA256: String) throws -> LifecyclePlan {
                try planner.previewDown(
                    options: options, offer: offer, operationUUID: operation,
                    assignmentGenerations: [worker.worker: 2, worker.control: 8], predecessor: prior,
                    previousOperation: previousOperation, scheduleSHA256: scheduleSHA256, authority: authority
                )
            }
            XCTAssertThrowsError(try preview(UUID(), scheduleSHA256: schedule)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertThrowsError(try preview(worker.operation, scheduleSHA256: String(repeating: "a", count: 64))) {
                XCTAssertEqual($0 as? ClusterPlanCommitmentError, .confirmationMismatch)
            }
            let prepared = try preview(worker.operation, scheduleSHA256: schedule)
            XCTAssertEqual(prepared.clusterScope?.down?.scheduleSHA256, schedule)
            XCTAssertEqual(prepared.clusterScope?.assignmentGeneration, 2)
            XCTAssertEqual(prepared.clusterScope?.fencingToken, offer.fencingToken)
            XCTAssertEqual(try ClusterWorkerAssignmentJournal(store: fixture.store).current(project: worker.project)?.binding, prior)
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
        }
    }

    func testConfirmedWorkerAssignmentProvisionsAndDetachesOnlyItsOwnNamedVolume() throws {
        try withFixture { fixture in
            let worker = try Worker(store: fixture.store)
            try fixture.wait { await fixture.adapter.useAuthoritativeInventory() }
            let directory = fixture.directory.path
            let canonicalDirectory = directory.hasPrefix("/var/") ? "/private" + directory : directory
            let providerRoot = URL(fileURLWithPath: canonicalDirectory).appendingPathComponent("provider")
            let provider = try LocalStorageProvider(rootURL: providerRoot, totalCapacityBytes: 16 * 1_024 * 1_024)
            var environment = try fixture.localSchedulerEnvironment(nodeID: worker.worker)
            environment.storageProvider = { provider }
            environment.storageProviderRootURL = { providerRoot }
            let engine = ClusterWorkerLifecyclePlanning(environment: environment)
            let digest = String(repeating: "a", count: 64)
            let manifest = try ManifestCanonicalEncoder.encode(ManifestValidator.validated("""
                version: 3
                project: demo
                volumes:
                  data: {capacity: 1MiB}
                  archive: {capacity: 1MiB}
                services:
                  api:
                    image: registry.example/api@sha256:\(digest)
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                    volumes: ["data:/var/lib/api"]
                  db:
                    image: registry.example/db@sha256:\(digest)
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                    volumes: ["archive:/var/lib/db"]
                """))
            let map = try ClusterPlacementMap(projectUUID: worker.project, replicas: [
                .init(serviceName: "api", replicaIndex: 0, nodeUUID: worker.worker, epoch: 1),
                .init(serviceName: "db", replicaIndex: 0, nodeUUID: worker.control, epoch: 1)
            ])
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: manifest,
                canonicalPlacementMapJSON: String(decoding: encoder.encode(map), as: UTF8.self))
            let offer = try ClusterAssignmentOffer(
                assignmentUUID: UUID(), projectUUID: worker.project, generation: 1, fencingToken: UUID(), inputs: inputs
            )
            let authority = try worker.sessionAuthority()
            let generations: [UUID: Int64] = [worker.worker: 1, worker.control: 1]
            let preview = try engine.preview(options: fixture.options(command: .up, dryRun: true),
                offer: offer, operationUUID: worker.operation, assignmentGenerations: generations, authority: authority)
            let state = StorageStateRepository(store: worker.store)
            XCTAssertTrue(try state.loadVolumes(projectID: preview.projectID).isEmpty)
            let options = fixture.options(command: .up, dryRun: false, confirmation: preview.planSHA256)
            let result = try fixture.wait {
                try await engine.executeOffer(options: options, offer: offer, operationUUID: worker.operation,
                    assignmentGenerations: generations, authority: authority)
            }
            XCTAssertEqual(result.status, .succeeded, result.recoveryHintRedacted)
            let volumes = try state.loadVolumes(projectID: preview.projectID)
            XCTAssertEqual(volumes.map(\.name), ["data"])
            let volume = try XCTUnwrap(volumes.first)
            XCTAssertEqual(volume.topologyNodeID, worker.worker.uuidString.lowercased())
            let attachment = try XCTUnwrap(state.loadAttachments(volumeID: volume.id).first)
            XCTAssertEqual(attachment.nodeUUID, volume.topologyNodeID)
            XCTAssertEqual(attachment.path, "/var/lib/api")

            let stagingPath = try XCTUnwrap(attachment.stagingPath)
            let retained = URL(fileURLWithPath: stagingPath).appendingPathComponent("retained.txt")
            try Data("retain".utf8).write(to: retained)
            try fixture.wait { await fixture.adapter.setPreserveExistingOwnershipFenceOnMutation(true) }
            let predecessor = try offer.confirmed(nodePlanSHA256: preview.planSHA256)
            let downOffer = try ClusterAssignmentOffer(
                assignmentUUID: UUID(), projectUUID: worker.project, generation: 2, fencingToken: UUID(), inputs: inputs
            )
            let schedule = try ClusterReplicaActionGraph(manifest: ManifestValidator.validated(manifest),
                placements: map, controlNodeUUID: worker.control).downReplicaSchedule()
            let wave = try XCTUnwrap(schedule.waves.firstIndex { $0.contains { $0.nodeUUID == worker.worker } })
            let scheduleSHA256 = try schedule.sha256()
            let downOperation = UUID()
            let downGenerations: [UUID: Int64] = [worker.worker: 2, worker.control: 2]
            let downPreview = try engine.previewDown(options: fixture.options(command: .down, dryRun: true),
                offer: downOffer, operationUUID: downOperation, assignmentGenerations: downGenerations,
                predecessor: predecessor, previousOperation: worker.operation, scheduleSHA256: scheduleSHA256, authority: authority)
            XCTAssertEqual(try state.loadAttachment(id: attachment.id)?.checkpoint, .attachedCommitted)
            let down = try fixture.wait {
                try await engine.executeDownOffer(
                    options: fixture.options(command: .down, dryRun: false, confirmation: downPreview.planSHA256),
                    offer: downOffer, operationUUID: downOperation, assignmentGenerations: downGenerations,
                    previousOperation: worker.operation, scheduleSHA256: scheduleSHA256,
                    wave: .init(predecessor: predecessor, index: wave), authority: authority, requireLiveSession: {}
                )
            }
            XCTAssertEqual(down.status, .succeeded, down.recoveryHintRedacted)
            XCTAssertEqual(try state.loadAttachment(id: attachment.id)?.checkpoint, .detachedCommitted)
            XCTAssertEqual(try Data(contentsOf: retained), Data("retain".utf8))
            XCTAssertEqual(try state.loadVolumes(projectID: preview.projectID), volumes)
        }
    }

    func testConfirmedAssignmentExecutesThroughWorkerRuntimeOnlyOnce() throws {
        try withFixture { fixture in
            let worker = try Worker(store: fixture.store, credentialDER: Data([1, 2, 3]))
            try fixture.wait { await fixture.adapter.useAuthoritativeInventory() }
            let environment = try fixture.localSchedulerEnvironment(nodeID: worker.worker)
            let engine = ClusterWorkerLifecyclePlanning(environment: environment)
            let offer = try worker.offer(
                generation: 1, webImage: "registry.example/api@sha256:" + String(repeating: "a", count: 64),
                includeIndependentService: true, independentJob: true
            )
            let authority = try worker.sessionAuthority()
            let generations: [UUID: Int64] = [worker.worker: 1, worker.control: 7]
            let preview = try engine.preview(
                options: fixture.options(command: .up, dryRun: true), offer: offer, operationUUID: worker.operation,
                assignmentGenerations: generations, authority: authority
            )
            let binding = try offer.confirmed(nodePlanSHA256: preview.planSHA256)
            let journal = ClusterWorkerAssignmentJournal(store: worker.store)
            let wrong = String(repeating: "e", count: 64)
            let wrongOptions = fixture.options(command: .up, dryRun: false, confirmation: wrong)
            XCTAssertThrowsError(try fixture.wait {
                try await engine.executeOffer(
                    options: wrongOptions, offer: offer, operationUUID: worker.operation,
                    assignmentGenerations: generations, authority: authority
                )
            }) {
                XCTAssertEqual($0 as? LifecycleCommandRunnerError, .confirmationMismatch(expected: preview.planSHA256, provided: wrong))
            }
            XCTAssertNil(try journal.current(project: worker.project))

            let options = fixture.options(command: .up, dryRun: false, confirmation: preview.planSHA256)
            enum SessionFailure: Error { case linkClosed }
            let events = try worker.store.events.loadAll()
            XCTAssertThrowsError(try fixture.wait {
                try await engine.executeOffer(
                    options: options, offer: offer, operationUUID: worker.operation,
                    assignmentGenerations: generations, authority: authority,
                    requireLiveSession: { throw SessionFailure.linkClosed }
                )
            }) { XCTAssertEqual($0 as? SessionFailure, .linkClosed) }
            XCTAssertNil(try journal.current(project: worker.project))
            XCTAssertEqual(try worker.store.events.loadAll(), events)
            XCTAssertTrue(try worker.store.operationGroups.loadAll().isEmpty)
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)

            let handoffChecks = Mutex(0)
            XCTAssertThrowsError(try fixture.wait {
                try await engine.executeOffer(
                    options: options, offer: offer, operationUUID: worker.operation,
                    assignmentGenerations: generations, authority: authority, requireLiveSession: {
                        let count = handoffChecks.withLock { value in value += 1; return value }
                        if count > 1 { throw SessionFailure.linkClosed }
                    }
                )
            }) { XCTAssertEqual($0 as? SessionFailure, .linkClosed) }
            let retained = try XCTUnwrap(worker.store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256))
            XCTAssertEqual(retained.checkpoint, "intent-persisted")
            XCTAssertEqual(retained.status, .interrupted)
            XCTAssertEqual(try journal.current(project: worker.project)?.binding, binding)
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)

            let checks = Mutex(0)
            let interrupted = try fixture.wait {
                try await engine.executeOffer(
                    options: options, offer: offer, operationUUID: worker.operation,
                    assignmentGenerations: generations, authority: authority,
                    requireLiveSession: {
                        let count = checks.withLock { value in value += 1; return value }
                        if count > 2 { throw SessionFailure.linkClosed }
                    }
                )
            }
            XCTAssertEqual(interrupted.status, .interrupted)
            XCTAssertEqual(interrupted.groupID, retained.id)
            XCTAssertGreaterThan(checks.withLock { $0 }, 2)
            XCTAssertEqual(try journal.current(project: worker.project)?.binding, binding)
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)

            let originalGroup = try XCTUnwrap(worker.store.operationGroups.load(id: interrupted.groupID))
            for action in [LifecyclePersistedRecoveryAction.resume, .rollback] {
                XCTAssertThrowsError(try LifecyclePersistedRecoveryDriver(environment: environment).execute(.init(
                    action: action, groupID: originalGroup.id, confirmationPlanSHA256: preview.planSHA256,
                    stateStoreConfiguration: worker.store.configuration, timeoutSeconds: 30
                ))) {
                    guard case .invalidRequest(let message)? = $0 as? LifecyclePersistedRecoveryError else {
                        return XCTFail("Expected cluster recovery refusal, got \($0).")
                    }
                    XCTAssertTrue(message.contains("current cluster assignment"))
                }
                XCTAssertEqual(try worker.store.operationGroups.load(id: originalGroup.id), originalGroup)
                XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
            }

            let reopened = SQLiteStateStore(configuration: worker.store.configuration)
            let accepted = try XCTUnwrap(ClusterWorkerAssignmentJournal(store: reopened).current(project: worker.project))
            let credential = try ClusterWorkerMembershipRepository(store: reopened).workerCredential()
            XCTAssertThrowsError(try fixture.wait {
                try await engine.resumePersistedUp(accepted: accepted, credential: credential) { throw SessionFailure.linkClosed }
            }) { XCTAssertEqual($0 as? SessionFailure, .linkClosed) }
            XCTAssertEqual(try reopened.operationGroups.load(id: originalGroup.id), originalGroup)
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
            let poisoned = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
            let poisonedBinding = try ClusterAssignmentBinding(
                assignmentUUID: UUID(), projectUUID: poisoned, generation: 1, fencingToken: UUID(),
                manifestSHA256: accepted.binding.manifestSHA256, placementMapSHA256: accepted.binding.placementMapSHA256,
                nodePlanSHA256: String(repeating: "f", count: 64)
            )
            _ = try journal.accept(poisonedBinding, inputs: accepted.inputs, operationUUID: UUID(), authority: authority)
            try reopened.withValidatedConnection {
                try $0.run("UPDATE cluster_assignment_recovery_inputs SET canonical_manifest = 'corrupt' WHERE assignment_uuid = ?",
                           bindings: [.text(poisonedBinding.assignmentUUID.uuidString.lowercased())])
            }
            let reopenedJournal = ClusterWorkerAssignmentJournal(store: reopened)
            XCTAssertThrowsError(try reopenedJournal.current(project: poisoned))
            XCTAssertEqual(try reopenedJournal.currentProjects(), [poisoned, worker.project])
            let recoveryAudit = RecoveryAuditRecorder(trail: TamperEvidentAuditTrail(
                store: reopened, keyStore: InMemoryAuditSigningKeyStore()
            ))
            XCTAssertThrowsError(try fixture.wait {
                try await engine.resumePersistedUp(accepted: accepted, credential: credential, auditRecorder: recoveryAudit) {}
            }) { XCTAssertEqual($0 as? RecoveryAuditRecorder.Refusal, .unavailable) }
            XCTAssertEqual(try reopened.operationGroups.load(id: originalGroup.id), originalGroup)
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
            let next = try fixture.wait {
                try await ClusterWorkerLifecyclePlanning.resumePersistedProjects(
                    store: reopened, after: nil, credential: credential, requireOrdinaryMode: {}, auditRecorder: recoveryAudit
                ) { digest in
                    XCTAssertEqual(digest, binding.nodePlanSHA256)
                    return engine
                }
            }
            XCTAssertEqual(next, worker.project)
            let waiting = try XCTUnwrap(reopened.operationGroups.load(id: originalGroup.id))
            XCTAssertEqual(waiting.status, .interrupted)
            XCTAssertTrue(waiting.checkpoint.hasSuffix(":remote-dependency-wait"))
            XCTAssertNil(try fixture.wait {
                try await ClusterWorkerLifecyclePlanning.resumePersistedProjects(
                    store: reopened, after: next, credential: credential, requireOrdinaryMode: {}
                ) { _ in
                    XCTFail("The continuation should skip both earlier projects.")
                    return engine
                }
            })
            func completions() throws -> [UUID] {
                try worker.store.events.loadAll()
                    .filter { $0.type == ClusterEventKind.assignmentCompleted.rawValue }
                    .map { try XCTUnwrap(ClusterEventPayload.decode($0)?.clusterOperationUUID) }
            }
            XCTAssertTrue(try completions().isEmpty)
            let beforeGate = try fixture.adapterSnapshot()
            XCTAssertEqual(beforeGate.mutations, [.create, .start])
            XCTAssertEqual(beforeGate.completionRequirements, [false, true])
            let completionNode = try XCTUnwrap(preview.nodes.first(where: \.requiresVerifiedCompletion))
            let audit = try XCTUnwrap(completionNode.clusterPlacement)
            let completedTarget = try ClusterDependencyTarget(
                projectUUID: worker.project, nodeUUID: worker.worker, placementID: audit.placementID,
                placementEpoch: audit.epoch, assignmentGeneration: binding.generation
            )
            let adapter = fixture.adapter
            let collection = ClusterAssignedReadinessCollection(store: worker.store, runtime: { _ in adapter })
            let facts = try fixture.wait {
                try await collection.collect([completedTarget], binding: binding, operationUUID: worker.operation, authority: authority)
            }
            let completed = try XCTUnwrap(facts.first)
            XCTAssertEqual(completed.state, .completed)
            XCTAssertEqual(completed.resourceUUID, audit.placementID)
            let assignment = try XCTUnwrap(journal.current(project: worker.project))
            let gate = try XCTUnwrap(preview.clusterScope?.remoteGates.first)
            let now = Date()
            try ClusterDependencyFactRepository(store: worker.store).receiveFromControl([
                ClusterDependencyFact(
                    clusterOperationUUID: worker.operation, target: gate.required, sequence: 1, state: .ready,
                    observedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000), resourceUUID: gate.required.placementID,
                    restartVerified: nil
                )
            ], scope: ClusterDependencyFactScope(assignment: assignment, targets: [gate.required]), now: now)

            let resumed = try fixture.wait {
                try await engine.resumePersistedUp(accepted: accepted, credential: credential, auditRecorder: recoveryAudit) {}
            }
            let first = try XCTUnwrap(resumed)
            XCTAssertEqual(first.status, .succeeded, first.recoveryHintRedacted)
            XCTAssertEqual(first.groupID, waiting.id)
            let exported = try recoveryAudit.trail.exportVerified()
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(exported).health, .healthy)
            let records = try JSONDecoder().decode(AuditExportBundle.self, from: exported).records.map(\.record)
                .filter { $0.reasonCode.hasPrefix("cluster.assignment.resume-up.") }
            XCTAssertEqual(records.map(\.outcome), ["accepted", "interrupted", "accepted", "succeeded"])
            XCTAssertEqual(Set(records.compactMap(\.operationRef)), [worker.operation.uuidString.lowercased()])
            XCTAssertEqual(Set(records.compactMap(\.requestID)).count, 2)
            XCTAssertEqual(Set(records.compactMap(\.planRef)), ["sha256:\(binding.nodePlanSHA256)"])
            let desiredLocks = try worker.store.imageDigestLocks.load(projectID: waiting.projectID).filter { $0.stateKind == .desired }
            XCTAssertFalse(desiredLocks.isEmpty)
            XCTAssertTrue(desiredLocks.allSatisfy { $0.lock.nodeUUID == worker.worker })
            XCTAssertEqual(try completions(), [worker.operation])
            let runtime = try fixture.adapterSnapshot()
            XCTAssertEqual(runtime.mutations, [.create, .start, .create, .start])
            let ownership = try worker.store.ownership.clusterContainers(projectUUID: worker.project, nodeUUID: worker.worker)
            XCTAssertEqual(ownership.count, 2)
            let dependent = try XCTUnwrap(ownership.first { $0.clusterPlacement?.placementID == gate.waitingPlacementID })
            XCTAssertEqual(dependent.resourceUUID, gate.waitingPlacementID.uuidString.lowercased())

            let replay = try fixture.wait {
                try await engine.executeAccepted(
                    options: options, binding: binding, operationUUID: worker.operation,
                    assignmentGenerations: generations, authority: authority
                )
            }
            XCTAssertEqual(replay.status, .alreadySucceeded)
            XCTAssertEqual(replay.groupID, first.groupID)
            XCTAssertEqual(try completions(), [worker.operation])
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, runtime.mutations)

            let wrongVerb = fixture.options(command: .rm, dryRun: false, confirmation: preview.planSHA256)
            let stalePrerequisite: [UUID: Int64] = [worker.worker: 1, worker.control: 6]
            for (requested, requestedGenerations) in [(wrongVerb, generations), (options, stalePrerequisite)] {
                XCTAssertThrowsError(try fixture.wait {
                    try await engine.executeAccepted(options: requested, binding: binding, operationUUID: worker.operation,
                        assignmentGenerations: requestedGenerations, authority: authority)
                }) { XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidBinding) }
            }
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, runtime.mutations)

            try fixture.wait { await fixture.adapter.setPreserveExistingOwnershipFenceOnMutation(true) }
            let downOffer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: worker.project, generation: 2,
                                                       fencingToken: UUID(), inputs: offer.inputs)
            let manifest = try ManifestValidator.validated(offer.inputs.canonicalManifest)
            let map = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(offer.inputs.canonicalPlacementMapJSON.utf8))
            let schedule = try ClusterReplicaActionGraph(manifest: manifest, placements: map, controlNodeUUID: worker.control)
                .downReplicaSchedule()
            let scheduleDigest = try schedule.sha256()
            let downOperation = UUID()
            let nextGenerations: [UUID: Int64] = [worker.worker: 2, worker.control: 8]
            let downPreview = try engine.previewDown(options: fixture.options(command: .down, dryRun: true), offer: downOffer,
                operationUUID: downOperation, assignmentGenerations: nextGenerations, predecessor: binding,
                previousOperation: worker.operation, scheduleSHA256: scheduleDigest, authority: authority)
            let downOptions = fixture.options(command: .down, dryRun: false, confirmation: downPreview.planSHA256)
            let stopWave = try XCTUnwrap(schedule.waves.firstIndex { $0.contains { $0.placementID == gate.waitingPlacementID } })
            let downBinding = try downOffer.confirmed(nodePlanSHA256: downPreview.planSHA256)
            func executeDown() throws -> LifecycleSagaExecutionResult {
                try fixture.wait {
                    try await engine.executeDownOffer(options: downOptions, offer: downOffer, operationUUID: downOperation,
                        assignmentGenerations: nextGenerations, previousOperation: worker.operation, scheduleSHA256: scheduleDigest,
                        wave: .init(predecessor: binding, index: stopWave), authority: authority, requireLiveSession: {})
                }
            }
            let downResult = try executeDown()
            XCTAssertEqual(downResult.status, .succeeded)
            XCTAssertEqual(try completions(), [worker.operation, downOperation])
            let downTarget = try ClusterDependencyTarget(projectUUID: worker.project, nodeUUID: worker.worker, placementID: gate.waitingPlacementID,
                placementEpoch: XCTUnwrap(dependent.clusterPlacement?.epoch), assignmentGeneration: 2)
            let stopped = try fixture.wait {
                try await collection.collect([downTarget], binding: downBinding, operationUUID: downOperation, authority: authority)
            }
            let stepStatuses = try worker.store.operationGroupSteps.load(groupID: downResult.groupID).map { "\($0.stepKey)=\($0.status.rawValue)" }
            XCTAssertEqual(stopped.map(\.state), [.stopped],
                "\(downResult.status) \(downResult.checkpoint) \(downResult.recoveryHintRedacted) \(stepStatuses)")
            XCTAssertEqual(stopped.map(\.resourceUUID), [gate.waitingPlacementID])
            let stoppedRuntime = try fixture.adapterSnapshot()
            XCTAssertEqual(stoppedRuntime.mutations, runtime.mutations + [.stop])
            _ = try executeDown()
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, stoppedRuntime.mutations)
            let nativeOwner = RuntimeInventoryOwnershipEvidence(resourceUUID: dependent.resourceUUID, projectUUID: worker.project.uuidString.lowercased(),
                resourceGeneration: dependent.resourceGeneration, projectGeneration: dependent.projectGeneration,
                providerID: .appleContainerCLI, providerGeneration: dependent.providerGeneration, fencingToken: dependent.fencingToken)
            try fixture.wait {
                await fixture.adapter.seedRecoveryResource(
                    desired: .init(identity: .init(projectName: "demo", serviceName: "web", instanceName: "replica-1"), image: "local/web:latest"),
                    resourceIdentifier: dependent.resourceIdentifier, lifecycle: .running, ownership: nativeOwner
                )
            }
            _ = try executeDown()
            let runningAgain = try fixture.wait {
                try await collection.collect([downTarget], binding: downBinding, operationUUID: downOperation, authority: authority)
            }
            XCTAssertEqual(runningAgain.map(\.state), [.ready])
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, stoppedRuntime.mutations)
            try fixture.wait { await fixture.adapter.removeRuntimeResource(resourceUUID: dependent.resourceUUID) }
            let absent = try fixture.wait {
                try await collection.collect([downTarget], binding: downBinding, operationUUID: downOperation, authority: authority)
            }
            XCTAssertEqual(absent.map(\.state), [.unavailable])
            XCTAssertEqual(try completions(), [worker.operation, downOperation])
        }
    }

    func testWorkerRecoversTwoProjectsFromTheirOwnSavedIntents() throws {
        try withFixture { fixture in
            let worker = try Worker(store: fixture.store, credentialDER: Data([1, 2, 3]))
            try fixture.wait { await fixture.adapter.useAuthoritativeInventory() }
            var environment = try fixture.localSchedulerEnvironment(nodeID: worker.worker)
            let secretSentinel = OfflineRecoverySecretSentinel()
            environment.secretResolver = { secretSentinel }
            environment.clusterSecretDeliveryEnabled = true
            let journal = ClusterWorkerAssignmentJournal(store: fixture.store)
            let authority = try worker.sessionAuthority()
            let engine = ClusterWorkerLifecyclePlanning(environment: environment)
            func accept(_ name: String, project: UUID, additionalManifest: String = "") throws -> OperationGroupRecord {
                let manifest = try ManifestValidator.validated("""
                    version: 3
                    project: \(name)
                    services:
                      web:
                        image: registry.example/api@sha256:\(String(repeating: "a", count: 64))
                        resources:
                          requests: {cpus: 1, memory: 256MiB}
                          limits: {cpus: 1, memory: 256MiB}
                    """ + additionalManifest)
                let map = ClusterPlacementMap(projectUUID: project, replicas: [
                    .init(serviceName: "web", replicaIndex: 0, nodeUUID: worker.worker, epoch: 1)
                ])
                let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
                    canonicalPlacementMapJSON: String(decoding: JSONEncoder().encode(map), as: UTF8.self))
                let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1,
                                                       fencingToken: UUID(), inputs: inputs)
                let operation = UUID()
                let plan = try engine.preview(options: fixture.options(command: .up, dryRun: true), offer: offer,
                    operationUUID: operation, assignmentGenerations: [worker.worker: 1], authority: authority)
                let binding = try offer.confirmed(nodePlanSHA256: plan.planSHA256)
                let intent = try LifecycleSagaExecutor.acceptedWorkerIntent(plan)
                XCTAssertEqual(try journal.accept(binding, inputs: inputs, operationUUID: operation, authority: authority, intent: intent), .accepted)
                return intent
            }
            let heldProject = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
            let held = try accept("recover-with-secret", project: heldProject, additionalManifest: """

                    secretEnv:
                      API_TOKEN: keychain://hostwright.tests/recovery-unavailable
                """)
            let existing = try ["recover-one", "recover-two"].map { name -> (project: UUID, group: OperationGroupRecord) in
                let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-\(name)")))
                return (project: project, group: try accept(name, project: project))
            }.sorted { $0.project.uuidString < $1.project.uuidString }
            XCTAssertEqual(try journal.currentProjects().first, heldProject)
            XCTAssertEqual(try fixture.store.operationGroups.loadAll().count, 3)
            let heldAssignment = try XCTUnwrap(journal.current(project: heldProject))
            let heldOptions = fixture.options(command: .up, dryRun: false, confirmation: heldAssignment.binding.nodePlanSHA256)
            XCTAssertThrowsError(try fixture.wait {
                try await engine.executeAccepted(options: heldOptions, binding: heldAssignment.binding,
                    operationUUID: heldAssignment.clusterOperationUUID, assignmentGenerations: [worker.worker: 1], authority: authority)
            }) {
                XCTAssertEqual(($0 as? HostwrightDiagnostic)?.code, .secretDenied)
            }
            XCTAssertEqual(secretSentinel.count, 0)
            let heldBeforeRecovery = try XCTUnwrap(fixture.store.operationGroups.load(id: held.id))
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)

            let reopened = SQLiteStateStore(configuration: fixture.store.configuration)
            let credential = try ClusterWorkerMembershipRepository(store: reopened).workerCredential()
            let recoveredEngine = ClusterWorkerLifecyclePlanning(environment: environment)
            func recover(after cursor: UUID?) throws -> UUID? {
                try fixture.wait {
                    try await ClusterWorkerLifecyclePlanning.resumePersistedProjects(
                        store: reopened, after: cursor, credential: credential, requireOrdinaryMode: {}, planner: { _ in recoveredEngine }
                    )
                }
            }
            let first = try recover(after: nil)
            XCTAssertEqual(first, existing[0].project)
            XCTAssertEqual(try reopened.operationGroups.load(id: existing[0].group.id)?.status, .succeeded)
            XCTAssertEqual(try reopened.operationGroups.load(id: existing[1].group.id)?.status, .interrupted)
            XCTAssertEqual(try recover(after: first), existing[1].project)
            XCTAssertNil(try recover(after: nil))
            XCTAssertTrue(try reopened.operationGroups.load(id: held.id) == heldBeforeRecovery)
            XCTAssertTrue(try reopened.operationGroupSteps.load(groupID: held.id).isEmpty)
            XCTAssertEqual(secretSentinel.count, 0)
            let operations = try reopened.operationGroups.loadAll().filter { $0.id != held.id }
            XCTAssertEqual(Set(operations.map(\.id)), Set(existing.map(\.group.id)))
            XCTAssertEqual(Set(operations.map(\.operationID)), Set(existing.map(\.group.operationID)))
            XCTAssertTrue(operations.allSatisfy { $0.status == .succeeded })
            let completedOperations = try reopened.events.loadAll()
                .filter { $0.type == ClusterEventKind.assignmentCompleted.rawValue }
                .map { try XCTUnwrap(ClusterEventPayload.decode($0)?.clusterOperationUUID.uuidString.lowercased()) }
            XCTAssertEqual(completedOperations, existing.map(\.group.operationID))
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [.create, .start, .create, .start])
        }
    }

    func testRejectsMissingRemoteGenerationAndWrongLocalGeneration() throws {
        try withWorker { fixture in
            let binding = try fixture.accept(generation: 1)
            for generations in [[fixture.worker: Int64(1)], [fixture.worker: 2, fixture.control: 7]] {
                XCTAssertThrowsError(try fixture.plan(binding, generations: generations)) {
                    XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidBinding)
                }
            }
        }
    }

    func testRejectsWrongOperationAndSupersededAssignment() throws {
        try withWorker { fixture in
            let binding = try fixture.accept(generation: 1)
            XCTAssertThrowsError(try fixture.plan(binding, operation: UUID())) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            _ = try fixture.accept(generation: 2, operation: UUID())
            XCTAssertThrowsError(try fixture.plan(binding)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
        }
    }

    func testValidatesCompletePlacementMapBeforePlanningWorkerSlice() throws {
        try withWorker { fixture in
            let binding = try fixture.accept(generation: 1, includeRemoteService: false)
            XCTAssertThrowsError(try fixture.plan(binding)) {
                XCTAssertEqual($0 as? ClusterPlacementError, .invalidReplicaSet("db"))
            }
        }
    }

    private func withWorker(_ body: (Worker) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("v385-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try body(Worker(store: SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)))
    }

    private struct Worker {
        let store: SQLiteStateStore
        let project: UUID
        let cluster: UUID
        let worker: UUID
        let control: UUID
        let operation: UUID
        let ca: String

        init(store: SQLiteStateStore, matching source: Worker? = nil, credentialDER: Data? = nil) throws {
            self.store = store
            project = source?.project ?? UUID()
            cluster = source?.cluster ?? UUID()
            worker = source?.worker ?? UUID()
            control = source?.control ?? UUID()
            operation = source?.operation ?? UUID()
            ca = credentialDER.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
                ?? source?.ca ?? String(repeating: "a", count: 64)
            try store.migrate()
            try store.withValidatedConnection { connection in
                try connection.run("""
                    INSERT INTO cluster_membership (
                        singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                        certificate_generation, membership_epoch
                    ) VALUES (1, ?, ?, ?, ?, 1, 1)
                    """, bindings: [
                        .text(cluster.uuidString.lowercased()), .text(worker.uuidString.lowercased()),
                        .text(control.uuidString.lowercased()), .text(ca)
                    ])
                if let credentialDER {
                    let owner = UUID().uuidString.lowercased()
                    try connection.run("""
                        INSERT INTO cluster_worker_credential_owners (owner_uuid, cluster_uuid, node_uuid, authority_generation)
                        VALUES (?, ?, ?, 1)
                        """, bindings: [.text(owner), .text(cluster.uuidString.lowercased()), .text(worker.uuidString.lowercased())])
                    try connection.run("""
                        UPDATE cluster_membership SET credential_owner_uuid = ?, server_certificate_sha256 = ?,
                            client_certificate_sha256 = ?, leaf_expires_at_ms = ?, ca_der_base64 = ? WHERE singleton = 1
                        """, bindings: [
                            .text(owner), .text(String(repeating: "b", count: 64)), .text(String(repeating: "c", count: 64)),
                            .int64(Int64(Date().addingTimeInterval(180).timeIntervalSince1970 * 1_000)),
                            .text(credentialDER.base64EncodedString())
                        ])
                }
            }
        }

        func accept(
            generation: Int64, includeRemoteService: Bool = true, webTag: String = "latest",
            fence: UUID = UUID(), nodePlanSHA256: String = String(repeating: "b", count: 64), webImage: String? = nil,
            includeIndependentService: Bool = false, configureReadiness: Bool = false, operation: UUID? = nil
        ) throws -> ClusterAssignmentBinding {
            let offer = try offer(generation: generation, includeRemoteService: includeRemoteService, webTag: webTag,
                                  fence: fence, webImage: webImage, includeIndependentService: includeIndependentService,
                                  configureReadiness: configureReadiness)
            let binding = try offer.confirmed(nodePlanSHA256: nodePlanSHA256)
            _ = try ClusterWorkerAssignmentJournal(store: store).accept(
                binding, inputs: offer.inputs, operationUUID: operation ?? self.operation, authority: sessionAuthority()
            )
            return binding
        }

        func offer(
            generation: Int64, includeRemoteService: Bool = true, webTag: String = "latest",
            fence: UUID = UUID(), webImage: String? = nil, includeIndependentService: Bool = false,
            configureReadiness: Bool = false, independentJob: Bool = false
        ) throws -> ClusterAssignmentOffer {
            let baseManifest = """
                version: 3
                project: demo
                services:
                  db:
                    image: local/db:latest
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                  web:
                    image: \(webImage ?? "local/web:\(webTag)")
                    replicas: 2
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                    dependsOn:
                      db: ready
                """
            let independentDependency = """

                      audit: completed
                """
            let readinessProbe = """

                    probes:
                      readiness:
                        exec: ["/bin/check-ready"]
                """
            let independentService = """

                  audit:
                    image: \(webImage ?? "local/audit:latest")
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                """
            let manifest = try ManifestCanonicalEncoder.encode(
                ManifestValidator.validated(
                    baseManifest + (independentJob ? independentDependency : "") +
                        (configureReadiness ? readinessProbe : "") + (includeIndependentService ? independentService : "")
                )
            )
            var replicas = [
                ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: control, epoch: 1),
                ClusterReplicaPlacement(serviceName: "web", replicaIndex: 1, nodeUUID: worker, epoch: 3)
            ]
            if includeIndependentService {
                replicas.append(ClusterReplicaPlacement(serviceName: "audit", replicaIndex: 0, nodeUUID: worker, epoch: 1))
            }
            if includeRemoteService {
                replicas.append(ClusterReplicaPlacement(serviceName: "db", replicaIndex: 0, nodeUUID: control, epoch: 2))
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let map = try String(decoding: encoder.encode(ClusterPlacementMap(projectUUID: project, replicas: replicas)), as: UTF8.self)
            let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: manifest, canonicalPlacementMapJSON: map)
            return try ClusterAssignmentOffer(
                assignmentUUID: UUID(), projectUUID: project, generation: generation, fencingToken: fence, inputs: inputs
            )
        }

        func sessionAuthority() throws -> ClusterWorkerAssignmentAuthority {
            try ClusterWorkerAssignmentAuthority(
                clusterUUID: cluster, nodeUUID: worker, controlNodeUUID: control, caSHA256: ca,
                certificateGeneration: 1, membershipEpoch: 1, controlRelease: HostwrightIdentity.version,
                expiresAt: Date().addingTimeInterval(60)
            )
        }

        func registerProject() throws {
            let stamp = "2026-12-02T12:00:00Z"
            try store.desiredStates.registerProjectForAdmission(StateProjectRecord(
                id: "project-demo", name: "demo", manifestPath: nil,
                manifestHash: String(repeating: "c", count: 64), createdAt: stamp,
                updatedAt: stamp, resourceUUID: project.uuidString.lowercased(),
                manifestVersion: HostwrightContractVersions.manifest, mutationProvider: RuntimeProviderID.appleContainerCLI.rawValue,
                providerGeneration: 1
            ))
        }

        func storeStoppedRevision(placement: ClusterOwnershipPlacement) throws -> LifecycleResourceBinding {
            try registerProject()
            let stamp = "2026-12-02T12:00:00Z"
            let provider = RuntimeProviderID.appleContainerCLI
            let projectID = "project-demo"
            let identity = RuntimeServiceIdentity(projectName: "demo", serviceName: "web", instanceName: "replica-1")
            let record = OwnershipRecord(
                id: UUID().uuidString, resourceIdentifier: identity.managedResourceIdentifier, resourceType: "container",
                projectID: projectID, serviceName: "web", runtimeAdapter: provider.rawValue, createdAt: stamp,
                observedAt: stamp, cleanupEligible: true, metadataJSONRedacted: "{}",
                identityVersion: RuntimeManagedResourceIdentity.currentVersion, resourceUUID: UUID().uuidString.lowercased(),
                resourceGeneration: 2, projectResourceUUID: project.uuidString.lowercased(), clusterPlacement: placement
            )
            try store.ownership.upsert(record)
            return try LifecycleResourceBinding(record: record, identity: identity, providerID: provider)
        }

        func compile(
            _ binding: ClusterAssignmentBinding, remoteGeneration: Int64,
            stoppedRevision: LifecycleResourceBinding? = nil, previous: DesiredRuntimeState? = nil,
            confirmation: String? = nil, parallelism: Int = 1, operation: UUID? = nil
        ) throws -> LifecyclePlan {
            let digest = String(repeating: "c", count: 64)
            let metadata = RuntimeAdapterMetadata(
                providerID: .appleContainerCLI, adapterName: "container", adapterVersion: "1",
                runtimeName: "container", supportsMutation: true, capabilities: [.readOnlyObservation, .lifecycleMutation]
            )
            let observed = stoppedRevision.map { revision in
                [ObservedRuntimeService(
                    identity: revision.identity, resourceIdentifier: revision.resourceIdentifier, image: "local/web:latest",
                    lifecycleState: .stopped, ownership: revision.ownershipEvidence
                )]
            } ?? []
            let preparation = LifecycleCommandPreparation(
                manifestSHA256: binding.manifestSHA256, manifestBaseDirectory: "/tmp",
                desiredState: DesiredRuntimeState(projectName: "demo", services: []),
                previousDesiredState: previous,
                observedState: ObservedRuntimeState(
                    projectName: "demo", services: observed, adapterMetadata: metadata, capabilitySHA256: digest
                ),
                observationSHA256: digest, projectID: "project-demo", projectResourceUUID: project.uuidString.lowercased(),
                projectGeneration: 1, providerID: .appleContainerCLI, providerGeneration: 1,
                capabilitySHA256: digest, planFencingToken: binding.fencingToken.uuidString.lowercased(),
                resourceBindings: stoppedRevision.map { [$0] } ?? []
            )
            let options = LifecycleCLIOptions(
                command: previous == nil ? .up : .update, manifestPath: "/tmp/hostwright.yaml", serviceNames: [],
                confirmationPlanSHA256: confirmation, dryRun: confirmation == nil, runtimeProvider: .appleCLI, timeoutSeconds: 30,
                parallelism: parallelism, output: .json
            )
            return try LifecycleCommandPlanCompiler().compileAssigned(
                options: options, preparation: preparation, store: store, binding: binding,
                operationUUID: operation ?? self.operation, assignmentGenerations: [worker: binding.generation, control: remoteGeneration]
            ).plan
        }

        func plan(
            _ binding: ClusterAssignmentBinding, operation: UUID? = nil, generations: [UUID: Int64]? = nil
        ) throws -> ClusterWorkerPlacementPlan {
            try ClusterWorkerPlacementPlanner(store: store).plan(
                binding: binding, operationUUID: operation ?? self.operation,
                assignmentGenerations: generations ?? [worker: binding.generation, control: 7],
                observed: ObservedRuntimeState(projectName: "demo", services: [])
            )
        }
    }
}

final class OfflineRecoverySecretSentinel: HostwrightSecretResolving {
    private let lookups = Mutex(0)
    var count: Int { lookups.withLock { $0 } }

    func resolve(
        reference: HostwrightSecretReference, for workload: HostwrightSecretWorkloadScope,
        environmentKey: String, at resolutionTime: Date
    ) throws -> HostwrightSecretResolution {
        lookups.withLock { $0 += 1 }
        throw CocoaError(.featureUnsupported)
    }
}

private actor RecordingGateEffects: LifecycleSagaEffects, LifecycleSagaContextValidating, LifecycleSagaFinalizing {
    private(set) var applied: [String] = []
    private(set) var finalized = false
    private let afterApply: @Sendable (Int) -> Void

    init(afterApply: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.afterApply = afterApply
    }

    func validate(plan: LifecyclePlan, node: LifecyclePlanNode, expectedFencingToken: String) async -> LifecycleSagaValidation {
        LifecycleSagaValidation(
            providerID: plan.providerID, providerGeneration: plan.providerGeneration, capabilitySHA256: plan.capabilitySHA256,
            projectResourceUUID: plan.projectResourceUUID, projectGeneration: plan.projectGeneration,
            fencingToken: expectedFencingToken, ownershipVerified: true
        )
    }

    func apply(node: LifecyclePlanNode, context: LifecycleSagaContext) async -> LifecycleSagaApplyOutcome {
        applied.append(node.key)
        afterApply(applied.count)
        return .accepted
    }

    func observe(node: LifecyclePlanNode, context: LifecycleSagaContext) async -> LifecycleSagaObservation {
        .satisfied(LifecycleNodeVerification(summaryRedacted: "Observed test effect."))
    }

    func finalize(context: LifecycleSagaContext) async throws {
        finalized = true
    }

    func compensate(
        compensation: LifecycleCompensation, node: LifecyclePlanNode, context: LifecycleSagaContext
    ) async -> LifecycleSagaCompensationOutcome {
        XCTFail("The assigned gate wait must not cause compensation.")
        return .compensated(LifecycleNodeVerification(summaryRedacted: "Unexpected test compensation."))
    }
}
