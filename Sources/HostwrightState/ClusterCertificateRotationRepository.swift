import Foundation

package enum ClusterCertificateRotationError: Error, Equatable, Sendable, StateTransactionPreservedError {
    case unavailable, notDue, conflictingRequest, invalidCertificate
}

package struct ClusterCertificateRotationRepository: Sendable {
    package static let renewalWindowMilliseconds: Int64 = 2 * 24 * 60 * 60 * 1_000

    package struct Scope: Sendable {
        package let clusterUUID: UUID
        package let controlNodeUUID: UUID
        package let nodeUUID: UUID
        package let generation: Int64
        package let authoritySHA256: String

        package init(clusterUUID: UUID, controlNodeUUID: UUID, nodeUUID: UUID, generation: Int64, authoritySHA256: String) {
            self.clusterUUID = clusterUUID
            self.controlNodeUUID = controlNodeUUID
            self.nodeUUID = nodeUUID
            self.generation = generation
            self.authoritySHA256 = authoritySHA256
        }
    }

    package struct Certificates: Equatable, Sendable {
        let json: String
        let serverSHA256: String
        let clientSHA256: String
        let expiresAt: Int64

        package init(json: String, serverSHA256: String, clientSHA256: String, expiresAt: Int64) throws {
            guard !json.isEmpty, json.utf8.count <= 262_200, expiresAt > 0, serverSHA256 != clientSHA256,
                  [serverSHA256, clientSHA256].allSatisfy({ $0.wholeMatch(of: /[0-9a-f]{64}/) != nil }) else {
                throw ClusterCertificateRotationError.invalidCertificate
            }
            self.json = json
            self.serverSHA256 = serverSHA256
            self.clientSHA256 = clientSHA256
            self.expiresAt = expiresAt
        }
    }

    package struct ControlRotationCandidate: Sendable {
        package let rotationUUID: UUID
        package let scope: Scope
        package let serverSHA256: String
        package let expiresAtMilliseconds: Int64
        package let committed: Bool
    }

    private struct RotationProof {
        let rotationUUID: UUID
        let scope: Scope
        let server: String
        let client: String
        let expiresAt: Int64
        let committed: Bool
    }

    private struct RosterCredential {
        let scope: Scope
        let server: String
        let client: String
        let expiresAt: Int64
    }

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func enrolledWorkerServer(
        nodeUUID: UUID, nowMilliseconds: Int64
    ) throws -> (scope: Scope, fingerprint: String) {
        return try store.withValidatedConnection(readOnly: true) { connection in
            let active = try roster(nodeUUID, on: connection)
            guard nowMilliseconds >= 0, active.expiresAt > nowMilliseconds,
                  active.server.wholeMatch(of: /[a-f0-9]{64}/) != nil else {
                throw ClusterCertificateRotationError.unavailable
            }
            return (active.scope, active.server)
        }
    }

    package func controlRotationCandidate(
        nodeUUID: UUID, rotationUUID: UUID? = nil, nowMilliseconds: Int64
    ) throws -> ControlRotationCandidate {
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let proof = try pendingProof(nodeUUID, rotationUUID: rotationUUID, now: nowMilliseconds, on: connection)
                return ControlRotationCandidate(
                    rotationUUID: proof.rotationUUID, scope: proof.scope, serverSHA256: proof.server,
                    expiresAtMilliseconds: proof.expiresAt, committed: proof.committed
                )
            }
        }
    }

    package func prepareControlRotation(
        nodeUUID: UUID, presentedSHA256: String, rotationUUID: UUID,
        requestsSHA256: String, now: Int64, authorize: (Scope) throws -> Void, issue: (Scope) throws -> Certificates
    ) throws -> String {
        guard now >= 0, requestsSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
            throw ClusterCertificateRotationError.conflictingRequest
        }
        let node = nodeUUID.uuidString.lowercased()
        let rotation = rotationUUID.uuidString.lowercased()
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                let active = try roster(nodeUUID, on: connection)
                guard active.server == presentedSHA256, active.expiresAt > now else {
                    throw ClusterCertificateRotationError.unavailable
                }
                try authorize(active.scope)
                if let pending = try pendingControlRotation(node, on: connection) {
                    if pending[0] == rotation {
                        guard pending[1] == String(active.scope.generation), pending[2] == requestsSHA256,
                              pending[3] == active.server, pending[4] == active.client, pending[9] == "0",
                              let json = pending[8] else { throw ClusterCertificateRotationError.conflictingRequest }
                        return json
                    }
                    guard pending[9] == "1" else { throw ClusterCertificateRotationError.conflictingRequest }
                }
                guard active.expiresAt - now <= Self.renewalWindowMilliseconds else { throw ClusterCertificateRotationError.notDue }
                let result = try issue(active.scope)
                guard result.expiresAt > active.expiresAt,
                      Set([result.serverSHA256, result.clientSHA256]).isDisjoint(with: [active.server, active.client]) else {
                    throw ClusterCertificateRotationError.invalidCertificate
                }
                try connection.run("DELETE FROM cluster_control_certificate_rotations WHERE node_uuid = ?", bindings: [.text(node)])
                try connection.run(
                    """
                    INSERT INTO cluster_control_certificate_rotations (
                        node_uuid, rotation_uuid, authority_generation, requests_sha256, previous_server_sha256,
                        previous_client_sha256, server_sha256, client_sha256, expires_at_ms, certificates_json
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    bindings: [
                        .text(node), .text(rotation), .int64(active.scope.generation), .text(requestsSHA256),
                        .text(active.server), .text(active.client), .text(result.serverSHA256), .text(result.clientSHA256),
                        .int64(result.expiresAt), .text(result.json)
                    ]
                )
                return result.json
            }
        }
    }

    package func authorizeControlRotationProof(
        nodeUUID: UUID, presentedSHA256: String, rotationUUID: UUID, now: Int64,
        authorize: (Scope) throws -> Void
    ) throws {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let proof = try pendingProof(nodeUUID, rotationUUID: rotationUUID, now: now, on: connection)
                guard proof.server == presentedSHA256 else { throw ClusterCertificateRotationError.unavailable }
                try authorize(proof.scope)
            }
        }
    }

    package func finishControlRotation(
        nodeUUID: UUID, presentedSHA256: String, rotationUUID: UUID, now: Int64,
        authorize: (Scope) throws -> Void
    ) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let proof = try pendingProof(nodeUUID, rotationUUID: rotationUUID, now: now, on: connection)
                guard proof.server == presentedSHA256 else { throw ClusterCertificateRotationError.unavailable }
                try authorize(proof.scope)
                guard !proof.committed else { return }
                let node = nodeUUID.uuidString.lowercased()
                try connection.run(
                    "UPDATE cluster_nodes SET server_certificate_sha256 = ?, client_certificate_sha256 = ?, leaf_expires_at_ms = ? WHERE node_uuid = ?",
                    bindings: [.text(proof.server), .text(proof.client), .int64(proof.expiresAt), .text(node)]
                )
                try connection.run(
                    "UPDATE cluster_control_certificate_rotations SET committed = 1 WHERE node_uuid = ? AND rotation_uuid = ?",
                    bindings: [.text(node), .text(rotationUUID.uuidString.lowercased())]
                )
                let event = try EventLedger.clusterRecord(.nodeCertificateRotated,
                    operation: .init(clusterOperationUUID: rotationUUID), nodeUUID: nodeUUID,
                    timestamp: Date(timeIntervalSince1970: TimeInterval(now) / 1_000))
                try EventLedger.insert(event.redacted(), on: connection)
            }
        }
    }

    private func pendingProof(
        _ nodeUUID: UUID, rotationUUID: UUID?, now: Int64, on connection: SQLiteConnection
    ) throws -> RotationProof {
        let active = try roster(nodeUUID, on: connection)
        guard now >= 0, let pending = try pendingControlRotation(nodeUUID.uuidString.lowercased(), on: connection),
              let id = pending[0].flatMap(UUID.init(uuidString:)), rotationUUID.map({ $0 == id }) ?? true,
              pending[1] == String(active.scope.generation), let server = pending[5], let client = pending[6],
              let expiry = pending[7].flatMap(Int64.init), expiry > now else { throw ClusterCertificateRotationError.unavailable }
        let committed = pending[9] == "1"
        if committed {
            guard active.server == server, active.client == client else { throw ClusterCertificateRotationError.unavailable }
        } else {
            guard active.server == pending[3], active.client == pending[4] else {
                throw ClusterCertificateRotationError.unavailable
            }
        }
        return RotationProof(rotationUUID: id, scope: active.scope, server: server, client: client, expiresAt: expiry, committed: committed)
    }

    private func pendingControlRotation(_ node: String, on connection: SQLiteConnection) throws -> [String?]? {
        try connection.query(
            """
            SELECT rotation_uuid, authority_generation, requests_sha256, previous_server_sha256, previous_client_sha256,
                server_sha256, client_sha256, expires_at_ms, certificates_json, committed
            FROM cluster_control_certificate_rotations WHERE node_uuid = ?
            """,
            bindings: [.text(node)]
        ).first
    }

    private func roster(_ nodeUUID: UUID, on connection: SQLiteConnection) throws -> RosterCredential {
        let row = try connection.query(
            """
            SELECT identity.cluster_uuid, identity.control_node_uuid, identity.certificate_generation,
                identity.ca_certificate_sha256, node.server_certificate_sha256, node.client_certificate_sha256, node.leaf_expires_at_ms
            FROM cluster_nodes AS node
            JOIN cluster_identity AS identity ON identity.singleton = 1
            JOIN cluster_nodes AS control ON control.node_uuid = identity.control_node_uuid
            WHERE node.node_uuid = ? AND node.role = 'worker' AND node.revoked_at_ms IS NULL AND node.requires_reauthorization = 0
                AND identity.recovery_hold = 0 AND node.certificate_generation = identity.certificate_generation
                AND control.role = 'control' AND control.revoked_at_ms IS NULL
                AND control.certificate_generation = identity.certificate_generation
            """,
            bindings: [.text(nodeUUID.uuidString.lowercased())]
        ).first
        guard let row, let cluster = row[0].flatMap(UUID.init(uuidString:)), let control = row[1].flatMap(UUID.init(uuidString:)),
              let generation = row[2].flatMap(Int64.init), let authority = row[3], let server = row[4], let client = row[5],
              let expiry = row[6].flatMap(Int64.init) else { throw ClusterCertificateRotationError.unavailable }
        return RosterCredential(
            scope: Scope(clusterUUID: cluster, controlNodeUUID: control, nodeUUID: nodeUUID, generation: generation, authoritySHA256: authority),
            server: server, client: client, expiresAt: expiry
        )
    }

}
