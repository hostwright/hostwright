import Foundation

enum ClusterRestoreSafety {
    static var enabled: Bool { MigrationRunner.latestSchemaVersion >= ClusterStateSchema.version }

    static func apply(to connection: SQLiteConnection) throws {
        guard enabled, try hasControlIdentity(on: connection) else { return }
        try connection.run(
            "UPDATE cluster_identity SET recovery_hold = 1, recovery_uuid = ?, auto_replacement = 0 WHERE singleton = 1",
            bindings: [.text(UUID().uuidString.lowercased())]
        )
        try connection.run("UPDATE cluster_nodes SET requires_reauthorization = 1 WHERE role = 'worker'")
        try connection.run("""
            UPDATE cluster_nodes SET capacity_sha256 = NULL, capacity_report_json = NULL, capacity_received_at_ms = NULL,
                last_heartbeat_at_ms = NULL, condition = 'Unknown'
            """)
        try connection.run("DELETE FROM cluster_join_tokens")
        try connection.run("DELETE FROM cluster_control_certificate_rotations")
        try connection.run("DELETE FROM cluster_dependency_facts")
        try connection.run("DELETE FROM cluster_disruption_permits")
        try connection.run("DELETE FROM cluster_secret_policy")
        try connection.run("DELETE FROM cluster_received_project_status")
        try connection.run("DELETE FROM cluster_service_endpoints")
        try connection.run("DELETE FROM cluster_recovery_worker_receipts")
        try connection.run("UPDATE cluster_superseded_stops SET state = 'cancelled' WHERE state = 'pending'")
        try fenceUncertainDispatches(on: connection)
    }

    static func isApplied(to connection: SQLiteConnection) throws -> Bool {
        guard enabled, try hasControlIdentity(on: connection) else { return true }
        guard try connection.query("SELECT 1 FROM cluster_superseded_stops WHERE state = 'pending' LIMIT 1").isEmpty else {
            return false
        }
        let result = try connection.query(
            """
            SELECT recovery_hold = 1 AND recovery_uuid IS NOT NULL AND auto_replacement = 0
                AND NOT EXISTS (SELECT 1 FROM cluster_nodes WHERE role = 'worker' AND requires_reauthorization = 0)
                AND NOT EXISTS (SELECT 1 FROM cluster_nodes WHERE capacity_report_json IS NOT NULL OR last_heartbeat_at_ms IS NOT NULL)
                AND NOT EXISTS (SELECT 1 FROM cluster_join_tokens)
                AND NOT EXISTS (SELECT 1 FROM cluster_control_certificate_rotations)
                AND NOT EXISTS (SELECT 1 FROM cluster_dependency_facts)
                AND NOT EXISTS (SELECT 1 FROM cluster_disruption_permits)
                AND NOT EXISTS (SELECT 1 FROM cluster_secret_policy)
                AND NOT EXISTS (SELECT 1 FROM cluster_received_project_status)
                AND NOT EXISTS (SELECT 1 FROM cluster_service_endpoints)
                AND NOT EXISTS (SELECT 1 FROM cluster_recovery_worker_receipts)
                AND NOT EXISTS (SELECT 1 FROM cluster_assignments WHERE state IN ('pending', 'held'))
            FROM cluster_identity WHERE singleton = 1
            """
        )
        return result == [["1"]]
    }

    private static func fenceUncertainDispatches(on connection: SQLiteConnection) throws {
        let operations = try connection.query(
            """
            SELECT cluster_operation_uuid, node_outcomes_json FROM cluster_operation_groups
            WHERE cluster_operation_uuid IN
                (SELECT cluster_operation_uuid FROM cluster_assignments WHERE state IN ('pending', 'held'))
            """
        )
        let dispatchedStatuses: Set<String> = ["pending", "held", "executed", "refused", "failed", "unreachable"]
        for row in operations {
            guard row.count == 2, let operation = row[0], let document = row[1],
                  let outcomes = try JSONSerialization.jsonObject(with: Data(document.utf8)) as? [String: [String: Any]] else {
                throw StateStoreError.invalidRecord("Cluster restore could not read persisted operation outcomes.")
            }
            let fenced = try outcomes.mapValues { outcome -> [String: Any] in
                guard let status = outcome["status"] as? String, dispatchedStatuses.contains(status) else {
                    throw StateStoreError.invalidRecord("Cluster restore found an unrecognized operation outcome.")
                }
                return status == "pending" || status == "held" ? ["status": "unreachable"] : outcome
            }
            let bytes = try JSONSerialization.data(withJSONObject: fenced, options: [.sortedKeys, .withoutEscapingSlashes])
            try connection.run(
                "UPDATE cluster_operation_groups SET node_outcomes_json = ? WHERE cluster_operation_uuid = ?",
                bindings: [.text(String(decoding: bytes, as: UTF8.self)), .text(operation)]
            )
        }
        try connection.run("UPDATE cluster_assignments SET state = 'unreachable' WHERE state IN ('pending', 'held')")
    }

    private static func hasControlIdentity(on connection: SQLiteConnection) throws -> Bool {
        try !connection.query("SELECT 1 FROM cluster_identity WHERE singleton = 1").isEmpty
    }
}
