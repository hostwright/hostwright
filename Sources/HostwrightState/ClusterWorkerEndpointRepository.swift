import Foundation

package struct ClusterWorkerEndpointRepository: Sendable {
    package struct Endpoint: Equatable, Sendable {
        package let nodeUUID: UUID
        package let address: String
        package let serverSHA256: String
    }

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    package func endpoint(for node: UUID) throws -> Endpoint? {
        try store.withValidatedConnection(readOnly: true) { connection in
            guard let row = try connection.query(
                """
                SELECT address, server_certificate_sha256 FROM cluster_nodes
                WHERE role = 'worker' AND node_uuid = ? AND revoked_at_ms IS NULL
                """,
                bindings: [.text(node.uuidString.lowercased())]
            ).first, let address = row[0], let digest = row[1] else { return nil }
            return Endpoint(nodeUUID: node, address: address, serverSHA256: digest)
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
                    AND leaf_expires_at_ms > ? AND node_uuid > ?
                ORDER BY node_uuid LIMIT ?
                """,
                bindings: [
                    .int64(generation), .int64(nowMilliseconds),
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
