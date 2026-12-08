import Crypto
import Foundation
import HostwrightCore
import HostwrightControlPlane
import HostwrightManifest
import HostwrightScheduler
@testable import HostwrightState
import XCTest

final class ClusterDisruptionPermitRepositoryTests: XCTestCase {
    func testReservationRechecksMeasuredBudgetBeforeDispatchAndCanBeCancelled() throws {
        try withFixture { fixture in
            let observations = try fixture.observations()
            let permit = try fixture.reserve(0, observations: observations)
            XCTAssertEqual(try fixture.reserve(0, id: permit.id, observations: []), permit)
            XCTAssertThrowsError(try fixture.reserve(0, observations: observations)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .stalePermit)
            }
            XCTAssertThrowsError(try fixture.reserve(1, observations: observations)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .budgetExhausted)
            }
            let degraded = try fixture.observations(degraded: [1])
            XCTAssertThrowsError(try fixture.dispatch(permit, observations: degraded)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .budgetExhausted)
            }
            XCTAssertEqual(try fixture.unsettled(), [.reserved(permit)])
            try fixture.repository.cancelReservation(permit, operation: fixture.operation, authority: fixture.authority, now: fixture.now)
            XCTAssertTrue(try fixture.unsettled().isEmpty)
            XCTAssertEqual(try fixture.reserve(1, observations: observations).target, observations[1].fact.target)
        }
    }

    func testDispatchedPermitSurvivesRestartAndRequiresExactRetirementAndReplacement() throws {
        try withFixture { fixture in
            let observations = try fixture.observations()
            let permit = try fixture.reserve(0, observations: observations)
            let dispatch = try fixture.dispatch(permit, observations: observations)
            let reopened = ClusterDisruptionPermitRepository(store: SQLiteStateStore(configuration: fixture.store.configuration))
            let later = fixture.now.addingTimeInterval(16)
            XCTAssertEqual(try reopened.unsettled(operation: fixture.operation, authority: fixture.authority, now: later), [.dispatched(dispatch)])
            XCTAssertNoThrow(try reopened.requireUnsettledDispatch(dispatch, operation: fixture.operation, authority: fixture.authority, now: later))
            let forged = ClusterDisruptionDispatch(permit: dispatch.permit, authorizedAtMilliseconds: dispatch.authorizedAtMilliseconds,
                previousObservationSequence: dispatch.previousObservationSequence, previousResourceUUID: dispatch.previousResourceUUID,
                replacementResourceUUID: UUID())
            XCTAssertThrowsError(try reopened.requireUnsettledDispatch(forged, operation: fixture.operation, authority: fixture.authority, now: later)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .stalePermit)
            }
            XCTAssertEqual(try reopened.dispatch(
                permit, operation: fixture.operation, authority: fixture.authority,
                replacing: fixture.resources[0], with: fixture.replacement, observations: [], now: later
            ), dispatch)
            XCTAssertThrowsError(try reopened.cancelReservation(
                permit, operation: fixture.operation, authority: fixture.authority, now: later
            )) { XCTAssertEqual($0 as? ClusterDisruptionPermitError, .stalePermit) }
            let fresh = try fixture.observations(offset: 16)
            XCTAssertThrowsError(try fixture.reserve(1, observations: fresh, offset: 16)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .budgetExhausted)
            }
            let observed = try fixture.observation(0, resource: fixture.replacement, sequence: 2, offset: 16)
            let wrongUUID = ClusterDisruptionCompletion(dispatch: dispatch, retiredResourceUUID: UUID(), replacement: observed)
            XCTAssertThrowsError(try reopened.complete(wrongUUID, operation: fixture.operation, authority: fixture.authority, now: later)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .completionUnverified)
            }
            let wrongReplacement = ClusterDisruptionCompletion(dispatch: dispatch, retiredResourceUUID: fixture.resources[0], replacement: fresh[0])
            XCTAssertThrowsError(try reopened.complete(wrongReplacement, operation: fixture.operation, authority: fixture.authority, now: later)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .completionUnverified)
            }
            let notReady = try fixture.observation(0, state: .started, resource: fixture.replacement, sequence: 2, offset: 16)
            let premature = ClusterDisruptionCompletion(dispatch: dispatch, retiredResourceUUID: fixture.resources[0], replacement: notReady)
            XCTAssertThrowsError(try reopened.complete(premature, operation: fixture.operation, authority: fixture.authority, now: later)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .completionUnverified)
            }
            XCTAssertEqual(try reopened.unsettled(operation: fixture.operation, authority: fixture.authority, now: later), [.dispatched(dispatch)])
            let completed = ClusterDisruptionCompletion(dispatch: dispatch, retiredResourceUUID: fixture.resources[0], replacement: observed)
            try reopened.complete(completed, operation: fixture.operation, authority: fixture.authority, now: later)
            try reopened.complete(completed, operation: fixture.operation, authority: fixture.authority, now: later.addingTimeInterval(20))
            XCTAssertTrue(try reopened.unsettled(operation: fixture.operation, authority: fixture.authority, now: later).isEmpty)
            XCTAssertThrowsError(try reopened.requireUnsettledDispatch(dispatch, operation: fixture.operation, authority: fixture.authority, now: later)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .stalePermit)
            }
            let updated = [observed, fresh[1], fresh[2]]
            XCTAssertEqual(try fixture.reserve(1, observations: updated, offset: 16).target, fresh[1].fact.target)
        }
    }

    func testExpiredDuplicateWrongAssignmentAndWrongLeafObservationsNeverCount() throws {
        try withFixture { fixture in
            let observed = try fixture.observations()
            XCTAssertThrowsError(try fixture.reserve(0, observations: observed, offset: 16)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .invalidObservation)
            }
            XCTAssertThrowsError(try fixture.reserve(0, observations: [observed[0], observed[1], observed[1]])) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .invalidObservation)
            }
            let wrongBinding = ClusterDisruptionObservation(
                fact: observed[1].fact, assignment: observed[0].assignment, serverSHA256: observed[1].serverSHA256,
                receivedAtMilliseconds: observed[1].receivedAtMilliseconds
            )
            XCTAssertThrowsError(try fixture.reserve(0, observations: [observed[0], wrongBinding, observed[2]])) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .invalidObservation)
            }
            let wrongLeaf = ClusterDisruptionObservation(
                fact: observed[1].fact, assignment: observed[1].assignment, serverSHA256: observed[0].serverSHA256,
                receivedAtMilliseconds: observed[1].receivedAtMilliseconds
            )
            XCTAssertThrowsError(try fixture.reserve(0, observations: [observed[0], wrongLeaf, observed[2]]))
            let unpinned = ClusterDisruptionObservation(
                fact: observed[1].fact, assignment: observed[1].assignment, serverSHA256: nil,
                receivedAtMilliseconds: observed[1].receivedAtMilliseconds
            )
            XCTAssertThrowsError(try fixture.reserve(0, observations: [observed[0], unpinned, observed[2]])) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .invalidObservation)
            }
            XCTAssertTrue(try fixture.unsettled().isEmpty)
        }
    }

    func testCompletedDisruptionCountsOnlyTheExactFreshReplacement() throws {
        try withFixture { fixture in
            let initial = try fixture.observations()
            let first = try fixture.reserve(0, observations: initial)
            let dispatch = try fixture.dispatch(first, observations: initial)
            let replacement = try fixture.observation(0, resource: fixture.replacement, sequence: 2, offset: 1)
            let completion = ClusterDisruptionCompletion(
                dispatch: dispatch, retiredResourceUUID: fixture.resources[0], replacement: replacement
            )
            try fixture.repository.complete(
                completion, operation: fixture.operation, authority: fixture.authority, now: fixture.now.addingTimeInterval(1)
            )

            let peers = Array(try fixture.observations(offset: 1).dropFirst())
            let inadmissible = [
                initial[0],
                try fixture.observation(0, resource: fixture.resources[0], sequence: 3, offset: 1),
                try fixture.observation(0, resource: fixture.replacement, sequence: 1, offset: 1),
                try fixture.observation(0, resource: fixture.replacement, sequence: 2),
            ]
            for fact in inadmissible {
                XCTAssertThrowsError(try fixture.reserve(1, observations: [fact] + peers, offset: 1)) {
                    XCTAssertEqual($0 as? ClusterDisruptionPermitError, .budgetExhausted)
                }
            }
            let second = try fixture.reserve(1, observations: [replacement] + peers, offset: 1)
            XCTAssertEqual(second.target, peers[0].fact.target)
            let newResource = UUID()
            let now = fixture.now.addingTimeInterval(1)
            XCTAssertThrowsError(try fixture.repository.dispatch(
                second, operation: fixture.operation, authority: fixture.authority,
                replacing: fixture.resources[1], with: newResource, observations: [initial[0]] + peers, now: now
            )) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .budgetExhausted)
            }
            XCTAssertEqual(try fixture.repository.dispatch(
                second, operation: fixture.operation, authority: fixture.authority,
                replacing: fixture.resources[1], with: newResource, observations: [replacement] + peers, now: now
            ).replacementResourceUUID, newResource)
        }
    }

    func testTeardownAndRolloutCannotBothClaimTheSameAssignments() throws {
        try withFixture { fixture in
            let observations = try fixture.observations()
            let permit = try fixture.reserve(0, observations: observations)
            let previous = fixture.operation
            let schedule = try ClusterDownReplicaSchedule(projectUUID: previous.projectUUID, waves: [observations.map {
                try ClusterOwnershipPlacement(nodeUUID: $0.fact.target.nodeUUID, placementID: $0.fact.target.placementID, epoch: 1)
            }])
            let successors = try previous.assignments.mapValues {
                try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: $0.projectUUID, generation: $0.generation + 1,
                    fencingToken: UUID(), manifestSHA256: $0.manifestSHA256, placementMapSHA256: $0.placementMapSHA256,
                    nodePlanSHA256: $0.nodePlanSHA256)
            }
            let journal = ClusterInitialUpJournal(store: fixture.store)
            func teardown() throws {
                _ = try journal.beginTeardown(operation: UUID(), previous: previous, planSHA256: previous.planSHA256,
                    options: previous.options, assignments: successors, leaves: Dictionary(uniqueKeysWithValues: zip(fixture.nodes, fixture.leaves)),
                    schedule: schedule, authority: fixture.authority)
            }
            XCTAssertThrowsError(try teardown()) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertFalse(try journal.hasTeardown(project: previous.projectUUID))
            try fixture.repository.cancelReservation(permit, operation: previous, authority: fixture.authority, now: fixture.now)
            try teardown()
            XCTAssertThrowsError(try fixture.reserve(0, observations: observations)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .invalidScope)
            }
        }
    }

    func testApprovalReservesWholeWaveOrNothingAndReplaysTheExactDispatch() throws {
        try withFixture { fixture in
            let observed = try fixture.observations()
            let desired = try fixture.changedManifest()
            let oversized = try fixture.approval(for: [0, 1], desired: desired, observations: observed)
            let digest = try oversized.sha256()
            func authorize(_ approval: ClusterRollingUpdateApproval, expected: String) throws -> ClusterDisruptionPermitRepository.AuthorizedWave {
                try fixture.repository.authorizeWave(approval: approval, confirmation: expected, desiredManifest: desired,
                    operation: fixture.operation, authority: fixture.authority, observations: observed, now: fixture.now)
            }
            XCTAssertThrowsError(try authorize(oversized, expected: digest)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .budgetExhausted)
            }
            XCTAssertTrue(try fixture.unsettled().isEmpty)
            let approved = try fixture.approval(for: [0], desired: desired, observations: observed)
            XCTAssertThrowsError(try authorize(approved, expected: digest)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .invalidScope)
            }
            let confirmation = try approved.sha256()
            let activated = try authorize(approved, expected: confirmation)
            let dispatch = try XCTUnwrap(activated.dispatches.first)
            XCTAssertEqual(activated.targets.map(\.observation), [observed[0].fact])
            XCTAssertEqual(dispatch.previousResourceUUID, fixture.resources[0])
            XCTAssertEqual(dispatch.replacementResourceUUID, fixture.replacement)
            XCTAssertEqual(try fixture.unsettled(), [.dispatched(dispatch)])
            let reopened = ClusterDisruptionPermitRepository(store: SQLiteStateStore(configuration: fixture.store.configuration))
            XCTAssertEqual(try reopened.authorizeWave(approval: approved, confirmation: confirmation, desiredManifest: desired,
                operation: fixture.operation, authority: fixture.authority, observations: [], now: fixture.now.addingTimeInterval(18)), activated)
            let alternate = try fixture.approval(for: [2], desired: desired, observations: observed)
            XCTAssertThrowsError(try authorize(alternate, expected: alternate.sha256())) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .unresolvedPredecessor)
            }
            XCTAssertEqual(try fixture.unsettled(), [.dispatched(dispatch)])
        }
    }

    func testApprovalRechecksOperatorGenerationAndWorkerAdmissionBeforeDispatch() throws {
        try withFixture { fixture in
            let initial = try fixture.observations()
            let desired = try fixture.changedManifest()
            let wrongGeneration = try fixture.approval(for: [0], desired: desired, observations: initial, operatorGeneration: 2)
            XCTAssertThrowsError(try fixture.repository.authorizeWave(approval: wrongGeneration, confirmation: wrongGeneration.sha256(),
                desiredManifest: desired, operation: fixture.operation, authority: fixture.authority, observations: initial, now: fixture.now)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
            }
            let approval = try fixture.approval(for: [0], desired: desired, observations: initial)
            try fixture.store.withValidatedConnection { connection in
                try connection.run("UPDATE cluster_nodes SET cordoned = 1 WHERE node_uuid = ?",
                    bindings: [.text(fixture.nodes[0].uuidString.lowercased())])
            }
            XCTAssertThrowsError(try fixture.repository.authorizeWave(approval: approval, confirmation: approval.sha256(),
                desiredManifest: desired, operation: fixture.operation, authority: fixture.authority, observations: initial, now: fixture.now)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .invalidObservation)
            }
            XCTAssertTrue(try fixture.unsettled().isEmpty)
        }
    }

    func testMaxUnavailableRequiresTheExactReplacementBeforeTheNextConfirmedWave() throws {
        try withFixture(maxUnavailable: true) { fixture in
            let initial = try fixture.observations()
            let desired = try fixture.changedManifest()
            func authorize(_ index: Int, facts: [ClusterDisruptionObservation], at now: Date) throws
                -> ClusterDisruptionPermitRepository.AuthorizedWave
            {
                let approval = try fixture.approval(for: [index], desired: desired, observations: facts)
                return try fixture.repository.authorizeWave(approval: approval, confirmation: approval.sha256(), desiredManifest: desired,
                    operation: fixture.operation, authority: fixture.authority, observations: facts, now: now)
            }
            let first = try authorize(0, facts: initial, at: fixture.now)
            let dispatch = try XCTUnwrap(first.dispatches.first)
            let after = fixture.now.addingTimeInterval(1)
            let original = try fixture.observations(offset: 1)
            XCTAssertThrowsError(try authorize(1, facts: original, at: after)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .unresolvedPredecessor)
            }
            let replacement = try fixture.observation(0, resource: fixture.replacement, sequence: 2, offset: 1)
            try fixture.repository.complete(.init(dispatch: dispatch, retiredResourceUUID: fixture.resources[0], replacement: replacement),
                operation: fixture.operation, authority: fixture.authority, now: after)
            XCTAssertThrowsError(try authorize(1, facts: original, at: after)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .budgetExhausted)
            }
            let second = try authorize(1, facts: [replacement] + Array(original.dropFirst()), at: after)
            XCTAssertEqual(second.dispatches.map(\.previousResourceUUID), [fixture.resources[1]])
            XCTAssertEqual(try fixture.repository.unsettled(operation: fixture.operation, authority: fixture.authority, now: after),
                           second.dispatches.map(ClusterDisruptionPermitPhase.dispatched))
        }
    }

    private func withFixture(maxUnavailable: Bool = false, _ body: (Fixture) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-permits-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(Fixture(store: .init(path: directory.appendingPathComponent("state.sqlite").path), maxUnavailable: maxUnavailable))
    }

    private struct Fixture {
        let store: SQLiteStateStore
        let authority: ClusterWorkerRemovalAuthority
        let inputs: ClusterAssignmentRecoveryInputs
        let project = UUID()
        let nodes: [UUID]
        let resources = (0..<3).map { _ in UUID() }
        let replacement = UUID()
        let now = Date()
        let leaves = ["a", "b", "c"].map { String(repeating: $0, count: 64) }
        let operation: ClusterInitialUpJournal.Entry
        var repository: ClusterDisruptionPermitRepository { .init(store: store) }

        init(store: SQLiteStateStore, maxUnavailable: Bool) throws {
            self.store = store
            try store.migrate()
            let stamp = ISO8601DateFormatter().string(from: now)
            let code = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-rollout",
                codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
            try store.controlIdentities.bootstrap(.init(subjectID: "operator", userID: 501, codeIdentity: code,
                declaredBySubjectID: "operator", declaredAt: stamp, updatedAt: stamp))
            _ = try ClusterControlIdentityRepository(store: store).initialize(
                productVersion: HostwrightIdentity.version, hasPersistedCredentials: { false }, recover: { _, _ in nil },
                create: { cluster, node in
                    try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: Data([1, 2, 3]))
                }
            )
            authority = try XCTUnwrap(ClusterWorkerRemovalRepository(store: store).controlAuthority())
            nodes = [UUID(), UUID(), UUID()]
            let replicas = nodes.enumerated().map { index, node in
                """
                {"nodeUUID":"\(node.uuidString)","epoch":1,"serviceName":"web","replicaIndex":\(index)}
                """
            }.joined(separator: ",")
            inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: """
                version: 3
                project: demo
                services:
                  web:
                    image: local/web:v1
                    replicas: 3
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                    update:
                      strategy: rolling
                      maxSurge: 0
                      maxUnavailable: 2
                    scheduling:
                      disruption:
                        \(maxUnavailable ? "maxUnavailable: 1" : "minAvailable: 2")
                """, canonicalPlacementMapJSON: """
                {"projectUUID":"\(project.uuidString)","replicas":[\(replicas)]}
                """)
            let roster = ClusterNodeRepository(store: store)
            var pins: [UUID: ClusterNodeRepository.PlacementPin] = [:]
            for (index, node) in nodes.enumerated() {
                let report = try Self.enroll(node: node, index: index, leaf: leaves[index], now: now, authority: authority, store: store)
                let record = try XCTUnwrap(roster.load(nameOrUUID: node.uuidString))
                pins[node] = .init(name: record.name, metadataDigest: try XCTUnwrap(record.placementMetadataDigest()), report: report)
            }
            var assignments: [UUID: ClusterAssignmentBinding] = [:]
            for node in nodes {
                assignments[node] = try ClusterAssignmentBinding(
                    assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(),
                    manifestSHA256: inputs.manifestSHA256, placementMapSHA256: inputs.placementMapSHA256,
                    nodePlanSHA256: String(repeating: "d", count: 64)
                )
            }
            let journal = ClusterInitialUpJournal(store: store)
            let id = UUID()
            _ = try journal.begin(operation: id, project: project, planSHA256: String(repeating: "e", count: 64), inputs: inputs,
                options: .init(authority: authority, subject: "operator", timeoutSeconds: 20, parallelism: 1),
                assignments: assignments, placementPins: pins, authority: authority)
            for node in nodes {
                try journal.record(operation: id, project: project, node: node, outcome: .init(status: .executed), authority: authority)
            }
            operation = try XCTUnwrap(journal.load(project: project))
        }

        func changedManifest() throws -> String {
            let desired = try ManifestValidator.validated(inputs.canonicalManifest.replacingOccurrences(of: "local/web:v1", with: "local/web:v2"))
            return try ManifestCanonicalEncoder.encode(desired)
        }

        func approval(
            for indexes: [Int], desired: String, observations: [ClusterDisruptionObservation], operatorGeneration: Int = 1
        ) throws -> ClusterRollingUpdateApproval {
            let targets = try indexes.map { index in
                let observation = observations[index]
                return ClusterRollingUpdateApproval.Target(
                    placement: .init(serviceName: "web", replicaIndex: index, nodeUUID: nodes[index], epoch: 1),
                    assignment: observation.assignment, serverSHA256: try XCTUnwrap(observation.serverSHA256),
                    workerPlanSHA256: String(repeating: "7", count: 64), previousResourceUUID: resources[index],
                    replacementResourceUUID: index == 0 ? replacement : UUID()
                )
            }
            return try .init(operation: operation, authority: authority,
                desiredManifestSHA256: SHA256.hash(data: Data(desired.utf8)).map { String(format: "%02x", $0) }.joined(),
                subjectID: "operator", operatorGeneration: operatorGeneration, timeoutSeconds: 20, parallelism: targets.count, targets: targets)
        }

        func observations(degraded: Set<Int> = [], offset: Int64 = 0) throws -> [ClusterDisruptionObservation] {
            try nodes.indices.map { index in
                try observation(index, state: degraded.contains(index) ? .started : .ready,
                                resource: resources[index], offset: offset)
            }
        }

        func observation(
            _ index: Int, state: ClusterDependencyState = .ready, resource: UUID, sequence: Int64 = 1, offset: Int64 = 0
        ) throws -> ClusterDisruptionObservation {
            let node = nodes[index]
            let binding = try XCTUnwrap(operation.assignments[node])
            let placement = try XCTUnwrap(UUID(uuidString: ClusterOwnershipPlacement.identifier(
                projectUUID: project, service: "web", replicaIndex: index, nodeUUID: node, epoch: 1
            )))
            let target = try ClusterDependencyTarget(
                projectUUID: project, nodeUUID: node, placementID: placement, placementEpoch: 1, assignmentGeneration: binding.generation
            )
            let observed = Int64(now.timeIntervalSince1970 * 1_000) + offset * 1_000
            return ClusterDisruptionObservation(
                fact: .init(clusterOperationUUID: operation.operationUUID, target: target, sequence: sequence, state: state,
                            observedAtMilliseconds: observed, resourceUUID: resource, restartVerified: nil),
                assignment: binding, serverSHA256: leaves[index], receivedAtMilliseconds: observed
            )
        }

        func reserve(
            _ index: Int, id: UUID = UUID(), observations: [ClusterDisruptionObservation], offset: TimeInterval = 0
        ) throws -> ClusterDisruptionPermit {
            let target = try observation(index, resource: resources[index]).fact.target
            return try repository.reserve(id: id, target: target, operation: operation, authority: authority,
                                          observations: observations, now: now.addingTimeInterval(offset))
        }

        func dispatch(_ permit: ClusterDisruptionPermit, observations: [ClusterDisruptionObservation]) throws -> ClusterDisruptionDispatch {
            try repository.dispatch(permit, operation: operation, authority: authority, replacing: resources[0], with: replacement,
                                    observations: observations, now: now)
        }

        func unsettled() throws -> [ClusterDisruptionPermitPhase] {
            try repository.unsettled(operation: operation, authority: authority, now: now)
        }

        private static func enroll(
            node: UUID, index: Int, leaf: String, now: Date, authority: ClusterWorkerRemovalAuthority, store: SQLiteStateStore
        ) throws -> ClusterNodeCapacityReport {
            let stamp = Int64(now.timeIntervalSince1970 * 1_000)
            try store.withValidatedConnection { connection in
                try connection.run("""
                    INSERT INTO cluster_nodes (node_uuid, name, role, condition, versions_json, address, certificate_generation,
                        leaf_expires_at_ms, server_certificate_sha256, client_certificate_sha256)
                    VALUES (?, ?, 'worker', 'Unknown', '{}', ?, 1, ?, ?, ?)
                    """, bindings: [
                        .text(node.uuidString.lowercased()), .text("worker-\(index)"), .text("192.0.2.\(index + 10):4431"),
                        .int64(stamp + 60_000), .text(leaf), .text(String(repeating: "f", count: 64))
                    ])
            }
            let observedAt = ISO8601DateFormatter().string(from: now)
            let capacity = try SchedulerNodeCapacitySnapshot(
                nodeID: node, capacity: ResourceVector(["cpu": 8, "memory": 4_294_967_296]), generation: 1, observedAt: observedAt
            )
            let pressure = try SchedulerHostPressureRecord(
                nodeID: node, posture: SchedulerHostPosture(), generation: 1, observedAt: observedAt, evidenceDigest: String(repeating: "a", count: 64),
                policyState: SchedulerHostPressurePolicyState(
                    version: SchedulerHostPressurePolicyState.currentVersion, reasonCodes: [.allowed],
                    nextHysteresisState: SchedulerHostPressureHysteresisState(
                        posture: .allowed, consecutiveClearObservations: 0, version: SchedulerHostPressurePolicyState.currentVersion
                    )
                )
            )
            let report = try ClusterNodeCapacityReport(capacity: capacity, pressure: pressure,
                                                       productVersion: HostwrightIdentity.version)
            try ClusterNodeRepository(store: store).recordWorkerReport(
                report, authenticatedWorker: .init(clusterUUID: authority.clusterUUID, nodeUUID: node, certificateGeneration: 1,
                                                    authoritySHA256: authority.authoritySHA256, presentedLeaf: .server(leaf)),
                authority: authority, now: now
            )
            return report
        }
    }
}
