import Foundation

package struct ClusterRestoreRecoveryStatus: Encodable, Sendable {
    package let kind = "cluster.recover.status"
    package let recoveryUUID: String
    package let held: Bool
    package let inventoriedNodes: [String]
    package let unresolvedNodes: [String]
    package let partialInventoryNodes: [String]
    package let reauthorizationPendingNodes: [String]
}

package struct ClusterRestoreRecoveryStatusRepository: Sendable {
    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    package func status() throws -> ClusterRestoreRecoveryStatus? {
        try store.withValidatedConnection(readOnly: true) { connection in
            let rows = try connection.query("""
                SELECT identity.recovery_uuid, identity.recovery_hold, worker.node_uuid,
                       receipt.node_uuid IS NOT NULL AND receipt.next_project_uuid IS NULL,
                       receipt.next_project_uuid IS NOT NULL, worker.requires_reauthorization
                FROM cluster_identity AS identity
                JOIN cluster_nodes AS control ON control.node_uuid = identity.control_node_uuid
                    AND control.role = 'control' AND control.revoked_at_ms IS NULL
                    AND control.certificate_generation = identity.certificate_generation
                LEFT JOIN cluster_nodes AS worker ON worker.role = 'worker' AND worker.revoked_at_ms IS NULL
                LEFT JOIN cluster_recovery_worker_receipts AS receipt ON receipt.node_uuid = worker.node_uuid
                    AND receipt.recovery_uuid = identity.recovery_uuid
                WHERE identity.singleton = 1 AND identity.recovery_uuid IS NOT NULL
                ORDER BY worker.node_uuid
                """)
            guard let first = rows.first else { return nil }
            guard let recoveryID = first[0].flatMap(UUID.init(uuidString:)),
                  let held = first[1], ["0", "1"].contains(held) else {
                throw StateStoreError.invalidRecord("The stored cluster recovery identity is invalid.")
            }
            var inventoried: [String] = []
            var unresolved: [String] = []
            var partial: [String] = []
            var awaitingAuthorization: [String] = []
            for row in rows {
                guard let node = row[2] else { continue }
                guard let id = UUID(uuidString: node) else {
                    throw StateStoreError.invalidRecord("A stored cluster recovery worker identity is invalid.")
                }
                let nodeKey = id.uuidString.lowercased()
                if row[3] == "1" {
                    inventoried.append(nodeKey)
                } else if row[4] == "1" {
                    partial.append(nodeKey)
                } else {
                    unresolved.append(nodeKey)
                }
                if row[5] == "1" { awaitingAuthorization.append(nodeKey) }
            }
            return ClusterRestoreRecoveryStatus(
                recoveryUUID: recoveryID.uuidString.lowercased(), held: held == "1",
                inventoriedNodes: inventoried, unresolvedNodes: unresolved,
                partialInventoryNodes: partial, reauthorizationPendingNodes: awaitingAuthorization
            )
        }
    }
}
