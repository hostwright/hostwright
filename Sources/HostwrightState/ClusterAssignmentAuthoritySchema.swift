import Foundation

enum ClusterAssignmentAuthoritySchema {
    static let version = 27

    // Rebuild the referencing tables with foreign keys enabled.
    private static let dependentTables = [
        "cluster_assignment_restart_permissions",
        "cluster_assignment_recovery_inputs",
        "cluster_delegated_image_trust",
        "cluster_worker_disruption_receipts",
        "cluster_secret_bindings",
    ]

    static let migration = SchemaMigration(
        version: version,
        description: "Scope accepted assignment generations to their cluster",
        implementationRevision: "cluster-assignment-authority-v1",
        statements: migrationStatements()
    )

    private static let createAssignments = """
            CREATE TABLE cluster_accepted_assignments_v27 (
                assignment_uuid TEXT PRIMARY KEY NOT NULL CHECK (\(ClusterStateSchema.uuid("assignment_uuid"))),
                project_uuid TEXT NOT NULL CHECK (\(ClusterStateSchema.uuid("project_uuid"))),
                cluster_uuid TEXT NOT NULL CHECK (\(ClusterStateSchema.uuid("cluster_uuid"))),
                generation INTEGER NOT NULL CHECK (generation > 0),
                fencing_token TEXT NOT NULL CHECK (\(ClusterStateSchema.uuid("fencing_token"))),
                manifest_sha256 TEXT NOT NULL CHECK (\(ClusterStateSchema.sha256("manifest_sha256"))),
                placement_map_sha256 TEXT NOT NULL CHECK (\(ClusterStateSchema.sha256("placement_map_sha256"))),
                node_plan_sha256 TEXT NOT NULL CHECK (\(ClusterStateSchema.sha256("node_plan_sha256"))),
                UNIQUE (cluster_uuid, project_uuid, generation)
            ) STRICT
            """

    private static let copyAssignments = """
            INSERT INTO cluster_accepted_assignments_v27 (
                rowid, assignment_uuid, project_uuid, cluster_uuid, generation, fencing_token,
                manifest_sha256, placement_map_sha256, node_plan_sha256
            )
            SELECT assignment.rowid, assignment.assignment_uuid, assignment.project_uuid, recovery.cluster_uuid,
                assignment.generation, assignment.fencing_token, assignment.manifest_sha256,
                assignment.placement_map_sha256, assignment.node_plan_sha256
            FROM cluster_accepted_assignments AS assignment
            LEFT JOIN cluster_assignment_recovery_inputs AS recovery USING (assignment_uuid)
            ORDER BY assignment.rowid
            """

    private static func migrationStatements() -> [String] {
        var statements = [createAssignments, copyAssignments]
        for table in dependentTables {
            let originalHeader = "CREATE TABLE \(table) ("
            let replacement = originalDefinition(originalHeader)
                .replacingOccurrences(of: originalHeader, with: "CREATE TABLE v27_\(table) (")
                .replacingOccurrences(of: "REFERENCES cluster_accepted_assignments(",
                                      with: "REFERENCES cluster_accepted_assignments_v27(")
            statements.append(replacement)
            statements.append("INSERT INTO v27_\(table) SELECT * FROM \(table) ORDER BY rowid")
            statements.append("DROP TABLE \(table)")
        }
        statements += [
            "DROP TABLE cluster_accepted_assignments",
            "ALTER TABLE cluster_accepted_assignments_v27 RENAME TO cluster_accepted_assignments",
        ]
        for table in dependentTables {
            statements.append("ALTER TABLE v27_\(table) RENAME TO \(table)")
        }
        statements.append(originalDefinition("CREATE UNIQUE INDEX cluster_worker_disruption_open_scope_idx"))
        return statements
    }

    private static func originalDefinition(_ prefix: String) -> String {
        guard let statement = ClusterStateSchema.migration.statements.first(where: { $0.hasPrefix(prefix) }) else {
            preconditionFailure("A required v25 assignment schema definition is missing.")
        }
        return statement
    }
}
