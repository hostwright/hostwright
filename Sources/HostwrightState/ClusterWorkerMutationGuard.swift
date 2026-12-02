import Foundation

package struct ClusterWorkerMutationGuard: Sendable {
    package enum InstalledAuthority: Equatable, Sendable { case standalone, control, worker }

    package struct Protection: Sendable {
        package let controlNode: UUID?

        package var message: String {
            let target = controlNode.map { "control node \($0.uuidString.lowercased())" } ?? "the cluster control Mac"
            return "This project is managed by a cluster assignment. Send mutations through \(target)."
        }
    }

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func installedAuthority() throws -> InstalledAuthority {
        try store.withValidatedConnection(readOnly: true) { connection in
            let rows = try connection.query(
                """
                SELECT 'worker' WHERE EXISTS (SELECT 1 FROM cluster_membership)
                    OR EXISTS (SELECT 1 FROM cluster_worker_reset WHERE completed = 0)
                UNION ALL SELECT 'control' FROM cluster_identity
                """
            )
            switch rows {
            case []: return .standalone
            case [["worker"]]: return .worker
            case [["control"]]: return .control
            default: throw StateStoreError.invalidRecord("The state database has conflicting cluster authority.")
            }
        }
    }

    package func protection(projectUUID: UUID) throws -> Protection? {
        let project = projectUUID.uuidString.lowercased()
        return try store.withValidatedConnection(readOnly: true) {
            try protection(project: project, on: $0)
        }
    }

    package func protection(resourceUUID: UUID) throws -> Protection? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let projects = try connection.query(
                    "SELECT DISTINCT project_resource_uuid FROM ownership_records WHERE resource_uuid = ?",
                    bindings: [.text(resourceUUID.uuidString.lowercased())]
                )
                guard projects.count <= 1 else { throw StateStoreError.invalidRecord("Runtime ownership is ambiguous.") }
                guard let project = projects.first?.first ?? nil else { return nil }
                return try protection(project: project, on: connection)
            }
        }
    }

    private func protection(project: String, on connection: SQLiteConnection) throws -> Protection? {
        let row = try connection.query(
            """
            SELECT (SELECT control_node_uuid FROM cluster_membership WHERE singleton = 1)
            WHERE (EXISTS (SELECT 1 FROM cluster_membership) OR EXISTS (SELECT 1 FROM cluster_worker_reset))
              AND (EXISTS (SELECT 1 FROM cluster_accepted_assignments WHERE project_uuid = ?)
                   OR EXISTS (SELECT 1 FROM ownership_records WHERE project_resource_uuid = ? AND node_uuid IS NOT NULL))
            """,
            bindings: [.text(project), .text(project)]
        ).first
        return row.map { Protection(controlNode: $0.first.flatMap { $0 }.flatMap(UUID.init(uuidString:))) }
    }
}
