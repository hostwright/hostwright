import Foundation
import HostwrightCore

package struct ClusterWorkerAssignmentAuthority: Sendable {
    let clusterUUID: UUID
    package let nodeUUID: UUID
    package let controlNodeUUID: UUID
    let caSHA256: String
    let certificateGeneration: Int64
    let membershipEpoch: Int64
    package let sessionMode: ClusterNodeSessionMode
    private let expiresAt: Date

    package init(
        clusterUUID: UUID, nodeUUID: UUID, controlNodeUUID: UUID, caSHA256: String,
        certificateGeneration: Int64, membershipEpoch: Int64, controlRelease: String, expiresAt: Date
    ) throws {
        guard nodeUUID != controlNodeUUID, certificateGeneration > 0, membershipEpoch > 0,
              expiresAt.timeIntervalSince1970.isFinite, caSHA256.utf8.count == 64,
              caSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        self.clusterUUID = clusterUUID
        self.nodeUUID = nodeUUID
        self.controlNodeUUID = controlNodeUUID
        self.caSHA256 = caSHA256
        self.certificateGeneration = certificateGeneration
        self.membershipEpoch = membershipEpoch
        sessionMode = try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: controlRelease)
        self.expiresAt = expiresAt
    }

    package func requireCurrent(store: SQLiteStateStore) throws {
        try store.withValidatedConnection(readOnly: true) { connection in
            try require(on: connection)
        }
    }

    package func requireFreshRunProject(_ project: UUID, store: SQLiteStateStore) throws {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction { try requireFreshRunProject(project, on: connection) }
        }
    }

    func requireFreshRunProject(_ project: UUID, on connection: SQLiteConnection) throws {
        try require(on: connection)
        let key = SQLiteValue.text(project.uuidString.lowercased())
        guard try connection.query(
            """
            SELECT 1 FROM projects WHERE resource_uuid = ?
            UNION ALL
            SELECT 1 FROM cluster_accepted_assignments WHERE project_uuid = ?
            """, bindings: [key, key]
        ).isEmpty else { throw ClusterAssignmentStateError.staleAssignment }
    }

    func require(on connection: SQLiteConnection) throws {
        try sessionMode.require(.assignment)
        guard Date() < expiresAt, try connection.query(
            """
            SELECT 1 FROM cluster_membership
            WHERE singleton = 1 AND cluster_uuid = ? AND node_uuid = ? AND control_node_uuid = ?
                AND ca_certificate_sha256 = ? AND certificate_generation = ? AND membership_epoch = ?
                AND NOT EXISTS (SELECT 1 FROM cluster_worker_reset WHERE completed = 0)
            """,
            bindings: [
                .text(clusterUUID.uuidString.lowercased()), .text(nodeUUID.uuidString.lowercased()),
                .text(controlNodeUUID.uuidString.lowercased()), .text(caSHA256),
                .int64(certificateGeneration), .int64(membershipEpoch)
            ]
        ) == [["1"]] else { throw ClusterAssignmentStateError.invalidAuthority }
    }
}
