import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightObservability
@testable import HostwrightState
import XCTest

final class ClusterTeardownJournalTests: XCTestCase {
    func testDownReceiptsAdvanceExactWavesAcrossReopenWithoutRepeatingVerifiedNodes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-down-receipts-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        try store.migrate()
        let subject = "operator"
        let code = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-down-journal",
                                codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        let now = ISO8601DateFormatter().string(from: Date())
        try store.controlIdentities.bootstrap(.init(subjectID: subject, userID: 501, codeIdentity: code,
                                                    declaredBySubjectID: subject, declaredAt: now, updatedAt: now))
        let authority = try controlAuthority(store)
        let project = UUID()
        let first = UUID()
        let second = UUID()
        let firstLeaf = String(repeating: "a", count: 64)
        let secondLeaf = String(repeating: "b", count: 64)
        let leaves = [first: firstLeaf, second: secondLeaf]
        for (node, leaf) in leaves {
            try installWorker(node, leaf: leaf, store: store)
        }

        let placements = [
            try placement(project: project, node: first, service: "web"),
            try placement(project: project, node: second, service: "sidecar"),
            try placement(project: project, node: first, service: "db"),
        ]
        let schedule = try ClusterDownReplicaSchedule(projectUUID: project, waves: [[placements[0], placements[1]], [placements[2]]])
        let mapRows = zip(placements, ["web", "sidecar", "db"]).map { placement, name in
            ["nodeUUID": placement.nodeUUID.uuidString, "serviceName": name, "epoch": 1, "replicaIndex": 0] as [String: Any]
        }
        let map = try JSONSerialization.data(withJSONObject: ["projectUUID": project.uuidString, "replicas": mapRows], options: .sortedKeys)
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: "project: teardown",
                                                        canonicalPlacementMapJSON: String(decoding: map, as: UTF8.self))
        let options = ClusterInitialUpJournal.Options(authority: authority, subject: subject, timeoutSeconds: 15, parallelism: 2)
        let journal = ClusterInitialUpJournal(store: store)
        try installCompletedUp(project: project, nodes: Set(leaves.keys), inputs: inputs, options: options, store: store)
        let previous = try XCTUnwrap(journal.load(project: project))
        let operation = UUID()
        let planHash = String(repeating: "d", count: 64)
        let assignments = try previous.assignments.mapValues { binding in
            try ClusterAssignmentBinding(
                assignmentUUID: UUID(), projectUUID: project, generation: binding.generation + 1,
                fencingToken: UUID(), manifestSHA256: binding.manifestSHA256,
                placementMapSHA256: binding.placementMapSHA256, nodePlanSHA256: planHash
            )
        }

        func record(_ journal: ClusterInitialUpJournal, _ wave: Int, _ placement: ClusterOwnershipPlacement,
                    leaf: String? = nil, operatorGeneration: Int = 1, latency: UInt64? = nil) throws -> ClusterInitialUpJournal.Teardown {
            let node = placement.nodeUUID
            return try journal.recordTeardownReceipt(
                operation: operation, wave: wave, node: node, binding: XCTUnwrap(assignments[node]),
                placements: [placement.placementID], leaf: XCTUnwrap(leaf ?? leaves[node]), schedule: schedule, authority: authority,
                operatorGeneration: operatorGeneration, latencyMilliseconds: latency
            )
        }

        func completions(_ store: SQLiteStateStore) throws -> [ClusterEventPayload] {
            try store.events.loadAll().filter { $0.type == ClusterEventKind.assignmentCompleted.rawValue }
                .compactMap(ClusterEventPayload.decode).filter { $0.clusterOperationUUID == operation }
        }

        XCTAssertThrowsError(try journal.beginTeardown(operation: operation, previous: previous, planSHA256: planHash,
            options: options, assignments: assignments, leaves: leaves, schedule: schedule, authority: authority, operatorGeneration: 2)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
        }
        XCTAssertNil(try journal.loadTeardown(project: project, schedule: schedule, authority: authority))
        let initial = try journal.beginTeardown(operation: operation, previous: previous, planSHA256: planHash,
            options: options, assignments: assignments, leaves: leaves, schedule: schedule, authority: authority, operatorGeneration: 1)
        XCTAssertEqual(initial.previousOperationUUID, previous.operationUUID)
        XCTAssertEqual(initial.nextWave, 0)
        XCTAssertThrowsError(try journal.record(operation: previous.operationUUID, project: project, node: first,
            outcome: .init(status: .executed), authority: authority)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
        }
        XCTAssertThrowsError(try record(journal, 1, placements[2]))
        XCTAssertThrowsError(try record(journal, 0, placements[0], leaf: secondLeaf))
        XCTAssertThrowsError(try record(journal, 0, .init(nodeUUID: first, placementID: UUID(), epoch: 1)))
        XCTAssertThrowsError(try record(journal, 0, placements[0], operatorGeneration: 2)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
        }
        XCTAssertEqual(try journal.loadTeardown(project: project, schedule: schedule, authority: authority), initial)

        let partial = try record(journal, 0, placements[1], latency: 17)
        XCTAssertEqual(partial.nextWave, 0)
        XCTAssertEqual(partial.verifiedNodesInWave, [second])
        XCTAssertEqual(partial.entry.outcomes[second]?.status, .executed)
        XCTAssertEqual(try completions(store).map(\.assignmentLatencyMilliseconds), [17])
        let reopenedStore = SQLiteStateStore(configuration: store.configuration)
        let reopened = ClusterInitialUpJournal(store: reopenedStore)
        XCTAssertEqual(try reopened.loadTeardown(project: project, schedule: schedule, authority: authority), partial)
        XCTAssertEqual(try record(reopened, 0, placements[1], latency: 999), partial)
        XCTAssertEqual(try completions(reopenedStore).map(\.assignmentLatencyMilliseconds), [17])
        XCTAssertEqual(try reopened.beginTeardown(
            operation: operation, previous: previous, planSHA256: planHash, options: options,
            assignments: assignments, leaves: leaves, schedule: schedule, authority: authority
        ), partial)
        XCTAssertThrowsError(try reopened.beginTeardown(
            operation: UUID(), previous: previous, planSHA256: planHash, options: options,
            assignments: assignments, leaves: leaves, schedule: schedule, authority: authority
        ))

        let next = try record(reopened, 0, placements[0], latency: 25)
        XCTAssertEqual(next.nextWave, 1)
        XCTAssertEqual(next.entry.outcomes[first]?.status, .pending)
        XCTAssertEqual(next.entry.outcomes[second]?.status, .executed)
        XCTAssertEqual(try completions(reopenedStore).map(\.assignmentLatencyMilliseconds), [17])
        XCTAssertEqual(try record(reopened, 0, placements[1]), next)
        let complete = try record(reopened, 1, placements[2], latency: 29)
        XCTAssertEqual(complete.nextWave, 2)
        XCTAssertEqual(complete.entry.outcomes.values.map(\.status), [.executed, .executed])
        XCTAssertEqual(try record(reopened, 1, placements[2]), complete)
        let events = try completions(reopenedStore)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.first(where: { $0.nodeUUID == first })?.assignmentLatencyMilliseconds, 29)
        XCTAssertEqual(events.first(where: { $0.nodeUUID == second })?.assignmentLatencyMilliseconds, 17)
        let outOfOrder = try ClusterDownReplicaSchedule(projectUUID: project, waves: schedule.waves.reversed())
        XCTAssertThrowsError(try reopened.loadTeardown(project: project, schedule: outOfOrder, authority: authority))
    }

    private func placement(project: UUID, node: UUID, service: String) throws -> ClusterOwnershipPlacement {
        let identifier = ClusterOwnershipPlacement.identifier(
            projectUUID: project, service: service, replicaIndex: 0, nodeUUID: node, epoch: 1
        )
        return try .init(nodeUUID: node, placementID: XCTUnwrap(UUID(uuidString: identifier)), epoch: 1)
    }

    private func controlAuthority(_ store: SQLiteStateStore) throws -> ClusterWorkerRemovalAuthority {
        _ = try ClusterControlIdentityRepository(store: store).initialize(
            productVersion: HostwrightIdentity.version, hasPersistedCredentials: { false }, recover: { _, _ in nil }
        ) { cluster, control in
            try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: control, generation: 1, authorityDER: Data([1]))
        }
        return try XCTUnwrap(ClusterWorkerRemovalRepository(store: store).controlAuthority())
    }

    private func installWorker(_ node: UUID, leaf: String, store: SQLiteStateStore) throws {
        try store.withValidatedConnection {
            try $0.run("""
                INSERT INTO cluster_nodes
                    (node_uuid, name, role, address, condition, versions_json, certificate_generation,
                     leaf_expires_at_ms, server_certificate_sha256, client_certificate_sha256)
                VALUES (?, ?, 'worker', '127.0.0.1:4431', 'Ready', '{}', 1, ?, ?, ?)
                """, bindings: [.text(node.uuidString.lowercased()), .text("worker-\(node.uuidString.lowercased())"),
                                .int64(Int64(Date().timeIntervalSince1970 * 1_000) + 600_000), .text(leaf),
                                .text(String(repeating: "c", count: 64))])
        }
    }

    private func installCompletedUp(
        project: UUID, nodes: Set<UUID>, inputs: ClusterAssignmentRecoveryInputs, options: ClusterInitialUpJournal.Options,
        store: SQLiteStateStore
    ) throws {
        let operation = SQLiteValue.text(UUID().uuidString.lowercased())
        let projectKey = SQLiteValue.text(project.uuidString.lowercased())
        let plan = SQLiteValue.text(String(repeating: "e", count: 64))
        let outcomes = Dictionary(uniqueKeysWithValues: nodes.map {
            ($0.uuidString.lowercased(), ClusterInitialUpJournal.Outcome(status: .executed))
        })
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try connection.run("""
                    INSERT INTO cluster_operation_groups
                        (cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction, lifecycle_command,
                         canonical_manifest, placement_map_json, execution_options_json, node_outcomes_json)
                    VALUES (?, ?, ?, 'start', 'up', ?, ?, ?, ?)
                    """, bindings: [
                        operation, projectKey, plan, .text(inputs.canonicalManifest), .text(inputs.canonicalPlacementMapJSON),
                        .text(String(decoding: try ControlPlaneCanonicalJSON.encode(options), as: UTF8.self)),
                        .text(String(decoding: try ControlPlaneCanonicalJSON.encode(outcomes), as: UTF8.self))
                    ])
                for node in nodes {
                    try connection.run("""
                        INSERT INTO cluster_assignments
                            (assignment_uuid, cluster_operation_uuid, project_uuid, node_uuid, generation, fencing_token,
                             slice_sha256, manifest_sha256, node_plan_sha256, state)
                        VALUES (?, ?, ?, ?, 1, ?, ?, ?, ?, 'executed')
                        """, bindings: [
                            .text(UUID().uuidString.lowercased()), operation, projectKey, .text(node.uuidString.lowercased()),
                            .text(UUID().uuidString.lowercased()), .text(inputs.placementMapSHA256), .text(inputs.manifestSHA256), plan
                        ])
                }
            }
        }
    }
}
