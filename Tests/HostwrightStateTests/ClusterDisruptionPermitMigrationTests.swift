import Foundation
@testable import HostwrightState
import XCTest

final class ClusterDisruptionPermitMigrationTests: XCTestCase {
    func testV28KeepsPriorPermitsAndAllowsReservationBeforeDispatch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-permit-upgrade-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteStateStore(path: directory.appendingPathComponent("state.sqlite").path)
        try MigrationRunner().apply(to: store, throughVersion: 27)
        let operation = UUID().uuidString.lowercased()
        let legacyPermit = UUID().uuidString.lowercased()
        let legacyPlacement = UUID().uuidString.lowercased()
        let newPermit = UUID().uuidString.lowercased()
        let newPlacement = UUID().uuidString.lowercased()
        let previous = UUID().uuidString.lowercased()
        let promoted = UUID().uuidString.lowercased()
        let checksums = "SELECT version, checksum FROM schema_migrations ORDER BY version"
        let permits = "SELECT rowid, * FROM cluster_disruption_permits ORDER BY rowid"
        let indexes = "PRAGMA index_list(cluster_disruption_permits)"
        let reserve = """
            INSERT INTO cluster_disruption_permits (permit_uuid, cluster_operation_uuid, placement_id, mode, reserved_at_ms)
            VALUES (?, ?, ?, 'rollout', 30)
            """
        let reservation: [SQLiteValue] = [.text(newPermit), .text(operation), .text(newPlacement)]
        let original = try store.withConnection { connection in
            try connection.run("""
                INSERT INTO cluster_operation_groups (cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction,
                    canonical_manifest, placement_map_json, node_outcomes_json)
                VALUES (?, ?, ?, 'start', 'version: 3', '{}', '{}')
                """, bindings: [.text(operation), .text(UUID().uuidString.lowercased()), .text(String(repeating: "a", count: 64))])
            try connection.run("""
                INSERT INTO cluster_disruption_permits (rowid, permit_uuid, cluster_operation_uuid, placement_id, mode, reserved_at_ms,
                    dispatched_at_ms, completed_at_ms, previous_observation_sequence, previous_resource_uuid, promoted_resource_uuid)
                VALUES (42, ?, ?, ?, 'rollout', 10, 20, 25, 1, ?, ?)
                """, bindings: [.text(legacyPermit), .text(operation), .text(legacyPlacement), .text(previous), .text(promoted)])
            XCTAssertThrowsError(try connection.run(reserve, bindings: reservation))
            return try (connection.query(checksums), connection.query(permits), connection.query(indexes))
        }

        try store.migrate()
        XCTAssertEqual(try store.schemaVersion(), 28)
        try store.withValidatedConnection { connection in
            let installed = try connection.query(checksums)
            XCTAssertEqual(Array(installed.dropLast()), original.0)
            XCTAssertEqual(installed.last?.first, "28")
            XCTAssertEqual(try connection.query(permits), original.1)
            XCTAssertEqual(try connection.query(indexes), original.2)
            XCTAssertEqual(try connection.query("PRAGMA foreign_key_check"), [])

            try connection.run(reserve, bindings: reservation)
            let permitKey: [SQLiteValue] = [.text(newPermit)]
            XCTAssertThrowsError(try connection.run(reserve, bindings: [.text(UUID().uuidString.lowercased()), .text(operation), .text(newPlacement)]))
            XCTAssertThrowsError(try connection.run("UPDATE cluster_disruption_permits SET completed_at_ms = 40 WHERE permit_uuid = ?", bindings: permitKey))
            XCTAssertThrowsError(try connection.run("UPDATE cluster_disruption_permits SET dispatched_at_ms = 40 WHERE permit_uuid = ?", bindings: permitKey))
            let dispatch = """
                UPDATE cluster_disruption_permits SET dispatched_at_ms = ?, previous_observation_sequence = 2, previous_resource_uuid = ?
                WHERE permit_uuid = ?
                """
            XCTAssertThrowsError(try connection.run(dispatch, bindings: [.int64(29), .text(previous)] + permitKey))
            try connection.run(dispatch, bindings: [.int64(40), .text(previous)] + permitKey)
            let complete = "UPDATE cluster_disruption_permits SET completed_at_ms = ? WHERE permit_uuid = ?"
            XCTAssertThrowsError(try connection.run(complete, bindings: [.int64(39)] + permitKey))
            try connection.run(complete, bindings: [.int64(50)] + permitKey)
            XCTAssertEqual(try connection.query("""
                SELECT reserved_at_ms, dispatched_at_ms, completed_at_ms, previous_resource_uuid
                FROM cluster_disruption_permits WHERE permit_uuid = ?
                """, bindings: permitKey), [["30", "40", "50", previous]])
        }
    }
}
