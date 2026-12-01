import CryptoKit
import Foundation

package enum ClusterWorkerCredentialError: Error, Equatable, Sendable, StateTransactionPreservedError {
    case invalidAuthority, missingPreparation, conflictingReplay, unavailable
}

package struct ClusterWorkerMembershipRepository: Sendable {
    package struct Credential: Equatable, Sendable {
        package let clusterUUID: UUID
        package let nodeUUID: UUID
        package let controlNodeUUID: UUID
        package let authoritySHA256: String
        package let generation: Int64
        package let membershipEpoch: Int64
        package let owner: UUID
        package let serverSHA256: String
        package let clientSHA256: String
        package let expiresAtMilliseconds: Int64
        package let authorityDER: Data

        fileprivate func matches(_ invitation: ClusterEnrollmentInvitation) -> Bool {
            clusterUUID == invitation.clusterUUID && nodeUUID == invitation.workerNodeUUID
                && controlNodeUUID == invitation.controlNodeUUID && authoritySHA256 == invitation.authoritySHA256
                && generation == invitation.authorityGeneration && owner == invitation.tokenID
        }
    }

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    package func prepare<Prepared>(
        _ invitation: ClusterEnrollmentInvitation, prepareCredentials: (_ createIfMissing: Bool) throws -> Prepared
    ) throws -> Prepared {
        try store.withValidatedConnection { connection in
            let createIfMissing = try connection.transaction {
                try requireWorkerStore(on: connection)
                try requireUnrevokedEnrollment(invitation, on: connection)
                if let existing = try credential(on: connection) {
                    guard existing.matches(invitation) else { throw ClusterWorkerCredentialError.invalidAuthority }
                    return false
                }
                let parameters = ownerScope(for: invitation)
                try connection.run(
                    """
                    INSERT OR IGNORE INTO cluster_worker_credential_owners (
                        owner_uuid, cluster_uuid, node_uuid, authority_generation
                    ) VALUES (?, ?, ?, ?)
                    """,
                    bindings: parameters
                )
                try requirePreparedOwner(parameters, on: connection)
                return true
            }
            // Retain the preparation owner before touching Keychain so the exact scope is recoverable.
            return try prepareCredentials(createIfMissing)
        }
    }

    package func install(
        _ invitation: ClusterEnrollmentInvitation, membershipEpoch: Int64, serverSHA256: String,
        clientSHA256: String, expiresAtMilliseconds: Int64, authorityDER: Data,
        activateCredentials: () throws -> Void
    ) throws {
        guard membershipEpoch > 0, expiresAtMilliseconds > 0,
              [serverSHA256, clientSHA256].allSatisfy({ $0.wholeMatch(of: /[a-f0-9]{64}/) != nil }),
              serverSHA256 != clientSHA256, (1...65_536).contains(authorityDER.count),
              Self.digest(authorityDER) == invitation.authoritySHA256 else {
            throw ClusterWorkerCredentialError.invalidAuthority
        }
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try requireWorkerStore(on: connection)
                try requireUnrevokedEnrollment(invitation, on: connection)
                try requirePreparedOwner(ownerScope(for: invitation), on: connection)
                if let existing = try credential(on: connection) {
                    guard existing.matches(invitation) else { throw ClusterWorkerCredentialError.invalidAuthority }
                    guard existing.membershipEpoch == membershipEpoch, existing.serverSHA256 == serverSHA256,
                          existing.clientSHA256 == clientSHA256, existing.expiresAtMilliseconds == expiresAtMilliseconds,
                          existing.authorityDER == authorityDER else {
                        throw ClusterWorkerCredentialError.conflictingReplay
                    }
                    try activateCredentials()
                    return
                }
                try activateCredentials()
                try connection.run(
                    """
                    INSERT INTO cluster_membership (
                        singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                        certificate_generation, membership_epoch, credential_owner_uuid,
                        server_certificate_sha256, client_certificate_sha256, leaf_expires_at_ms, ca_der_base64
                    ) VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    bindings: [
                        .text(invitation.clusterUUID.uuidString.lowercased()),
                        .text(invitation.workerNodeUUID.uuidString.lowercased()),
                        .text(invitation.controlNodeUUID.uuidString.lowercased()),
                        .text(invitation.authoritySHA256), .int64(invitation.authorityGeneration), .int64(membershipEpoch),
                        .text(invitation.tokenID.uuidString.lowercased()), .text(serverSHA256), .text(clientSHA256),
                        .int64(expiresAtMilliseconds), .text(authorityDER.base64EncodedString())
                    ]
                )
            }
        }
    }

    package func workerCredential() throws -> Credential {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction { try workerCredential(on: connection) }
        }
    }

    func workerCredential(on connection: SQLiteConnection) throws -> Credential {
        try requireWorkerStore(on: connection)
        guard let credential = try credential(on: connection) else { throw ClusterWorkerCredentialError.unavailable }
        return credential
    }

    private func requireWorkerStore(on connection: SQLiteConnection) throws {
        guard try connection.query("SELECT 1 FROM cluster_identity WHERE singleton = 1").isEmpty,
              try connection.query("SELECT 1 FROM cluster_worker_reset WHERE completed = 0").isEmpty else {
            throw ClusterWorkerCredentialError.invalidAuthority
        }
    }

    private func requireUnrevokedEnrollment(
        _ invitation: ClusterEnrollmentInvitation, on connection: SQLiteConnection
    ) throws {
        guard try connection.query(
            """
            SELECT 1 FROM cluster_worker_reset WHERE singleton = 1 AND completed = 1
                AND removal_proof_sha256 IS NOT NULL AND cluster_uuid = ? AND node_uuid = ?
            """,
            bindings: [.text(invitation.clusterUUID.uuidString.lowercased()),
                       .text(invitation.workerNodeUUID.uuidString.lowercased())]
        ).isEmpty else { throw ClusterWorkerCredentialError.invalidAuthority }
    }

    private func ownerScope(for invitation: ClusterEnrollmentInvitation) -> [SQLiteValue] {
        [.text(invitation.tokenID.uuidString.lowercased()), .text(invitation.clusterUUID.uuidString.lowercased()),
         .text(invitation.workerNodeUUID.uuidString.lowercased()), .int64(invitation.authorityGeneration)]
    }

    private func requirePreparedOwner(_ scope: [SQLiteValue], on connection: SQLiteConnection) throws {
        guard try connection.query(
            """
            SELECT 1 FROM cluster_worker_credential_owners
            WHERE owner_uuid = ? AND cluster_uuid = ? AND node_uuid = ? AND authority_generation = ?
            """,
            bindings: scope
        ) == [["1"]] else {
            throw ClusterWorkerCredentialError.missingPreparation
        }
    }

    private func credential(on connection: SQLiteConnection) throws -> Credential? {
        let row = try connection.query(
            """
            SELECT cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256, certificate_generation,
                   membership_epoch, credential_owner_uuid, server_certificate_sha256, client_certificate_sha256,
                   leaf_expires_at_ms, ca_der_base64
            FROM cluster_membership WHERE singleton = 1
            """
        ).first
        guard let row else { return nil }
        guard row.count == 11,
              let cluster = row[0].flatMap(UUID.init(uuidString:)), let worker = row[1].flatMap(UUID.init(uuidString:)),
              let control = row[2].flatMap(UUID.init(uuidString:)), let fingerprint = row[3],
              let generation = row[4].flatMap(Int64.init), let epoch = row[5].flatMap(Int64.init),
              let owner = row[6].flatMap(UUID.init(uuidString:)), let server = row[7], let client = row[8],
              let expires = row[9].flatMap(Int64.init), let der = row[10].flatMap({ Data(base64Encoded: $0) }),
              (1...65_536).contains(der.count), Self.digest(der) == fingerprint else {
            throw ClusterWorkerCredentialError.invalidAuthority
        }
        try requirePreparedOwner(
            [.text(owner.uuidString.lowercased()), .text(cluster.uuidString.lowercased()),
             .text(worker.uuidString.lowercased()), .int64(generation)],
            on: connection
        )
        return Credential(
            clusterUUID: cluster, nodeUUID: worker, controlNodeUUID: control,
            authoritySHA256: fingerprint, generation: generation, membershipEpoch: epoch, owner: owner,
            serverSHA256: server, clientSHA256: client, expiresAtMilliseconds: expires, authorityDER: der
        )
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
