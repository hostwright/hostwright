import CryptoKit
import Foundation

package struct ClusterControlIdentity: Equatable, Sendable {
    package let clusterUUID: UUID
    package let controlNodeUUID: UUID
    package let authorityFingerprintSHA256: String
    package let certificateGeneration: Int64
    package let created: Bool

    fileprivate init(_ certificate: ClusterControlCertificate, created: Bool) {
        clusterUUID = certificate.clusterUUID
        controlNodeUUID = certificate.nodeUUID
        authorityFingerprintSHA256 = certificate.fingerprint
        certificateGeneration = certificate.generation
        self.created = created
    }
}

package struct ClusterControlCertificate: Equatable, Sendable {
    package let clusterUUID: UUID
    package let nodeUUID: UUID
    package let generation: Int64
    package let authorityDER: Data

    package init(clusterUUID: UUID, nodeUUID: UUID, generation: Int64, authorityDER: Data) throws {
        guard generation > 0, (1...65_536).contains(authorityDER.count) else {
            throw ClusterIdentityBootstrapError.invalidCredential
        }
        self.clusterUUID = clusterUUID
        self.nodeUUID = nodeUUID
        self.generation = generation
        self.authorityDER = authorityDER
    }

    fileprivate var fingerprint: String {
        SHA256.hash(data: authorityDER).map { String(format: "%02x", $0) }.joined()
    }
}

package enum ClusterIdentityBootstrapError: Equatable, CustomStringConvertible, Sendable, StateTransactionPreservedError {
    case workerMembership
    case recoveryHold
    case unboundCredentials
    case credentialsUnavailable
    case invalidCredential
    case conflictingStandaloneReplica(project: String, service: String, index: Int)

    package var description: String {
        switch self {
        case .workerMembership: "A cluster worker cannot initialize a control identity."
        case .recoveryHold: "Cluster state is on recovery hold."
        case .unboundCredentials: "Cluster credentials already exist without a matching state reservation."
        case .credentialsUnavailable: "The existing control identity requires its original Keychain credentials."
        case .invalidCredential: "The Keychain credentials do not match the durable control identity."
        case let .conflictingStandaloneReplica(project, service, index):
            "More than one ownership record claims standalone replica \(project)/\(service)[\(index)]."
        }
    }
}

package struct ClusterControlIdentityRepository: Sendable {
    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    package func initialize(
        productVersion: String,
        hasPersistedCredentials: () throws -> Bool,
        recover: (_ clusterUUID: UUID, _ nodeUUID: UUID) throws -> ClusterControlCertificate?,
        create: (_ clusterUUID: UUID, _ nodeUUID: UUID) throws -> ClusterControlCertificate
    ) throws -> ClusterControlIdentity {
        let versionsJSON = try StateJSON.encode(["product": productVersion])
        return try store.withValidatedConnection { connection in
            guard try connection.query("SELECT 1 FROM cluster_membership WHERE singleton = 1").isEmpty else {
                throw ClusterIdentityBootstrapError.workerMembership
            }
            let stored = try loadIdentity(on: connection)
            guard stored?.recoveryHold != true else { throw ClusterIdentityBootstrapError.recoveryHold }

            if let saved = stored?.certificate {
                guard try connection.query("""
                    SELECT node_uuid, certificate_generation FROM cluster_nodes
                    WHERE role = 'control' AND revoked_at_ms IS NULL
                    """) == [[saved.nodeUUID.uuidString.lowercased(), String(saved.generation)]] else {
                    throw ClusterIdentityBootstrapError.invalidCredential
                }
                guard let recovered = try recover(saved.clusterUUID, saved.nodeUUID) else {
                    throw ClusterIdentityBootstrapError.credentialsUnavailable
                }
                guard saved == recovered else { throw ClusterIdentityBootstrapError.invalidCredential }
                return ClusterControlIdentity(saved, created: false)
            }

            guard try connection.query("SELECT 1 FROM cluster_nodes").isEmpty else {
                throw ClusterIdentityBootstrapError.invalidCredential
            }

            let clusterUUID: UUID
            let nodeUUID: UUID
            let recovered: ClusterControlCertificate?
            if let stored {
                clusterUUID = stored.clusterUUID
                nodeUUID = stored.nodeUUID
                recovered = try recover(clusterUUID, nodeUUID)
            } else {
                guard try !hasPersistedCredentials() else { throw ClusterIdentityBootstrapError.unboundCredentials }
                clusterUUID = UUID()
                nodeUUID = UUID()
                try connection.transaction {
                    try connection.run(
                        """
                        INSERT INTO cluster_identity (singleton, cluster_uuid, control_node_uuid, membership_epoch)
                        VALUES (1, ?, ?, 1)
                        """,
                        bindings: [.text(clusterUUID.uuidString.lowercased()), .text(nodeUUID.uuidString.lowercased())]
                    )
                }
                recovered = nil
            }

            // The reservation precedes Keychain provisioning so an interrupted call retains its UUIDs.
            let certificate = try recovered ?? create(clusterUUID, nodeUUID)
            guard certificate.clusterUUID == clusterUUID, certificate.nodeUUID == nodeUUID,
                  certificate.generation == 1 else {
                throw ClusterIdentityBootstrapError.invalidCredential
            }
            try connection.transaction {
                try connection.run(
                    """
                    UPDATE cluster_identity
                    SET ca_certificate_der_base64 = ?, ca_certificate_sha256 = ?, certificate_generation = ?
                    WHERE singleton = 1 AND cluster_uuid = ? AND control_node_uuid = ?
                        AND certificate_generation IS NULL AND recovery_hold = 0
                    """,
                    bindings: [
                        .text(certificate.authorityDER.base64EncodedString()),
                        .text(certificate.fingerprint),
                        .int64(certificate.generation),
                        .text(clusterUUID.uuidString.lowercased()),
                        .text(nodeUUID.uuidString.lowercased())
                    ]
                )
                guard try loadIdentity(on: connection)?.certificate == certificate else {
                    throw ClusterIdentityBootstrapError.invalidCredential
                }
                try connection.run(
                    """
                    INSERT INTO cluster_nodes (node_uuid, name, role, condition, versions_json, certificate_generation)
                    VALUES (?, 'control', 'control', 'Unknown', ?, ?)
                    """,
                    bindings: [
                        .text(nodeUUID.uuidString.lowercased()),
                        .text(versionsJSON),
                        .int64(certificate.generation)
                    ]
                )
                try ClusterStandaloneAdoption.adopt(nodeUUID: nodeUUID, on: connection)
            }
            return ClusterControlIdentity(certificate, created: true)
        }
    }

    private func loadIdentity(on connection: SQLiteConnection) throws -> StoredIdentity? {
        try connection.query(
            """
            SELECT cluster_uuid, control_node_uuid, ca_certificate_der_base64, ca_certificate_sha256,
                   certificate_generation, recovery_hold
            FROM cluster_identity WHERE singleton = 1
            """
        ).first.map(StoredIdentity.init)
    }

    private struct StoredIdentity {
        let clusterUUID: UUID
        let nodeUUID: UUID
        let certificate: ClusterControlCertificate?
        let recoveryHold: Bool

        init(_ row: [String?]) throws {
            guard row.count == 6, let cluster = row[0], let clusterUUID = UUID(uuidString: cluster),
                  let node = row[1], let nodeUUID = UUID(uuidString: node),
                  let hold = row[5], ["0", "1"].contains(hold) else {
                throw ClusterIdentityBootstrapError.invalidCredential
            }
            self.clusterUUID = clusterUUID
            self.nodeUUID = nodeUUID
            recoveryHold = hold == "1"
            switch (row[2], row[3], row[4]) {
            case (nil, nil, nil):
                certificate = nil
            case let (.some(base64), .some(fingerprint), .some(rawGeneration)):
                guard let der = Data(base64Encoded: base64), let generation = Int64(rawGeneration) else {
                    throw ClusterIdentityBootstrapError.invalidCredential
                }
                let persisted = try ClusterControlCertificate(
                    clusterUUID: clusterUUID, nodeUUID: nodeUUID, generation: generation, authorityDER: der
                )
                guard persisted.fingerprint == fingerprint else {
                    throw ClusterIdentityBootstrapError.invalidCredential
                }
                certificate = persisted
            default:
                throw ClusterIdentityBootstrapError.invalidCredential
            }
        }
    }
}
