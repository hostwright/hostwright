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
            matchesScope(of: invitation) && owner == invitation.tokenID
        }

        fileprivate func matchesScope(of invitation: ClusterEnrollmentInvitation) -> Bool {
            clusterUUID == invitation.clusterUUID && nodeUUID == invitation.workerNodeUUID
                && controlNodeUUID == invitation.controlNodeUUID && authoritySHA256 == invitation.authoritySHA256
                && generation == invitation.authorityGeneration
        }
    }

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    package func prepare<Prepared>(
        _ invitation: ClusterEnrollmentInvitation, nowMilliseconds: Int64? = nil, receiptOnly: Bool = false,
        prepareCredentials: (_ createIfMissing: Bool) throws -> Prepared
    ) throws -> Prepared {
        try mutateEnrollment(invitation) {
            try store.withValidatedConnection { connection in
                let createIfMissing = try connection.transaction {
                    let existing = try enrollmentMembership(
                        invitation, nowMilliseconds: nowMilliseconds, receiptOnly: receiptOnly, on: connection
                    )
                    if receiptOnly || existing?.matches(invitation) == true { return false }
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
    }

    package func installedEnrollmentCredential(
        for invitation: ClusterEnrollmentInvitation, nowMilliseconds: Int64, receiptOnly: Bool = false
    ) throws -> Credential? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let existing = try enrollmentMembership(
                    invitation, nowMilliseconds: nowMilliseconds, receiptOnly: receiptOnly, on: connection
                )
                return existing?.matches(invitation) == true ? existing : nil
            }
        }
    }

    package func install(
        _ invitation: ClusterEnrollmentInvitation, membershipEpoch: Int64, serverSHA256: String,
        clientSHA256: String, expiresAtMilliseconds: Int64, authorityDER: Data, nowMilliseconds: Int64? = nil,
        receiptOnly: Bool = false, retireCredentialOwner: ((UUID) throws -> Void)? = nil, activateCredentials: () throws -> Void
    ) throws {
        guard membershipEpoch > 0, expiresAtMilliseconds > 0,
              [serverSHA256, clientSHA256].allSatisfy({ $0.wholeMatch(of: /[a-f0-9]{64}/) != nil }),
              serverSHA256 != clientSHA256, (1...65_536).contains(authorityDER.count),
              Self.digest(authorityDER) == invitation.authoritySHA256 else {
            throw ClusterWorkerCredentialError.invalidAuthority
        }
        let timestamp = nowMilliseconds.map { Date(timeIntervalSince1970: Double($0) / 1_000) } ?? Date()
        try mutateEnrollment(invitation) {
            try store.withValidatedConnection { connection in
                try connection.transaction {
                    let existing = try enrollmentMembership(
                        invitation, nowMilliseconds: nowMilliseconds, receiptOnly: receiptOnly, on: connection
                    )
                    try requirePreparedOwner(ownerScope(for: invitation), on: connection)
                    if let existing {
                        if existing.matches(invitation) {
                            guard existing.membershipEpoch == membershipEpoch, existing.serverSHA256 == serverSHA256,
                                  existing.clientSHA256 == clientSHA256, existing.expiresAtMilliseconds == expiresAtMilliseconds,
                                  existing.authorityDER == authorityDER else {
                                throw ClusterWorkerCredentialError.conflictingReplay
                            }
                            try activateCredentials()
                            return
                        }
                        guard membershipEpoch > existing.membershipEpoch,
                              let nowMilliseconds, expiresAtMilliseconds > nowMilliseconds,
                              authorityDER == existing.authorityDER,
                              Set([serverSHA256, clientSHA256]).isDisjoint(with: [existing.serverSHA256, existing.clientSHA256]),
                              let retireCredentialOwner else {
                            throw ClusterWorkerCredentialError.invalidAuthority
                        }
                        let retired = try retirementOwners(replacing: existing, for: invitation, on: connection)
                        try activateCredentials()
                        // An authenticated newer receipt has fenced the expired pair and its obsolete rotation candidate.
                        // Keep their owner rows until Keychain cleanup can be retried successfully.
                        for owner in retired {
                            try retireCredentialOwner(owner)
                            try connection.run("""
                                DELETE FROM cluster_worker_credential_owners
                                WHERE owner_uuid = ? AND cluster_uuid = ? AND node_uuid = ? AND authority_generation = ?
                                """, bindings: ownerScope(for: invitation, owner: owner))
                        }
                        try connection.run("DELETE FROM cluster_worker_certificate_rotation WHERE singleton = 1")
                        try connection.run("""
                            UPDATE cluster_membership
                            SET membership_epoch = ?, credential_owner_uuid = ?, server_certificate_sha256 = ?,
                                client_certificate_sha256 = ?, leaf_expires_at_ms = ?
                            WHERE singleton = 1 AND credential_owner_uuid = ? AND membership_epoch = ?
                            """, bindings: [
                                .int64(membershipEpoch), .text(invitation.tokenID.uuidString.lowercased()),
                                .text(serverSHA256), .text(clientSHA256), .int64(expiresAtMilliseconds),
                                .text(existing.owner.uuidString.lowercased()), .int64(existing.membershipEpoch)
                            ])
                        guard try connection.query("SELECT changes()") == [["1"]] else {
                            throw ClusterWorkerCredentialError.invalidAuthority
                        }
                        try EventLedger.insertWorkerEnrollment(invitation, epoch: membershipEpoch, timestamp: timestamp, on: connection)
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
                    try EventLedger.insertWorkerEnrollment(invitation, epoch: membershipEpoch, timestamp: timestamp, on: connection)
                }
            }
        }
    }

    package func workerCredential() throws -> Credential {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction { try workerCredential(on: connection) }
        }
    }

    package func workerRemovalCredential() throws -> Credential {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                guard let reset = try ClusterWorkerResetRepository.status(connection), !reset.completed,
                      try ClusterWorkerResetRepository.awaitingRunProofAck(reset, on: connection),
                      let credential = try credential(on: connection),
                      credential.clusterUUID == reset.clusterUUID, credential.nodeUUID == reset.nodeUUID else {
                    throw ClusterWorkerCredentialError.invalidAuthority
                }
                return credential
            }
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

    private func enrollmentMembership(
        _ invitation: ClusterEnrollmentInvitation, nowMilliseconds: Int64?, receiptOnly: Bool, on connection: SQLiteConnection
    ) throws -> Credential? {
        try requireWorkerStore(on: connection)
        try requireUnrevokedEnrollment(invitation, on: connection)
        let current = try credential(on: connection)
        guard invitation.isRejoin || !receiptOnly else { throw ClusterWorkerCredentialError.invalidAuthority }
        if invitation.isRejoin {
            guard let nowMilliseconds,
                  receiptOnly ? invitation.allowsRejoinReceipt(at: nowMilliseconds) : invitation.isCurrent(at: nowMilliseconds),
                  let current, current.matchesScope(of: invitation),
                  current.matches(invitation) || current.expiresAtMilliseconds <= nowMilliseconds else {
                throw ClusterWorkerCredentialError.invalidAuthority
            }
            if receiptOnly { try requirePreparedOwner(ownerScope(for: invitation), on: connection) }
        } else if let current, !current.matches(invitation) {
            throw ClusterWorkerCredentialError.invalidAuthority
        }
        return current
    }

    private func mutateEnrollment<T>(_ invitation: ClusterEnrollmentInvitation, _ body: () throws -> T) throws -> T {
        guard invitation.isRejoin else { return try body() }
        return try StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 1_500) {
            try Task.checkCancellation()
            return try body()
        }
    }

    private func retirementOwners(
        replacing active: Credential, for invitation: ClusterEnrollmentInvitation, on connection: SQLiteConnection
    ) throws -> [UUID] {
        let row = try connection.query("""
            SELECT rotation_uuid, previous_owner_uuid, requests_json, certificates_json
            FROM cluster_worker_certificate_rotation WHERE singleton = 1
            """).first
        guard let row else { return [active.owner] }
        guard let id = row[0].flatMap(UUID.init(uuidString:)), let previous = row[1].flatMap(UUID.init(uuidString:)),
              id != previous, id != invitation.tokenID, previous != invitation.tokenID,
              previous == active.owner || (id == active.owner && row[2] != nil && row[3] != nil),
              row[3] == nil || row[2] != nil else {
            throw ClusterWorkerCredentialError.invalidAuthority
        }
        let other = id == active.owner ? previous : id
        if id == active.owner, try connection.query(
            "SELECT 1 FROM cluster_worker_credential_owners WHERE owner_uuid = ?",
            bindings: [.text(other.uuidString.lowercased())]
        ).isEmpty {
            return [active.owner]
        }
        try requirePreparedOwner(ownerScope(for: invitation, owner: other), on: connection)
        return [active.owner, other]
    }

    private func ownerScope(for invitation: ClusterEnrollmentInvitation, owner: UUID? = nil) -> [SQLiteValue] {
        [.text((owner ?? invitation.tokenID).uuidString.lowercased()), .text(invitation.clusterUUID.uuidString.lowercased()),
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
