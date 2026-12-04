import Foundation

enum ClusterDisruptionPermitSchema {
    static let version = 28

    static let migration = SchemaMigration(
        version: version,
        description: "Permit reservation before dispatch and completion",
        implementationRevision: "cluster-disruption-reservation-v1",
        statements: [
            replacementDefinition,
            """
            INSERT INTO cluster_disruption_permits_v28 (
                rowid, permit_uuid, cluster_operation_uuid, placement_id, mode, reserved_at_ms,
                dispatched_at_ms, completed_at_ms, previous_observation_sequence, previous_resource_uuid, promoted_resource_uuid
            )
            SELECT rowid, permit_uuid, cluster_operation_uuid, placement_id, mode, reserved_at_ms,
                dispatched_at_ms, completed_at_ms, previous_observation_sequence, previous_resource_uuid, promoted_resource_uuid
            FROM cluster_disruption_permits ORDER BY rowid
            """,
            "DROP TABLE cluster_disruption_permits",
            "ALTER TABLE cluster_disruption_permits_v28 RENAME TO cluster_disruption_permits",
        ]
    )

    private static let replacementDefinition: String = {
        let table = "CREATE TABLE cluster_disruption_permits ("
        let priorCheck = "CHECK (completed_at_ms >= dispatched_at_ms AND dispatched_at_ms IS NOT NULL)"
        guard let original = ClusterStateSchema.migration.statements.first(where: { $0.hasPrefix(table) }),
              original.contains(priorCheck) else {
            preconditionFailure("The v25 disruption permit definition is missing its original completion constraint.")
        }
        return original.replacingOccurrences(of: table, with: "CREATE TABLE cluster_disruption_permits_v28 (")
            .replacingOccurrences(of: priorCheck, with: """
                CHECK (completed_at_ms IS NULL OR (dispatched_at_ms IS NOT NULL AND completed_at_ms >= dispatched_at_ms))
                """)
    }()
}
