import Foundation
import HostwrightCore
import HostwrightManifest
import XCTest
@testable import HostwrightState

extension HostwrightStateTests {
    func testClusterDependencyFactsSequenceLocalObservationsAcrossReopen() throws {
        try withTemporaryStore { store, database in
            let fixture = try DependencyFactsFixture()
            try fixture.prepare(store)
            let assignment = fixture.assignment
            let authority = try fixture.sessionAuthority()
            let target = try DependencyFactsFixture.makeTarget(
                project: assignment.binding.projectUUID, node: fixture.worker, service: "app", epoch: 2,
                generation: assignment.binding.generation
            )
            let facts = ClusterDependencyFactRepository(store: store)
            let initial = try facts.recordLocal(
                target: target, state: .ready, resourceUUID: fixture.resource,
                assignment: assignment, observedAt: fixture.time(), now: fixture.time(), authority: authority
            )
            XCTAssertEqual(initial.sequence, 1)
            XCTAssertEqual(initial.clusterOperationUUID, assignment.clusterOperationUUID)

            let reopened = ClusterDependencyFactRepository(store: SQLiteStateStore(path: database.path))
            XCTAssertThrowsError(try reopened.recordLocal(
                target: target, state: .ready, resourceUUID: fixture.resource,
                assignment: assignment, observedAt: fixture.time(-1_000), now: fixture.time(), authority: authority
            )) { XCTAssertEqual($0 as? ClusterDependencyFactError, .staleObservation) }
            XCTAssertThrowsError(try reopened.recordLocal(
                target: fixture.target, state: .ready, resourceUUID: fixture.resource,
                assignment: assignment, observedAt: fixture.time(), now: fixture.time(), authority: authority
            )) { XCTAssertEqual($0 as? ClusterDependencyFactError, .unauthorizedSource) }
            let unavailable = try reopened.recordLocal(
                target: target, state: .unavailable, resourceUUID: nil,
                assignment: assignment, observedAt: fixture.time(1_000), now: fixture.time(1_000), authority: authority
            )
            XCTAssertEqual(unavailable.sequence, initial.sequence + 1)
            XCTAssertEqual(unavailable.state, .unavailable)

            try fixture.persist(fixture.successor(), store: store)
            XCTAssertThrowsError(try reopened.recordLocal(
                target: target, state: .ready, resourceUUID: fixture.resource,
                assignment: assignment, observedAt: fixture.time(2_000), now: fixture.time(2_000), authority: authority
            )) { XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment) }
        }
    }

    func testClusterDependencyFactsKeepNewerUnavailabilityAfterReopen() throws {
        try withTemporaryStore { store, database in
            let fixture = try DependencyFactsFixture()
            try fixture.prepare(store)
            let scope = try fixture.scope()
            let facts = ClusterDependencyFactRepository(store: store)
            let first = fixture.fact(sequence: 1, state: .ready)
            try facts.receiveFromControl([first], scope: scope, now: fixture.time())
            XCTAssertEqual(try facts.freshFact(target: fixture.target, scope: scope, now: fixture.time()), first)

            let unhealthy = fixture.fact(sequence: 3, state: .unavailable, offset: 1_000)
            try facts.receiveFromControl([unhealthy], scope: scope, now: fixture.time(1_000))

            let reopened = ClusterDependencyFactRepository(store: SQLiteStateStore(path: database.path))
            let delayed = fixture.fact(sequence: 2, state: .ready, offset: 1_200)
            let olderObservation = fixture.fact(sequence: 4, state: .ready, offset: 500)
            try reopened.receiveFromControl([delayed], scope: scope, now: fixture.time(1_200))
            try reopened.receiveFromControl([olderObservation], scope: scope, now: fixture.time(1_500))
            let retained = try reopened.freshFact(target: fixture.target, scope: scope, now: fixture.time(1_500))
            XCTAssertEqual(retained, unhealthy)
            XCTAssertFalse(retained?.state.satisfies(.ready) ?? false)

            let verified = fixture.fact(sequence: 4, state: .ready, offset: 2_000)
            try reopened.receiveFromControl([verified], scope: scope, now: fixture.time(2_000))
            XCTAssertEqual(try reopened.freshFact(target: fixture.target, scope: scope, now: fixture.time(2_000)), verified)
        }
    }

    func testClusterDependencyFactsExpireDuringDisconnectionAndRejectFutureClockSkew() throws {
        try withTemporaryStore { store, _ in
            let fixture = try DependencyFactsFixture()
            try fixture.prepare(store)
            let scope = try fixture.scope()
            let facts = ClusterDependencyFactRepository(store: store)
            let ready = fixture.fact(sequence: 1, state: .ready, offset: 2_000)
            try facts.receiveFromControl([ready], scope: scope, now: fixture.time())
            try facts.receiveFromControl([ready], scope: scope, now: fixture.time(14_000))
            XCTAssertEqual(try facts.freshFact(target: fixture.target, scope: scope, now: fixture.time(15_000)), ready)
            XCTAssertNil(try facts.freshFact(target: fixture.target, scope: scope, now: fixture.time(16_000)))
            XCTAssertNil(try facts.freshFact(target: fixture.target, scope: scope, now: fixture.time(-1)))

            let future = fixture.fact(sequence: 8, state: .ready, offset: 19_001)
            XCTAssertThrowsError(try facts.receiveFromControl([future], scope: scope, now: fixture.time(17_000))) {
                XCTAssertEqual($0 as? ClusterDependencyFactError, .invalidFact)
            }
            let current = fixture.fact(sequence: 2, state: .started, offset: 17_000)
            try facts.receiveFromControl([current], scope: scope, now: fixture.time(17_000))
            XCTAssertEqual(try facts.freshFact(target: fixture.target, scope: scope, now: fixture.time(17_000)), current)
            XCTAssertNil(try facts.freshFact(target: fixture.target, scope: scope, now: fixture.time(33_000)))
        }
    }

    func testClusterDependencyFactsRejectConflictingReplayAtomically() throws {
        try withTemporaryStore { store, _ in
            let fixture = try DependencyFactsFixture()
            try fixture.prepare(store)
            let scope = try fixture.scope()
            let facts = ClusterDependencyFactRepository(store: store)
            let original = fixture.fact(sequence: 1, state: .ready)
            try facts.receiveFromControl([original], scope: scope, now: fixture.time())

            let conflicting = fixture.fact(sequence: 1, state: .unavailable)
            let other = fixture.fact(sequence: 1, state: .ready, target: fixture.secondTarget)
            XCTAssertThrowsError(try facts.receiveFromControl([other, conflicting], scope: scope, now: fixture.time(1_000))) {
                XCTAssertEqual($0 as? ClusterDependencyFactError, .conflictingReplay)
            }
            XCTAssertNil(try facts.freshFact(target: fixture.secondTarget, scope: scope, now: fixture.time(1_000)))
            XCTAssertEqual(try facts.freshFact(target: fixture.target, scope: scope, now: fixture.time(1_000)), original)
        }
    }

    func testClusterDependencyFactsRequireCurrentExactAssignmentAndCommittedTarget() throws {
        try withTemporaryStore { store, _ in
            let fixture = try DependencyFactsFixture()
            try fixture.prepare(store)
            let facts = ClusterDependencyFactRepository(store: store)
            let scope = try fixture.scope()
            let ready = fixture.fact(sequence: 1, state: .ready)
            try facts.receiveFromControl([ready], scope: scope, now: fixture.time())

            let wrongOperation = fixture.fact(sequence: 2, state: .unavailable, operation: UUID())
            XCTAssertThrowsError(try facts.receiveFromControl([wrongOperation], scope: scope, now: fixture.time())) {
                XCTAssertEqual($0 as? ClusterDependencyFactError, .unauthorizedSource)
            }
            let target = fixture.target
            let wrongGeneration = try ClusterDependencyTarget(
                projectUUID: target.projectUUID, nodeUUID: target.nodeUUID, placementID: target.placementID,
                placementEpoch: target.placementEpoch, assignmentGeneration: target.assignmentGeneration + 1
            )
            XCTAssertThrowsError(try facts.receiveFromControl(
                [fixture.fact(sequence: 2, state: .ready, target: wrongGeneration)], scope: scope, now: fixture.time()
            )) {
                XCTAssertEqual($0 as? ClusterDependencyFactError, .unauthorizedSource)
            }
            XCTAssertThrowsError(try ClusterDependencyFactScope(
                assignment: fixture.assignment, targets: [target, wrongGeneration]
            )) {
                XCTAssertEqual($0 as? ClusterDependencyFactError, .unauthorizedSource)
            }
            let wrongEpoch = try ClusterDependencyTarget(
                projectUUID: target.projectUUID, nodeUUID: target.nodeUUID, placementID: target.placementID,
                placementEpoch: target.placementEpoch + 1, assignmentGeneration: target.assignmentGeneration
            )
            XCTAssertThrowsError(try ClusterDependencyFactScope(assignment: fixture.assignment, targets: [wrongEpoch])) {
                XCTAssertEqual($0 as? ClusterDependencyFactError, .unauthorizedSource)
            }
            let saved = fixture.assignment.binding
            let wrongFence = try ClusterAssignmentBinding(
                assignmentUUID: saved.assignmentUUID, projectUUID: saved.projectUUID, generation: saved.generation, fencingToken: UUID(),
                manifestSHA256: saved.manifestSHA256, placementMapSHA256: saved.placementMapSHA256, nodePlanSHA256: saved.nodePlanSHA256
            )
            let stale = ClusterAcceptedAssignment(
                binding: wrongFence, inputs: fixture.assignment.inputs, nodeUUID: fixture.worker, controlNodeUUID: fixture.control,
                clusterOperationUUID: fixture.assignment.clusterOperationUUID
            )
            XCTAssertThrowsError(try facts.receiveFromControl([ready], scope: fixture.scope(for: stale), now: fixture.time())) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }

            let successor = try fixture.successor()
            try fixture.persist(successor, store: store)
            XCTAssertThrowsError(try facts.receiveFromControl([ready], scope: scope, now: fixture.time())) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertThrowsError(try facts.freshFact(target: target, scope: scope, now: fixture.time())) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            let nextScope = try fixture.scope(for: successor)
            XCTAssertNil(try facts.freshFact(target: target, scope: nextScope, now: fixture.time()))
            let next = fixture.fact(sequence: 2, state: .ready, operation: successor.clusterOperationUUID)
            try facts.receiveFromControl([next], scope: nextScope, now: fixture.time())
            XCTAssertEqual(try facts.freshFact(target: target, scope: nextScope, now: fixture.time()), next)

            try fixture.beginReset(store)
            XCTAssertThrowsError(try facts.freshFact(target: target, scope: nextScope, now: fixture.time())) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
        }
    }
}

struct DependencyFactsFixture {
    let cluster = UUID()
    let worker = UUID()
    let control = UUID()
    let resource = UUID()
    let authority = String(repeating: "a", count: 64)
    let nowMilliseconds: Int64 = 1_800_000_000_000
    let assignment: ClusterAcceptedAssignment
    let target: ClusterDependencyTarget
    let secondTarget: ClusterDependencyTarget

    init(manifest suppliedManifest: String? = nil) throws {
        let project = UUID()
        let manifest = try ManifestCanonicalEncoder.encode(ManifestValidator.validated(suppliedManifest ?? """
            version: 3
            project: example
            services:
              app:
                image: local/app:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                dependsOn:
                  db: ready
                  queue: ready
              db:
                image: local/db:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
              queue:
                image: local/queue:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """))
        let map = """
            {"projectUUID":"\(project.uuidString)","replicas":[            {"epoch":2,"nodeUUID":"\(worker.uuidString)","replicaIndex":0,"serviceName":"app"},            {"epoch":4,"nodeUUID":"\(control.uuidString)","replicaIndex":0,"serviceName":"db"},            {"epoch":5,"nodeUUID":"\(control.uuidString)","replicaIndex":0,"serviceName":"queue"}]}
            """
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: manifest, canonicalPlacementMapJSON: map)
        let binding = try ClusterAssignmentBinding(
            assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(),
            manifestSHA256: inputs.manifestSHA256, placementMapSHA256: inputs.placementMapSHA256,
            nodePlanSHA256: String(repeating: "b", count: 64)
        )
        assignment = ClusterAcceptedAssignment(
            binding: binding, inputs: inputs, nodeUUID: worker, controlNodeUUID: control, clusterOperationUUID: UUID()
        )
        target = try Self.makeTarget(project: project, node: control, service: "db", epoch: 4)
        secondTarget = try Self.makeTarget(project: project, node: control, service: "queue", epoch: 5)
    }

    func time(_ offset: Int64 = 0) -> Date {
        Date(timeIntervalSince1970: Double(nowMilliseconds + offset) / 1_000)
    }

    func fact(
        sequence: Int64, state: ClusterDependencyState, offset: Int64 = 0,
        target: ClusterDependencyTarget? = nil, operation: UUID? = nil
    ) -> ClusterDependencyFact {
        ClusterDependencyFact(
            clusterOperationUUID: operation ?? assignment.clusterOperationUUID, target: target ?? self.target, sequence: sequence,
            state: state, observedAtMilliseconds: nowMilliseconds + offset, resourceUUID: state == .unavailable ? nil : resource,
            restartVerified: nil
        )
    }

    func scope(for assignment: ClusterAcceptedAssignment? = nil) throws -> ClusterDependencyFactScope {
        try ClusterDependencyFactScope(assignment: assignment ?? self.assignment, targets: [target, secondTarget])
    }

    func prepare(_ store: SQLiteStateStore) throws {
        try store.migrate()
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try connection.run(
                    """
                    INSERT INTO cluster_membership (
                        singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256, certificate_generation, membership_epoch
                    ) VALUES (1, ?, ?, ?, ?, 1, 1)
                    """,
                    bindings: [.text(cluster.uuidString.lowercased()), .text(worker.uuidString.lowercased()),
                               .text(control.uuidString.lowercased()), .text(authority)]
                )
            }
        }
        try persist(assignment, store: store)
    }

    func successor() throws -> ClusterAcceptedAssignment {
        let prior = assignment.binding
        let binding = try ClusterAssignmentBinding(
            assignmentUUID: UUID(), projectUUID: prior.projectUUID, generation: prior.generation + 1, fencingToken: UUID(),
            manifestSHA256: prior.manifestSHA256, placementMapSHA256: prior.placementMapSHA256, nodePlanSHA256: prior.nodePlanSHA256
        )
        return ClusterAcceptedAssignment(
            binding: binding, inputs: assignment.inputs, nodeUUID: worker, controlNodeUUID: control, clusterOperationUUID: UUID()
        )
    }

    func sessionAuthority() throws -> ClusterWorkerAssignmentAuthority {
        try ClusterWorkerAssignmentAuthority(
            clusterUUID: cluster, nodeUUID: worker, controlNodeUUID: control, caSHA256: authority,
            certificateGeneration: 1, membershipEpoch: 1, controlRelease: HostwrightIdentity.version,
            expiresAt: Date().addingTimeInterval(120)
        )
    }

    func persist(_ accepted: ClusterAcceptedAssignment, store: SQLiteStateStore) throws {
        let admission = try ClusterWorkerAssignmentJournal(store: store).accept(
            accepted.binding, inputs: accepted.inputs, operationUUID: accepted.clusterOperationUUID, authority: sessionAuthority()
        )
        XCTAssertEqual(admission, .accepted)
    }

    func beginReset(_ store: SQLiteStateStore) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try connection.run(
                    """
                    INSERT INTO cluster_worker_reset (singleton, reset_uuid, cluster_uuid, node_uuid, plan_sha256)
                    VALUES (1, ?, ?, ?, ?)
                    """,
                    bindings: [.text(UUID().uuidString.lowercased()), .text(cluster.uuidString.lowercased()),
                               .text(worker.uuidString.lowercased()), .text(authority)]
                )
            }
        }
    }

    fileprivate static func makeTarget(
        project: UUID, node: UUID, service: String, epoch: Int64, generation: Int64 = 6
    ) throws -> ClusterDependencyTarget {
        let placement = try XCTUnwrap(UUID(uuidString: ClusterOwnershipPlacement.identifier(
            projectUUID: project, service: service, replicaIndex: 0, nodeUUID: node, epoch: epoch
        )))
        return try ClusterDependencyTarget(
            projectUUID: project, nodeUUID: node, placementID: placement, placementEpoch: epoch, assignmentGeneration: generation
        )
    }
}
