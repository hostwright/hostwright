import Foundation

package struct ClusterControlLeafRenewalRepository: Sendable {
    package struct Credential: Equatable, Sendable {
        package let owner: UUID
        package let certificatesJSON: String
        package let expiresAtMilliseconds: Int64
    }

    private struct Entry {
        let owner: UUID
        let credential: Credential?
    }

    private struct Journal {
        var active: Credential?
        var pending: Entry?
        var hasOlderAuthority = false

        func needsRenewal(bootstrapExpiry: Int64, now: Int64) -> Bool {
            hasOlderAuthority || pending != nil
                || (active?.expiresAtMilliseconds ?? bootstrapExpiry) - now
                    <= ClusterCertificateRotationRepository.renewalWindowMilliseconds
        }
    }

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func resolve(
        authority: ClusterWorkerRemovalAuthority, bootstrapExpiry: Int64, now: Int64,
        issue: (UUID) throws -> ClusterCertificateRotationRepository.Certificates,
        install: (Credential) throws -> Void, retire: (Credential) throws -> Void
    ) throws -> Credential? {
        guard bootstrapExpiry > 0, now >= 0 else { throw ClusterCertificateRotationError.unavailable }
        let current = try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction { try Self.journal(authority, on: connection) }
        }
        guard current.needsRenewal(bootstrapExpiry: bootstrapExpiry, now: now) else { return current.active }
        return try store.withValidatedConnection { connection in
            try Task.checkCancellation()
            let (active, owner) = try connection.transaction { () throws -> (Credential?, UUID?) in
                let journal = try Self.journal(authority, on: connection)
                if journal.hasOlderAuthority {
                    // The new scope cannot identify the historical Keychain owner safely.
                    try connection.run("DELETE FROM cluster_control_leaf_credentials WHERE authority_generation < ?",
                                       bindings: [.int64(authority.authorityGeneration)])
                }
                guard journal.pending != nil ||
                    (journal.active?.expiresAtMilliseconds ?? bootstrapExpiry) - now
                        <= ClusterCertificateRotationRepository.renewalWindowMilliseconds
                else { return (journal.active, nil) }
                if let pending = journal.pending {
                    guard let expired = pending.credential, expired.expiresAtMilliseconds <= now else {
                        return (journal.active, pending.owner)
                    }
                    try retire(expired)
                    try connection.run("DELETE FROM cluster_control_leaf_credentials WHERE state = 'pending' AND owner_uuid = ?",
                                       bindings: [Self.key(pending.owner)])
                }
                let owner = UUID()
                try connection.run("""
                    INSERT INTO cluster_control_leaf_credentials (state, owner_uuid, authority_generation, authority_sha256)
                    VALUES ('pending', ?, ?, ?)
                    """, bindings: [Self.key(owner), .int64(authority.authorityGeneration), .text(authority.authoritySHA256)])
                return (journal.active, owner)
            }
            guard let owner else { return active }
            let successor = try connection.transaction {
                try Task.checkCancellation()
                let latest = try Self.journal(authority, on: connection)
                guard latest.active == active, let pending = latest.pending, pending.owner == owner else {
                    throw ClusterCertificateRotationError.conflictingRequest
                }
                if let recorded = pending.credential { return recorded }
                let signed = try issue(owner)
                guard signed.expiresAt > max(active?.expiresAtMilliseconds ?? bootstrapExpiry, now) else {
                    throw ClusterCertificateRotationError.invalidCertificate
                }
                try connection.run("""
                    UPDATE cluster_control_leaf_credentials SET certificates_json = ?, expires_at_ms = ?
                    WHERE state = 'pending' AND owner_uuid = ? AND certificates_json IS NULL
                    """, bindings: [.text(signed.json), .int64(signed.expiresAt), Self.key(owner)])
                return Credential(owner: owner, certificatesJSON: signed.json, expiresAtMilliseconds: signed.expiresAt)
            }
            guard successor.expiresAtMilliseconds > max(active?.expiresAtMilliseconds ?? bootstrapExpiry, now) else {
                throw ClusterCertificateRotationError.invalidCertificate
            }
            try connection.transaction {
                try Task.checkCancellation()
                let latest = try Self.journal(authority, on: connection)
                guard latest.active == active, latest.pending?.credential == successor else {
                    throw ClusterCertificateRotationError.conflictingRequest
                }
                try install(successor)
                if let active {
                    // Keep the recoverable successor journal until the old exact owner is removed.
                    try retire(active)
                    try connection.run("DELETE FROM cluster_control_leaf_credentials WHERE state = 'active' AND owner_uuid = ?",
                                       bindings: [Self.key(active.owner)])
                }
                try connection.run("UPDATE cluster_control_leaf_credentials SET state = 'active' WHERE state = 'pending' AND owner_uuid = ?",
                                   bindings: [Self.key(successor.owner)])
            }
            return successor
        }
    }

    private static func journal(_ authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection) throws -> Journal {
        guard try connection.query("""
            SELECT 1 FROM cluster_identity c JOIN cluster_nodes n ON n.node_uuid = c.control_node_uuid
            WHERE c.singleton = 1 AND c.recovery_hold = 0 AND c.cluster_uuid = ? AND c.control_node_uuid = ?
                AND c.certificate_generation = ? AND c.ca_certificate_sha256 = ?
                AND n.role = 'control' AND n.revoked_at_ms IS NULL AND n.certificate_generation = c.certificate_generation
            """, bindings: [key(authority.clusterUUID), key(authority.controlNodeUUID), .int64(authority.authorityGeneration),
                            .text(authority.authoritySHA256)]) == [["1"]] else {
            throw ClusterCertificateRotationError.unavailable
        }
        var result = Journal()
        for row in try connection.query("""
            SELECT state, owner_uuid, authority_generation, authority_sha256, certificates_json, expires_at_ms
            FROM cluster_control_leaf_credentials
            """) {
            guard let state = row[0], let owner = row[1].flatMap(UUID.init(uuidString:)),
                  let generation = row[2].flatMap(Int64.init), let digest = row[3] else {
                throw ClusterCertificateRotationError.conflictingRequest
            }
            if generation < authority.authorityGeneration, digest != authority.authoritySHA256 {
                result.hasOlderAuthority = true
                continue
            }
            guard generation == authority.authorityGeneration, digest == authority.authoritySHA256 else {
                throw ClusterCertificateRotationError.conflictingRequest
            }
            let credential: Credential?
            if let json = row[4], let expiry = row[5].flatMap(Int64.init), expiry > 0 {
                credential = Credential(owner: owner, certificatesJSON: json, expiresAtMilliseconds: expiry)
            } else {
                guard state == "pending", row[4] == nil, row[5] == nil else {
                    throw ClusterCertificateRotationError.conflictingRequest
                }
                credential = nil
            }
            if state == "active" {
                result.active = credential
            } else if state == "pending" {
                result.pending = Entry(owner: owner, credential: credential)
            } else {
                throw ClusterCertificateRotationError.conflictingRequest
            }
        }
        return result
    }

    private static func key(_ uuid: UUID) -> SQLiteValue { .text(uuid.uuidString.lowercased()) }
}
