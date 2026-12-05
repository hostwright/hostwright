import Foundation
import HostwrightCore

package enum ClusterVolumeTopologyError: Error, Equatable, Sendable, StateTransactionPreservedError {
    case invalidBinding
    case conflictingBinding(volume: String)
}

package struct ClusterVolumeTopologyRepository: Sendable {
    package static let legacyNodeID = "local-apple-silicon"
    private static let maximumVolumes = 1_024
    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func localNode() throws -> (id: UUID, isControl: Bool)? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction { try Self.localNode(on: connection) }
        }
    }

    package func owners(projectUUID: UUID, localProjectID: String, volumes: Set<String>) throws -> [String: UUID] {
        guard volumes.count <= Self.maximumVolumes else { throw ClusterVolumeTopologyError.invalidBinding }
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.owners(projectUUID: projectUUID, localProjectID: localProjectID, volumes: volumes, on: connection)
            }
        }
    }

    static func bind(
        _ bindings: [String: UUID], projectUUID: UUID, localProjectID: String, on connection: SQLiteConnection,
        now: Date = Date()
    ) throws {
        guard bindings.count <= maximumVolumes else { throw ClusterVolumeTopologyError.invalidBinding }
        guard !bindings.isEmpty else { return }
        guard let control = try ClusterNodeRepository.localControlIdentity(connection),
              let timestamp = ClusterNodeRepository.milliseconds(now) else {
            throw ClusterVolumeTopologyError.invalidBinding
        }
        let prior = try owners(projectUUID: projectUUID, localProjectID: localProjectID, volumes: Set(bindings.keys), on: connection)
        for (volume, node) in bindings.sorted(by: { $0.key < $1.key }) {
            if let owner = prior[volume] {
                guard owner == node else { throw ClusterVolumeTopologyError.conflictingBinding(volume: volume) }
            }
            let enrolled = try connection.query(
                """
                SELECT 1 FROM cluster_nodes
                WHERE node_uuid = ? AND revoked_at_ms IS NULL AND requires_reauthorization = 0 AND certificate_generation = ?
                  AND (node_uuid = ? OR (
                    role = 'worker' AND leaf_expires_at_ms > ?
                    AND server_certificate_sha256 IS NOT NULL AND client_certificate_sha256 IS NOT NULL
                  ))
                """,
                bindings: [.text(node.uuidString.lowercased()), .int64(control.certificateGeneration),
                           .text(control.nodeUUID.uuidString.lowercased()), .int64(timestamp)]
            )
            guard enrolled == [["1"]] else { throw ClusterVolumeTopologyError.invalidBinding }
            try connection.run(
                """
                INSERT INTO cluster_volume_bindings (project_uuid, volume_name, node_uuid) VALUES (?, ?, ?)
                ON CONFLICT(project_uuid, volume_name) DO NOTHING
                """,
                bindings: [.text(projectUUID.uuidString.lowercased()), .text(volume), .text(node.uuidString.lowercased())]
            )
        }
    }

    private static func localNode(on connection: SQLiteConnection) throws -> (id: UUID, isControl: Bool)? {
        if let row = try connection.query(
            "SELECT control_node_uuid, recovery_hold, ca_certificate_sha256 FROM cluster_identity WHERE singleton = 1"
        ).first {
            guard let id = row[0].flatMap(UUID.init(uuidString:)), row[1] == "0", row[2] != nil else {
                throw ClusterVolumeTopologyError.invalidBinding
            }
            return (id, true)
        }
        if let row = try connection.query(
            """
            SELECT membership.node_uuid, EXISTS (SELECT 1 FROM cluster_worker_reset WHERE completed = 0)
            FROM cluster_membership AS membership WHERE membership.singleton = 1
            """
        ).first {
            guard let id = row[0].flatMap(UUID.init(uuidString:)), row[1] == "0" else {
                throw ClusterVolumeTopologyError.invalidBinding
            }
            return (id, false)
        }
        return nil
    }

    private static func owners(
        projectUUID: UUID, localProjectID: String, volumes: Set<String>, on connection: SQLiteConnection
    ) throws -> [String: UUID] {
        guard !volumes.isEmpty else { return [:] }
        guard let local = try localNode(on: connection), local.isControl else {
            throw ClusterVolumeTopologyError.invalidBinding
        }
        let requested = volumes.sorted().map(SQLiteValue.text)
        let placeholders = Array(repeating: "?", count: requested.count).joined(separator: ", ")
        let project = projectUUID.uuidString.lowercased()
        let rows = try connection.query(
            "SELECT volume_name, node_uuid FROM cluster_volume_bindings WHERE project_uuid = ? AND volume_name IN (\(placeholders))",
            bindings: [.text(project)] + requested
        )
        var result: [String: UUID] = [:]
        for row in rows {
            guard let name = row[0], let owner = row[1].flatMap(UUID.init(uuidString:)) else {
                throw ClusterVolumeTopologyError.invalidBinding
            }
            result[name] = owner
        }
        let locals = try connection.query(
            """
            SELECT name, id, topology_node_id FROM storage_volumes
            WHERE project_id = ? AND lifecycle_state != 'deleted' AND name IN (\(placeholders))
            """,
            bindings: [.text(localProjectID)] + requested
        )
        for row in locals {
            guard let name = row[0], let id = row[1], let topology = row[2] else {
                throw ClusterVolumeTopologyError.invalidBinding
            }
            let expectedID = HostwrightResourceUUID.legacy(kind: "storage-volume", identifier: "\(project):\(name)")
            let owner = topology == legacyNodeID ? local.id : UUID(uuidString: topology)
            guard expectedID == id, owner == local.id, result[name].map({ $0 == owner }) ?? true else {
                throw ClusterVolumeTopologyError.conflictingBinding(volume: name)
            }
            result[name] = local.id
        }
        return result
    }
}
