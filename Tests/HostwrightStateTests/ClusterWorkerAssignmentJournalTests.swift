import Foundation
import HostwrightCore
import HostwrightObservability
@testable import HostwrightState
import XCTest

extension HostwrightStateTests {
    func testWorkerExecuteFenceInvokesOnlyTheExactCurrentOperation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-assignment-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteStateStore(path: directory.appendingPathComponent("state.sqlite").path)
        let member = AssignmentMember()
        try member.install(in: store)
        let authority = try member.authority()
        let assignment = try member.assignment(project: UUID(), generation: 1)
        let operation = UUID()
        let journal = ClusterWorkerAssignmentJournal(store: store)
        XCTAssertEqual(try journal.accept(
            assignment.binding, inputs: assignment.inputs, operationUUID: operation, authority: authority
        ), .accepted)
        let returned = try await journal.withCurrent(assignment.binding, operationUUID: operation, authority: authority) {
            $0.binding
        }
        XCTAssertEqual(returned, assignment.binding)
        do {
            try await journal.withCurrent(assignment.binding, operationUUID: UUID(), authority: authority) { _ in
                XCTFail("An unconfirmed operation must never reach the executor")
            }
            XCTFail("A mismatched operation must fail")
        } catch {
            XCTAssertEqual(error as? ClusterAssignmentStateError, .staleAssignment)
        }
    }

    func testWorkerReconciliationEnumeratesOnlyCurrentProjectsAndFencesSupersededIntent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-reconcile-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteStateStore(path: directory.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        let former = AssignmentMember()
        let member = AssignmentMember()
        let journal = ClusterWorkerAssignmentJournal(store: store)
        let pageSize = ClusterWorkerAssignmentJournal.maximumProjectPageSize
        let projects = try (0...pageSize + 1).map { index in
            try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-" + String(format: "%012x", index)))
        }
        XCTAssertEqual(try journal.currentProjects(), [])
        try former.install(in: store)
        let historical = try former.assignment(project: projects[0], generation: 42)
        XCTAssertEqual(try journal.accept(
            historical.binding, inputs: historical.inputs, operationUUID: UUID(), authority: former.authority()
        ), .accepted)

        try member.install(in: store)
        let authority = try member.authority()
        for project in projects.dropFirst() {
            let assignment = try member.assignment(project: project, generation: 1)
            XCTAssertEqual(try journal.accept(
                assignment.binding, inputs: assignment.inputs, operationUUID: UUID(), authority: authority
            ), .accepted)
        }
        let reopened = ClusterWorkerAssignmentJournal(store: SQLiteStateStore(configuration: store.configuration))
        let firstPage = Array(projects[1...pageSize])
        let finalProject = try XCTUnwrap(projects.last)
        XCTAssertEqual(try reopened.currentProjects(), firstPage)
        XCTAssertEqual(try reopened.currentProjects(after: projects[pageSize]), [finalProject])
        XCTAssertEqual(try reopened.currentProjects(after: finalProject), [])

        let first = try XCTUnwrap(reopened.current(project: projects[1]))
        let retained = try await reopened.withPersistedCurrent(first) { $0.binding }
        XCTAssertEqual(retained, first.binding)
        let successor = try member.assignment(project: projects[1], generation: 2)
        XCTAssertEqual(try journal.accept(
            successor.binding, inputs: successor.inputs, operationUUID: UUID(), authority: authority
        ), .accepted)
        XCTAssertEqual(try reopened.currentProjects(), firstPage)
        do {
            try await reopened.withPersistedCurrent(first) { _ in
                XCTFail("A superseded assignment reached the reconciler")
            }
            XCTFail("Recovery must refuse a superseded assignment")
        } catch {
            XCTAssertEqual(error as? ClusterAssignmentStateError, .staleAssignment)
        }
    }

    func testWorkerRecoveryContinuesPastASupersededPageBoundaryAfterReopen() throws {
        try withTemporaryStore { store, _ in
            let member = AssignmentMember()
            try member.install(in: store)
            let authority = try member.authority()
            let journal = ClusterWorkerAssignmentJournal(store: store)
            let pageSize = ClusterWorkerAssignmentJournal.maximumProjectPageSize
            let projects = try (1...(pageSize + 2)).map { number in
                try XCTUnwrap(UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", number)))
            }
            let bindings = try projects.map { project in
                let assignment = try member.assignment(project: project, generation: 1)
                XCTAssertEqual(try journal.accept(
                    assignment.binding, inputs: assignment.inputs, operationUUID: UUID(), authority: authority
                ), .accepted)
                return assignment.binding
            }
            let firstPage = try journal.currentProjects()
            XCTAssertEqual(firstPage, Array(projects.prefix(pageSize)))
            let cursor = try XCTUnwrap(firstPage.last)

            for project in [cursor, projects[pageSize]] {
                let assignment = try member.assignment(project: project, generation: 2)
                XCTAssertEqual(try journal.accept(
                    assignment.binding, inputs: assignment.inputs, operationUUID: UUID(), authority: authority
                ), .accepted)
            }

            let reopened = ClusterWorkerAssignmentJournal(store: SQLiteStateStore(configuration: store.configuration))
            let secondPage = try reopened.currentProjects(after: cursor)
            XCTAssertEqual(secondPage, Array(projects.dropFirst(pageSize)))
            XCTAssertEqual(Set(firstPage + secondPage).count, projects.count)
            XCTAssertTrue(try reopened.currentProjects(after: XCTUnwrap(secondPage.last)).isEmpty)
            XCTAssertEqual(try reopened.current(project: cursor)?.binding.generation, 2)
            XCTAssertEqual(try reopened.current(project: projects[pageSize])?.binding.generation, 2)
            let last = try XCTUnwrap(bindings.last)
            XCTAssertEqual(try reopened.current(project: last.projectUUID)?.binding, last)
        }
    }

    func testWorkerAssignmentJournalFencesGenerationAndExactReplayAcrossReopen() throws {
        try withTemporaryStore { store, database in
            let scope = AssignmentMember()
            try scope.install(in: store)
            let authority = try scope.authority()
            let project = UUID()
            let first = try scope.assignment(project: project, generation: 1)
            let operation = UUID()
            let journal = ClusterWorkerAssignmentJournal(store: store)
            XCTAssertEqual(try journal.accept(first.binding, inputs: first.inputs, operationUUID: operation, authority: authority), .accepted)

            let reopened = ClusterWorkerAssignmentJournal(store: SQLiteStateStore(path: database.path))
            XCTAssertEqual(try reopened.accept(first.binding, inputs: first.inputs, operationUUID: operation, authority: authority), .replayed)
            XCTAssertThrowsError(try reopened.accept(first.binding, inputs: first.inputs, operationUUID: UUID(), authority: authority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay)
            }
            let competing = try scope.assignment(project: project, generation: 1)
            XCTAssertThrowsError(try reopened.accept(competing.binding, inputs: competing.inputs, operationUUID: operation, authority: authority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay)
            }
            let successor = try scope.assignment(project: project, generation: 2)
            XCTAssertThrowsError(try reopened.accept(successor.binding, inputs: successor.inputs, operationUUID: operation, authority: authority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay)
            }
            XCTAssertEqual(try reopened.current(project: project)?.binding, first.binding)
            let successorOperation = UUID()
            XCTAssertEqual(try reopened.accept(
                successor.binding, inputs: successor.inputs, operationUUID: successorOperation, authority: authority
            ), .accepted)
            let third = try scope.assignment(project: project, generation: 3)
            XCTAssertThrowsError(try reopened.accept(third.binding, inputs: third.inputs, operationUUID: operation, authority: authority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay)
            }
            XCTAssertThrowsError(try reopened.accept(first.binding, inputs: first.inputs, operationUUID: operation, authority: authority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertEqual(try reopened.current(project: project)?.binding, successor.binding)

            let events = try SQLiteStateStore(path: database.path).events.streamPage(after: nil).events
            XCTAssertEqual(events.map(\.event.type), Array(repeating: ClusterEventKind.assignmentAccepted.rawValue, count: 2))
            let records = try events.map { try XCTUnwrap(ClusterEventPayload.decode($0.event)) }
            XCTAssertEqual(records.map(\.clusterOperationUUID), [operation, successorOperation])
            XCTAssertEqual(records.map(\.nodeUUID), [scope.worker, scope.worker])
        }
    }

    func testAssignmentCommitRollsBackFenceAndAcceptanceEventWhenHandoffCloses() throws {
        enum Closed: Error { case handoff }
        try withTemporaryStore { store, database in
            let member = AssignmentMember()
            try member.install(in: store)
            let authority = try member.authority()
            let project = UUID()
            let first = try member.assignment(project: project, generation: 1)
            let next = try member.assignment(project: project, generation: 2)
            let operation = UUID()
            let journal = ClusterWorkerAssignmentJournal(store: store)
            XCTAssertEqual(try journal.accept(first.binding, inputs: first.inputs, operationUUID: UUID(), authority: authority), .accepted)
            let acceptedEvents = try store.events.loadAll()

            XCTAssertThrowsError(try journal.accept(
                next.binding, inputs: next.inputs, operationUUID: operation, authority: authority,
                requireLiveSession: {
                    XCTAssertEqual(try journal.current(project: project)?.binding, first.binding)
                    throw Closed.handoff
                }
            )) { XCTAssertEqual($0 as? Closed, .handoff) }
            let reopened = ClusterWorkerAssignmentJournal(store: SQLiteStateStore(path: database.path))
            XCTAssertEqual(try reopened.current(project: project)?.binding, first.binding)
            XCTAssertEqual(try store.events.loadAll(), acceptedEvents)

            XCTAssertEqual(try reopened.accept(next.binding, inputs: next.inputs, operationUUID: operation, authority: authority), .accepted)
            let committedEvents = try store.events.loadAll()
            XCTAssertEqual(committedEvents.count, acceptedEvents.count + 1)
            XCTAssertThrowsError(try reopened.accept(
                next.binding, inputs: next.inputs, operationUUID: operation, authority: authority,
                requireLiveSession: { throw Closed.handoff }
            )) { XCTAssertEqual($0 as? Closed, .handoff) }
            XCTAssertEqual(try reopened.accept(next.binding, inputs: next.inputs, operationUUID: operation, authority: authority), .replayed)
            XCTAssertEqual(try store.events.loadAll(), committedEvents)

            let newProject = UUID()
            let uncommitted = try member.assignment(project: newProject, generation: 1)
            let newOperation = UUID()
            XCTAssertThrowsError(try reopened.accept(
                uncommitted.binding, inputs: uncommitted.inputs, operationUUID: newOperation, authority: authority,
                requireLiveSession: {
                    XCTAssertEqual(try journal.currentProjects(), [project])
                    throw Closed.handoff
                }
            )) { XCTAssertEqual($0 as? Closed, .handoff) }
            XCTAssertEqual(try journal.currentProjects(), [project])
            XCTAssertNil(try journal.current(project: newProject))
            XCTAssertEqual(try store.events.loadAll(), committedEvents)

            XCTAssertEqual(try reopened.accept(
                uncommitted.binding, inputs: uncommitted.inputs, operationUUID: newOperation, authority: authority
            ), .accepted)
            XCTAssertEqual(Set(try journal.currentProjects()), [project, newProject])
            XCTAssertEqual(try journal.current(project: newProject)?.clusterOperationUUID, newOperation)
            XCTAssertEqual(try store.events.loadAll().count, committedEvents.count + 1)
        }
    }

    func testWorkerAssignmentJournalStartsSameProjectAtNewAuthorityAndRefusesOldSession() throws {
        try withTemporaryStore { store, _ in
            let former = AssignmentMember()
            let replacement = AssignmentMember()
            let project = UUID()
            try former.install(in: store)
            let oldAuthority = try former.authority()
            let high = try former.assignment(project: project, generation: 41)
            let operation = UUID()
            let journal = ClusterWorkerAssignmentJournal(store: store)
            XCTAssertEqual(try journal.accept(high.binding, inputs: high.inputs, operationUUID: operation, authority: oldAuthority), .accepted)

            try replacement.install(in: store)
            XCTAssertNil(try journal.current(project: project))
            XCTAssertThrowsError(try journal.accept(high.binding, inputs: high.inputs, operationUUID: operation, authority: oldAuthority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
            }
            let first = try replacement.assignment(project: project, generation: 1)
            XCTAssertEqual(try journal.accept(
                first.binding, inputs: first.inputs, operationUUID: UUID(), authority: replacement.authority()
            ), .accepted)
            XCTAssertEqual(try journal.current(project: project)?.binding, first.binding)
        }
    }

    func testWorkerAssignmentJournalRefusesOperationReuseForAnotherProjectAfterReopen() throws {
        try withTemporaryStore { store, _ in
            let member = AssignmentMember()
            try member.install(in: store)
            let authority = try member.authority()
            let original = try member.assignment(project: UUID(), generation: 1)
            let other = try member.assignment(project: UUID(), generation: 1)
            let operation = UUID()
            let journal = ClusterWorkerAssignmentJournal(store: store)
            XCTAssertEqual(try journal.accept(
                original.binding, inputs: original.inputs, operationUUID: operation, authority: authority
            ), .accepted)

            let reopenedStore = SQLiteStateStore(configuration: store.configuration)
            let reopened = ClusterWorkerAssignmentJournal(store: reopenedStore)
            let before = try reopenedStore.events.loadAll()
            let offer = try ClusterAssignmentOffer(
                assignmentUUID: other.binding.assignmentUUID, projectUUID: other.binding.projectUUID,
                generation: other.binding.generation, fencingToken: other.binding.fencingToken, inputs: other.inputs
            )
            XCTAssertThrowsError(try reopened.preview(offer, operationUUID: operation, authority: authority) { _ in
                XCTFail("Reusing another project's operation must not reach the planner")
            }) { XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay) }
            XCTAssertThrowsError(try reopened.accept(
                other.binding, inputs: other.inputs, operationUUID: operation, authority: authority
            )) { XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay) }
            XCTAssertNil(try reopened.current(project: other.binding.projectUUID))
            XCTAssertEqual(try reopenedStore.events.loadAll(), before)

            XCTAssertEqual(try reopened.accept(
                original.binding, inputs: original.inputs, operationUUID: operation, authority: authority
            ), .replayed)
            XCTAssertEqual(try reopenedStore.events.loadAll(), before)
            let distinctOperation = UUID()
            XCTAssertEqual(try reopened.preview(offer, operationUUID: distinctOperation, authority: authority) {
                $0.operationUUID
            }, distinctOperation)
            XCTAssertEqual(try reopened.accept(
                other.binding, inputs: other.inputs, operationUUID: distinctOperation, authority: authority
            ), .accepted)
        }
    }

    func testWorkerAssignmentJournalCurrentReadFencesOnlyTheActiveCluster() throws {
        try withTemporaryStore { store, _ in
            let former = AssignmentMember()
            let current = AssignmentMember()
            let project = UUID()
            let journal = ClusterWorkerAssignmentJournal(store: store)

            func removeRecoveryInputs(for binding: ClusterAssignmentBinding) throws {
                try store.withValidatedConnection { connection in
                    try connection.run(
                        "DELETE FROM cluster_assignment_recovery_inputs WHERE assignment_uuid = ?",
                        bindings: [.text(binding.assignmentUUID.uuidString.lowercased())]
                    )
                }
            }

            try former.install(in: store)
            let history = try former.assignment(project: project, generation: 41)
            XCTAssertEqual(try journal.accept(
                history.binding, inputs: history.inputs, operationUUID: UUID(), authority: former.authority()
            ), .accepted)
            try removeRecoveryInputs(for: history.binding)

            try current.install(in: store)
            let first = try current.assignment(project: project, generation: 1)
            XCTAssertEqual(try journal.accept(
                first.binding, inputs: first.inputs, operationUUID: UUID(), authority: current.authority()
            ), .accepted)
            let accepted = try XCTUnwrap(journal.current(project: project))
            XCTAssertEqual(accepted.binding, first.binding)

            let successor = try current.assignment(project: project, generation: 2)
            XCTAssertEqual(try journal.accept(
                successor.binding, inputs: successor.inputs, operationUUID: UUID(), authority: current.authority()
            ), .accepted)
            try removeRecoveryInputs(for: successor.binding)
            try store.withValidatedConnection(readOnly: true) { connection in
                XCTAssertThrowsError(try accepted.requireCurrent(on: connection)) {
                    XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
                }
            }
        }
    }

    func testWorkerAssignmentJournalRefusesExpiredSkewedAndForeignCredentials() throws {
        try withTemporaryStore { store, _ in
            let scope = AssignmentMember()
            try scope.install(in: store)
            let project = UUID()
            let candidate = try scope.assignment(project: project, generation: 1)
            let journal = ClusterWorkerAssignmentJournal(store: store)
            let foreign = try AssignmentMember().authority()
            let staleEpoch = try scope.authority(epoch: 2)
            let expired = try scope.authority(expiresAt: Date(timeIntervalSince1970: 0))
            for authority in [foreign, staleEpoch, expired] {
                XCTAssertThrowsError(try journal.accept(candidate.binding, inputs: candidate.inputs, operationUUID: UUID(), authority: authority)) {
                    XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
                }
            }
            let versionSkew = try scope.authority(release: "0.0.4")
            XCTAssertThrowsError(try journal.accept(candidate.binding, inputs: candidate.inputs, operationUUID: UUID(), authority: versionSkew)) {
                XCTAssertEqual($0 as? ClusterNodeSessionError, .versionSkew)
            }
            XCTAssertNil(try journal.current(project: project))
        }
    }
}

private struct AssignmentMember {
    let cluster = UUID()
    let worker = UUID()
    let control = UUID()
    let ca = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "") +
        UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")

    func authority(
        epoch: Int64 = 1, release: String = HostwrightIdentity.version, expiresAt: Date = Date().addingTimeInterval(120)
    ) throws -> ClusterWorkerAssignmentAuthority {
        try ClusterWorkerAssignmentAuthority(
            clusterUUID: cluster, nodeUUID: worker, controlNodeUUID: control, caSHA256: ca,
            certificateGeneration: 1, membershipEpoch: epoch, controlRelease: release, expiresAt: expiresAt
        )
    }

    func install(in store: SQLiteStateStore) throws {
        try store.migrate()
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try connection.run("DELETE FROM cluster_membership WHERE singleton = 1")
                try connection.run(
                    """
                    INSERT INTO cluster_membership (
                        singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256, certificate_generation, membership_epoch
                    ) VALUES (1, ?, ?, ?, ?, 1, 1)
                    """,
                    bindings: [.text(cluster.uuidString.lowercased()), .text(worker.uuidString.lowercased()),
                               .text(control.uuidString.lowercased()), .text(ca)]
                )
            }
        }
    }

    func assignment(project: UUID, generation: Int64) throws -> (binding: ClusterAssignmentBinding, inputs: ClusterAssignmentRecoveryInputs) {
        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: "version: 3\nproject: demo\n",
            canonicalPlacementMapJSON: """
                {"projectUUID":"\(project.uuidString)","replicas":[{"epoch":1,"nodeUUID":"\(worker.uuidString)","replicaIndex":0,"serviceName":"api"}]}
                """
        )
        let binding = try ClusterAssignmentBinding(
            assignmentUUID: UUID(), projectUUID: project, generation: generation, fencingToken: UUID(),
            manifestSHA256: inputs.manifestSHA256, placementMapSHA256: inputs.placementMapSHA256,
            nodePlanSHA256: String(repeating: "a", count: 64)
        )
        return (binding, inputs)
    }
}
