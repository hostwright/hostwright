import Foundation

package struct ClusterWorkerEndpointRepository: Sendable {
    package struct Endpoint: Equatable, Sendable {
        package let nodeUUID: UUID
        package let address: String
        package let serverSHA256: String
        package init(nodeUUID: UUID, address: String, serverSHA256: String) {
            self.nodeUUID = nodeUUID
            self.address = address
            self.serverSHA256 = serverSHA256
        }
    }

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    package func revokedEndpoint(for intent: ClusterWorkerRemovalIntent) throws -> Endpoint? {
        guard let server = intent.activeLeaves?.serverSHA256,
              let now = ClusterNodeRepository.milliseconds(Date()) else { return nil }
        return try store.withValidatedConnection(readOnly: true) { connection in
            guard let address = try connection.query(
                """
                SELECT address FROM cluster_nodes
                WHERE role = 'worker' AND node_uuid = ? AND revoked_at_ms = ?
                  AND server_certificate_sha256 = ? AND (leaf_expires_at_ms > ? OR ? = 1)
                """,
                bindings: [
                    .text(intent.workerUUID.uuidString.lowercased()), .int64(intent.revokedAtMilliseconds),
                    .text(server), .int64(now), .int(intent.rotation == nil ? 0 : 1)
                ]
            ).first?.first ?? nil else { return nil }
            return Endpoint(nodeUUID: intent.workerUUID, address: address, serverSHA256: server)
        }
    }

    package func activeEndpoints(
        generation: Int64, after cursor: UUID?, limit: Int, now: Date
    ) throws -> [Endpoint] {
        guard (1...32).contains(limit), generation > 0, let nowMilliseconds = ClusterNodeRepository.milliseconds(now) else {
            throw ClusterNodeReportError.invalidReport
        }
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.query(
                """
                SELECT node_uuid, address, server_certificate_sha256
                FROM cluster_nodes
                WHERE role = 'worker' AND certificate_generation = ?
                    AND revoked_at_ms IS NULL AND requires_reauthorization = 0
                    AND (leaf_expires_at_ms > ? OR EXISTS (
                        SELECT 1 FROM cluster_control_certificate_rotations AS rotation
                        WHERE rotation.node_uuid = cluster_nodes.node_uuid
                          AND rotation.authority_generation = cluster_nodes.certificate_generation
                          AND rotation.committed = 0 AND rotation.expires_at_ms > ?
                          AND rotation.previous_server_sha256 = cluster_nodes.server_certificate_sha256
                          AND rotation.previous_client_sha256 = cluster_nodes.client_certificate_sha256
                    )) AND node_uuid > ?
                ORDER BY node_uuid LIMIT ?
                """,
                bindings: [
                    .int64(generation), .int64(nowMilliseconds), .int64(nowMilliseconds),
                    .text(cursor?.uuidString.lowercased() ?? ""), .int64(Int64(limit)),
                ]
            ).map { row in
                guard let node = row[0].flatMap(UUID.init(uuidString:)), let address = row[1], let digest = row[2] else {
                    throw ClusterNodeReportError.invalidReport
                }
                return Endpoint(nodeUUID: node, address: address, serverSHA256: digest)
            }
        }
    }
}
