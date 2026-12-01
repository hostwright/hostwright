import Foundation
@testable import HostwrightState
import XCTest

final class ClusterAssignmentAuthorityMigrationTests: XCTestCase {
    func testV27KeepsAssignmentHistoryAndScopesGenerationsToTheRecordedCluster() throws {
        try withLegacyStore { store, fixture in
            let originalLedger = try store.withConnection(readOnly: true) {
                try $0.query("SELECT version, checksum FROM schema_migrations ORDER BY version")
            }
            let before = try store.withConnection(readOnly: true) { connection in
                try fixture.dependentRows(on: connection)
            }

            try store.migrate()
            XCTAssertEqual(try store.schemaVersion(), 28)
            try store.withValidatedConnection { connection in
                let ledger = try connection.query("SELECT version, checksum FROM schema_migrations ORDER BY version")
                XCTAssertEqual(Array(ledger.prefix(originalLedger.count)), originalLedger)
                XCTAssertEqual(ledger.dropFirst(originalLedger.count).compactMap { $0.first ?? nil }, ["27", "28"])
                XCTAssertEqual(try fixture.dependentRows(on: connection), before)
                XCTAssertEqual(try connection.query("PRAGMA foreign_key_check"), [])

                XCTAssertEqual(try connection.query("""
                    SELECT rowid, cluster_uuid, project_uuid, generation, fencing_token FROM cluster_accepted_assignments
                    """), [["42", fixture.cluster, fixture.project, "7", fixture.fence]])
                let newAuthority = UUID().uuidString.lowercased()
                XCTAssertThrowsError(try fixture.addCurrentAssignment(cluster: fixture.cluster, on: connection))
                try fixture.addCurrentAssignment(cluster: newAuthority, on: connection)
                XCTAssertEqual(try connection.query("""
                    SELECT cluster_uuid, project_uuid, generation FROM cluster_accepted_assignments ORDER BY rowid
                    """), [[fixture.cluster, fixture.project, "7"], [newAuthority, fixture.project, "7"]])
            }
        }
    }

    func testV27RollsBackWhenAnAcceptedAssignmentHasNoRecordedAuthority() throws {
        try withLegacyStore { store, fixture in
            try store.withConnection { connection in
                try connection.run("DELETE FROM cluster_assignment_recovery_inputs")
            }
            XCTAssertThrowsError(try store.migrate())
            XCTAssertEqual(try store.schemaVersion(), 26)
            try store.withConnection(readOnly: true) { connection in
                XCTAssertEqual(try connection.query("SELECT assignment_uuid FROM cluster_accepted_assignments"), [[fixture.assignment]])
                XCTAssertEqual(try connection.query("SELECT 1 FROM sqlite_master WHERE name = 'cluster_accepted_assignments_v27'"), [])
            }
        }
    }

    private func withLegacyStore(_ test: (SQLiteStateStore, LegacyAssignment) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-assignment-upgrade-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteStateStore(path: directory.appendingPathComponent("worker.sqlite").path)
        try MigrationRunner().apply(to: store, throughVersion: 26)
        let fixture = LegacyAssignment()
        try store.withConnection { connection in try fixture.install(on: connection) }
        try test(store, fixture)
    }

    private struct LegacyAssignment {
        let cluster = UUID().uuidString.lowercased()
        let assignment = UUID().uuidString.lowercased()
        let project = UUID().uuidString.lowercased()
        let fence = UUID().uuidString.lowercased()
        let resource = UUID().uuidString.lowercased()
        let digest = String(repeating: "a", count: 64)

        private func randomID() -> SQLiteValue { .text(UUID().uuidString.lowercased()) }

        func install(on connection: SQLiteConnection) throws {
            let key = SQLiteValue.text(assignment)
            try connection.run("""
                INSERT INTO cluster_accepted_assignments (
                    rowid, assignment_uuid, project_uuid, generation, fencing_token, manifest_sha256, placement_map_sha256, node_plan_sha256
                ) VALUES (42, ?, ?, 7, ?, ?, ?, ?)
                """, bindings: [key, .text(project), .text(fence), .text(digest), .text(digest), .text(digest)])
            try connection.run("""
                INSERT INTO cluster_assignment_recovery_inputs (
                    assignment_uuid, cluster_uuid, node_uuid, control_node_uuid, authority_sha256, accepted_release,
                    cluster_operation_uuid, canonical_manifest, placement_map_json, observed_at_ms, observation_json
                ) VALUES (?, ?, ?, ?, ?, '0.0.3-dev.1', ?, 'version: 3', '{}', 1, '[]')
                """, bindings: [key, .text(cluster), randomID(), randomID(), .text(digest), randomID()])
            try connection.run("INSERT INTO cluster_assignment_restart_permissions VALUES (?, ?)", bindings: [key, .text(resource)])
            try connection.run("INSERT INTO cluster_delegated_image_trust VALUES (?, 'web', ?, '{}')",
                               bindings: [key, .text("sha256:\(digest)")])
            try connection.run("""
                INSERT INTO cluster_worker_disruption_receipts (
                    permit_uuid, assignment_uuid, placement_id, mode, dispatch_sha256, previous_resource_uuid, opened_at_ms
                ) VALUES (?, ?, ?, 'rollout', ?, ?, 1)
                """, bindings: [randomID(), key, randomID(), .text(digest), .text(resource)])
            try connection.run("""
                INSERT INTO cluster_secret_bindings (
                    assignment_uuid, workload_uuid, name, service_name, binding_uuid, generation, phase
                ) VALUES (?, ?, 'KEY', 'web', ?, 1, 'revoked')
                """, bindings: [key, .text(resource), randomID()])
        }

        func dependentRows(on connection: SQLiteConnection) throws -> [[[String?]]] {
            try [
                "cluster_assignment_restart_permissions", "cluster_assignment_recovery_inputs",
                "cluster_delegated_image_trust", "cluster_worker_disruption_receipts", "cluster_secret_bindings",
            ].map { try connection.query("SELECT * FROM \($0) ORDER BY rowid") }
        }

        func addCurrentAssignment(cluster: String, on connection: SQLiteConnection) throws {
            try connection.run("""
                INSERT INTO cluster_accepted_assignments (
                    assignment_uuid, project_uuid, cluster_uuid, generation, fencing_token,
                    manifest_sha256, placement_map_sha256, node_plan_sha256
                ) VALUES (?, ?, ?, 7, ?, ?, ?, ?)
                """, bindings: [randomID(), .text(project), .text(cluster), randomID(), .text(digest), .text(digest), .text(digest)])
        }
    }
}
