import Foundation
import Synchronization
@testable import HostwrightState
import XCTest

final class ClusterWorkerRemovalRepositoryTests: XCTestCase {
    func testUndeliveredRevocationSurvivesReopenUntilAcknowledgedOrExpired() throws {
        try withStore { store, fixture in
            let repository = ClusterWorkerRemovalRepository(store: store)
            let authority = try XCTUnwrap(repository.controlAuthority())
            try store.withValidatedConnection {
                try $0.run("UPDATE cluster_nodes SET leaf_expires_at_ms = ? WHERE node_uuid = ?",
                    bindings: [.int64(fixture.stamp + 1_000), Fixture.key(fixture.worker)])
            }
            let intent = try repository.revokeWorker(fixture.worker, authority: authority, operationUUID: UUID(), now: fixture.now)
            let reopened = ClusterWorkerRemovalRepository(store: SQLiteStateStore(configuration: store.configuration))
            XCTAssertEqual(try reopened.undeliveredRemovals(after: nil, limit: 1, now: fixture.now), [intent])
            XCTAssertEqual(try reopened.undeliveredRemovals(after: nil, limit: 1, now: fixture.now.addingTimeInterval(5)), [intent])
            XCTAssertTrue(try reopened.undeliveredRemovals(after: fixture.worker, limit: 1, now: fixture.now).isEmpty)
            XCTAssertTrue(try reopened.undeliveredRemovals(after: nil, limit: 1, now: fixture.now.addingTimeInterval(3_600)).isEmpty)
            XCTAssertFalse(try reopened.deliveryRecorded(intent))
            try reopened.recordDelivery(intent, now: fixture.now)
            try repository.recordDelivery(intent, now: fixture.now)
            XCTAssertTrue(try repository.deliveryRecorded(intent))
            XCTAssertTrue(try repository.undeliveredRemovals(after: nil, limit: 1, now: fixture.now).isEmpty)
        }
    }

    func testExactRevocationFencesWorkerAndInvalidatesOnlyItsDerivedAuthority() throws {
        try withStore { store, fixture in
            let repository = ClusterWorkerRemovalRepository(store: store)
            let original = try XCTUnwrap(repository.controlAuthority())
            XCTAssertNoThrow(try repository.requireActiveWorker(
                fixture.worker, authority: original, presentedLeaf: .server(fixture.server), now: fixture.now
            ))
            XCTAssertNoThrow(try repository.requireActiveWorker(
                fixture.worker, authority: original, presentedLeaf: .client(fixture.client), now: fixture.now
            ))
            assertRemovalError(.workerDenied) {
                try repository.requireActiveWorker(
                    fixture.worker, authority: original, presentedLeaf: .server(fixture.client), now: fixture.now
                )
            }
            assertRemovalError(.workerDenied) {
                try repository.requireActiveWorker(
                    fixture.worker, authority: original, presentedLeaf: .server(fixture.server),
                    now: fixture.now.addingTimeInterval(600)
                )
            }

            let operation = UUID()
            let record = try repository.revokeWorker(fixture.worker, authority: original, operationUUID: operation, now: fixture.now)
            XCTAssertEqual(record.id, operation)
            XCTAssertEqual(record.clusterUUID, fixture.cluster)
            XCTAssertEqual(record.controlNodeUUID, fixture.control)
            XCTAssertEqual(record.workerUUID, fixture.worker)
            XCTAssertEqual(record.previousEpoch, 7)
            XCTAssertEqual(record.revokedEpoch, 8)
            XCTAssertEqual(record.revokedAtMilliseconds, fixture.stamp)
            XCTAssertEqual(record.activeLeaves?.serverSHA256, fixture.server)
            XCTAssertEqual(record.activeLeaves?.clientSHA256, fixture.client)
            XCTAssertEqual(record.rotation?.id, fixture.rotation)
            XCTAssertEqual(record.rotation?.leaves.serverSHA256, fixture.rotationServer)
            XCTAssertEqual(try ClusterWorkerRemovalRepository(store: store).removal(for: fixture.worker), record)

            let current = try XCTUnwrap(repository.controlAuthority())
            assertRemovalError(.staleAuthority) {
                try repository.requireActiveWorker(
                    fixture.peer, authority: original, presentedLeaf: .server(fixture.peerServer), now: fixture.now
                )
            }
            assertRemovalError(.workerDenied) {
                try repository.requireActiveWorker(
                    fixture.worker, authority: current, presentedLeaf: .server(fixture.server), now: fixture.now
                )
            }
            assertRemovalError(.workerDenied) {
                try repository.requireActiveWorker(
                    fixture.worker, authority: current, presentedLeaf: .server(fixture.rotationServer), now: fixture.now
                )
            }
            XCTAssertNoThrow(try repository.requireActiveWorker(
                fixture.peer, authority: current, presentedLeaf: .server(fixture.peerServer), now: fixture.now
            ))
            assertRemovalError(.operationConflict) {
                try repository.revokeWorker(fixture.peer, authority: current, operationUUID: operation, now: fixture.now)
            }
            assertRemovalError(.staleAuthority) {
                try repository.revokeWorker(fixture.peer, authority: original, operationUUID: UUID(), now: fixture.now)
            }
            XCTAssertEqual(try repository.revokeWorker(
                fixture.worker, authority: original, operationUUID: UUID(), now: fixture.now.addingTimeInterval(30)
            ), record)

            try store.withValidatedConnection(readOnly: true) { connection in
                XCTAssertEqual(try connection.query("""
                    SELECT revoked_at_ms, condition, cordoned, last_heartbeat_at_ms,
                           capacity_sha256, capacity_report_json, capacity_received_at_ms
                    FROM cluster_nodes WHERE node_uuid = ?
                    """, bindings: [Fixture.key(fixture.worker)]), [[String(fixture.stamp), "Revoked", "1", nil, nil, nil, nil]])
                for table in ["cluster_secret_policy", "cluster_received_project_status", "cluster_service_endpoints",
                              "cluster_recovery_worker_receipts"] {
                    XCTAssertEqual(try connection.query("SELECT node_uuid FROM \(table)"), [[Fixture.text(fixture.peer)]], table)
                }
                XCTAssertEqual(try connection.query("SELECT node_uuid FROM cluster_assignments ORDER BY rowid"),
                               [[Fixture.text(fixture.worker)], [Fixture.text(fixture.peer)]])
                XCTAssertEqual(try connection.query("SELECT 1 FROM cluster_control_certificate_rotations"), [])
                XCTAssertEqual(try connection.query("SELECT 1 FROM cluster_enrollment_public_receipts"), [])
                XCTAssertEqual(try connection.query("SELECT used_at_ms FROM cluster_join_tokens ORDER BY rowid"), [
                    [String(fixture.stamp)], [String(fixture.stamp + 1_000)], [nil], [String(fixture.stamp - 2_000)], [nil]
                ])
                XCTAssertEqual(try connection.query("PRAGMA foreign_key_check"), [])
            }
            let events = try removalEvents(store)
            XCTAssertEqual(events.count, 1)
            let payload = try XCTUnwrap(events.first).payloadJSONRedacted
            XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: String], [
                "nodeUUID": Fixture.text(fixture.worker), "clusterOperationUUID": Fixture.text(operation)
            ])
        }
    }

    func testConcurrentRetriesPublishOneTombstoneAndOneEpochForIncompleteWorker() throws {
        try withStore { store, fixture in
            let repository = ClusterWorkerRemovalRepository(store: store)
            let original = try XCTUnwrap(repository.controlAuthority())
            try store.withValidatedConnection { connection in
                try connection.run("""
                    UPDATE cluster_nodes SET leaf_expires_at_ms = NULL,
                        server_certificate_sha256 = NULL, client_certificate_sha256 = NULL WHERE node_uuid = ?
                    """, bindings: [Fixture.key(fixture.worker)])
            }
            let results = Mutex<[Result<ClusterWorkerRemovalIntent, any Error>]>([])
            DispatchQueue.concurrentPerform(iterations: 2) { _ in
                let result = Result {
                    try repository.revokeWorker(fixture.worker, authority: original, operationUUID: UUID(), now: fixture.now)
                }
                results.withLock { $0.append(result) }
            }
            let completed = try results.withLock { try $0.map { try $0.get() } }
            let record = try XCTUnwrap(completed.first)
            XCTAssertEqual(completed, [record, record])
            XCTAssertNil(record.activeLeaves)
            XCTAssertNil(record.rotation)
            XCTAssertEqual(try repository.removal(for: fixture.worker), record)
            XCTAssertEqual(try repository.controlAuthority()?.membershipEpoch, 8)
            XCTAssertEqual(try removalEvents(store).count, 1)
        }
    }

    func testRemovalRollsBackIfTheDurableEventCannotBeStored() throws {
        try withStore { store, fixture in
            let repository = ClusterWorkerRemovalRepository(store: store)
            let original = try XCTUnwrap(repository.controlAuthority())
            try store.withConnection { connection in
                try connection.execute("""
                    CREATE TRIGGER removal_test_event_refused
                    BEFORE INSERT ON event_ledger WHEN NEW.type = 'cluster.node.removed'
                    BEGIN SELECT RAISE(ABORT, 'removal test event refused'); END
                    """)
            }
            let operation = UUID()
            XCTAssertThrowsError(try repository.revokeWorker(
                fixture.worker, authority: original, operationUUID: operation, now: fixture.now
            )) { error in
                XCTAssertTrue(String(describing: error).contains("removal test event refused"), String(describing: error))
            }
            XCTAssertEqual(try repository.controlAuthority(), original)
            XCTAssertNil(try repository.removal(for: fixture.worker))
            XCTAssertEqual(try removalEvents(store), [])
            XCTAssertNoThrow(try repository.requireActiveWorker(
                fixture.worker, authority: original, presentedLeaf: .server(fixture.server), now: fixture.now
            ))
            try store.withConnection { connection in
                XCTAssertEqual(try connection.query("SELECT COUNT(*) FROM cluster_service_endpoints"), [["2"]])
                XCTAssertEqual(try connection.query("SELECT COUNT(*) FROM cluster_join_tokens WHERE used_at_ms IS NOT NULL"), [["1"]])
                try connection.execute("DROP TRIGGER removal_test_event_refused")
            }
            XCTAssertEqual(try repository.revokeWorker(
                fixture.worker, authority: original, operationUUID: operation, now: fixture.now
            ).revokedEpoch, 8)
        }
    }

    private func assertRemovalError<T>(
        _ expected: ClusterWorkerRemovalError, file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> T
    ) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            XCTAssertEqual(error as? ClusterWorkerRemovalError, expected, file: file, line: line)
        }
    }

    private func removalEvents(_ store: SQLiteStateStore) throws -> [EventRecord] {
        try store.events.loadAll().filter { $0.type == "cluster.node.removed" && $0.source == "cluster" }
    }

    private func withStore(_ test: (SQLiteStateStore, Fixture) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-removal-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteStateStore(path: directory.appendingPathComponent("control.sqlite").path)
        try store.migrate()
        XCTAssertEqual(try store.schemaVersion(), 28)
        let fixture = Fixture()
        try store.withValidatedConnection { connection in
            try connection.transaction { try fixture.install(on: connection) }
        }
        try test(store, fixture)
    }

    private struct Fixture: Sendable {
        let cluster = UUID(), control = UUID(), worker = UUID(), peer = UUID(), rotation = UUID()
        let stamp: Int64 = 1_800_000_000_000
        var now: Date { Date(timeIntervalSince1970: Double(stamp) / 1_000) }
        let server = String(repeating: "a", count: 64), client = String(repeating: "b", count: 64)
        let peerServer = String(repeating: "c", count: 64), peerClient = String(repeating: "d", count: 64)
        let rotationServer = String(repeating: "e", count: 64), rotationClient = String(repeating: "f", count: 64)
        let digest = String(repeating: "1", count: 64)

        static func text(_ uuid: UUID) -> String { uuid.uuidString.lowercased() }
        static func key(_ uuid: UUID) -> SQLiteValue { .text(text(uuid)) }

        func install(on connection: SQLiteConnection) throws {
            try connection.run("""
                INSERT INTO cluster_nodes (node_uuid, name, role, condition, versions_json, certificate_generation)
                VALUES (?, 'control', 'control', 'Ready', '{}', 1)
                """, bindings: [Self.key(control)])
            try connection.run("""
                INSERT INTO cluster_identity (
                    singleton, cluster_uuid, control_node_uuid, membership_epoch, ca_certificate_der_base64,
                    ca_certificate_sha256, certificate_generation
                ) VALUES (1, ?, ?, 7, 'AAAA', ?, 1)
                """, bindings: [Self.key(cluster), Self.key(control), .text(digest)])
            try installWorker(worker, name: "target", server: server, client: client, on: connection)
            try installWorker(peer, name: "peer", server: peerServer, client: peerClient, on: connection)

            try connection.run("""
                INSERT INTO cluster_control_certificate_rotations (
                    node_uuid, rotation_uuid, authority_generation, requests_sha256, previous_server_sha256,
                    previous_client_sha256, server_sha256, client_sha256, expires_at_ms, certificates_json
                ) VALUES (?, ?, 1, ?, ?, ?, ?, ?, ?, '{}')
                """, bindings: [
                    Self.key(worker), Self.key(rotation), .text(digest), .text(server), .text(client),
                    .text(rotationServer), .text(rotationClient), .int64(stamp + 500_000)
                ])
            let times: [(UUID, Int64, Int64?)] = [
                (worker, stamp - 1_000, nil), (worker, stamp + 1_000, nil),
                (worker, stamp - 1_000_000, nil), (worker, stamp - 3_000, stamp - 2_000), (peer, stamp - 1_000, nil)
            ]
            for (index, reservation) in times.enumerated() {
                let token = Self.key(UUID())
                let (node, issued, used) = reservation
                try connection.run("""
                    INSERT INTO cluster_join_tokens (
                        token_id, token_sha256, node_name, node_address, bound_node_uuid, authority_sha256,
                        authority_generation, issued_at_ms, expires_at_ms, used_at_ms
                    ) VALUES (?, ?, 'worker', '192.0.2.10:4431', ?, ?, 1, ?, ?, ?)
                    """, bindings: [
                        token, .text(String(repeating: String(index + 2), count: 64)), Self.key(node), .text(digest),
                        .int64(issued), .int64(issued + 900_000), used.map(SQLiteValue.int64) ?? .null
                    ])
                if used != nil {
                    try connection.run("""
                        INSERT INTO cluster_enrollment_public_receipts VALUES (?, 7, 'AAAA', 'BBBB', 'CCCC')
                        """, bindings: [token])
                }
            }
        }

        private func installWorker(
            _ node: UUID, name: String, server: String, client: String, on connection: SQLiteConnection
        ) throws {
            let id = Self.key(node)
            let operation = Self.key(UUID()), project = Self.key(UUID()), assignment = Self.key(UUID())
            try connection.run("""
                INSERT INTO cluster_nodes (
                    node_uuid, name, role, address, condition, versions_json, certificate_generation,
                    server_certificate_sha256, client_certificate_sha256, leaf_expires_at_ms,
                    last_heartbeat_at_ms, capacity_sha256, capacity_report_json, capacity_received_at_ms
                ) VALUES (?, ?, 'worker', '192.0.2.10:4431', 'Ready', '{}', 1, ?, ?, ?, ?, ?, '{}', ?)
                """, bindings: [
                    id, .text(name), .text(server), .text(client), .int64(stamp + 500_000),
                    .int64(stamp - 1_000), .text(digest), .int64(stamp - 1_000)
                ])
            try connection.run("""
                INSERT INTO cluster_operation_groups (
                    cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction,
                    canonical_manifest, placement_map_json, node_outcomes_json
                ) VALUES (?, ?, ?, 'start', 'version: 3', '{}', '{}')
                """, bindings: [operation, project, .text(digest)])
            try connection.run("""
                INSERT INTO cluster_assignments (
                    assignment_uuid, cluster_operation_uuid, project_uuid, node_uuid, generation,
                    fencing_token, slice_sha256, manifest_sha256, node_plan_sha256, state
                ) VALUES (?, ?, ?, ?, 1, ?, ?, ?, ?, 'executed')
                """, bindings: [assignment, operation, project, id, Self.key(UUID()), .text(digest), .text(digest), .text(digest)])
            try connection.run("INSERT INTO cluster_secret_policy VALUES (?, ?, 7, 1)", bindings: [id, project])
            try connection.run("INSERT INTO cluster_received_project_status VALUES (?, ?, ?, ?, ?, '{}')", bindings: [
                project, id, assignment, .int64(stamp), .int64(stamp)
            ])
            try connection.run("INSERT INTO cluster_service_endpoints VALUES (?, ?, 'web', ?, 0, ?, 1, 8080)",
                               bindings: [project, assignment, id, Self.key(UUID())])
            try connection.run("INSERT INTO cluster_recovery_worker_receipts VALUES (?, ?, 7, NULL, ?)",
                               bindings: [id, Self.key(UUID()), .text(digest)])
        }
    }
}
