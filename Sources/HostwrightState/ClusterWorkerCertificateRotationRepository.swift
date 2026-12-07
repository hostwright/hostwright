import CryptoKit
import Foundation

package struct ClusterWorkerCertificateRotationRepository: Sendable {
    package struct Stage: Equatable, Sendable {
        package let membership: ClusterWorkerMembershipRepository.Credential
        package let id: UUID
        let previousOwner: UUID
        package let requestsJSON: String?
        package let certificatesJSON: String?

        package var promoted: Bool { membership.owner == id }
    }

    private let store: SQLiteStateStore
    private let membership: ClusterWorkerMembershipRepository

    package init(store: SQLiteStateStore) {
        self.store = store
        self.membership = ClusterWorkerMembershipRepository(store: store)
    }

    package func begin(
        now: Int64, expectedMembershipEpoch: Int64?, prepareKeys: (Stage) throws -> String
    ) throws -> Stage {
        guard now >= 0 else { throw ClusterCertificateRotationError.unavailable }
        return try mutation { connection in
            let stage = try connection.transaction {
                let active = try credential(on: connection, expectedMembershipEpoch: expectedMembershipEpoch)
                guard active.expiresAtMilliseconds > now else { throw ClusterCertificateRotationError.unavailable }
                let prior = try Self.loadStage(active, on: connection)
                if let prior, !prior.promoted { return prior }
                guard active.expiresAtMilliseconds - now <= ClusterCertificateRotationRepository.renewalWindowMilliseconds else {
                    throw ClusterCertificateRotationError.notDue
                }
                if let prior {
                    guard try !Self.hasOwner(prior.previousOwner, on: connection) else {
                        throw ClusterCertificateRotationError.conflictingRequest
                    }
                    try connection.run("DELETE FROM cluster_worker_certificate_rotation WHERE singleton = 1")
                }
                let id = UUID()
                // Persist the exact owner before generating either non-exportable key.
                try connection.run("""
                    INSERT INTO cluster_worker_credential_owners (owner_uuid, cluster_uuid, node_uuid, authority_generation)
                    VALUES (?, ?, ?, ?)
                    """, bindings: Self.ownerScope(id, active))
                try connection.run("""
                    INSERT INTO cluster_worker_certificate_rotation (singleton, rotation_uuid, previous_owner_uuid)
                    VALUES (1, ?, ?)
                    """, bindings: [Self.key(id), Self.key(active.owner)])
                return Stage(membership: active, id: id, previousOwner: active.owner, requestsJSON: nil, certificatesJSON: nil)
            }
            if stage.requestsJSON != nil { return stage }
            let requestsJSON = try prepareKeys(stage)
            try connection.run("""
                UPDATE cluster_worker_certificate_rotation SET requests_json = ?
                WHERE singleton = 1 AND rotation_uuid = ? AND requests_json IS NULL
                """, bindings: [.text(requestsJSON), Self.key(stage.id)])
            return Stage(membership: stage.membership, id: stage.id, previousOwner: stage.previousOwner,
                         requestsJSON: requestsJSON, certificatesJSON: nil)
        }
    }

    package func stage(
        id: UUID, now: Int64, expectedMembershipEpoch: Int64?,
        validate: (Stage) throws -> ClusterCertificateRotationRepository.Certificates,
        install: (Stage) throws -> Void
    ) throws {
        try mutation { connection in
            try connection.transaction {
                let active = try credential(on: connection, expectedMembershipEpoch: expectedMembershipEpoch)
                guard let stage = try Self.loadStage(active, on: connection), stage.id == id,
                      stage.requestsJSON != nil else { throw ClusterCertificateRotationError.conflictingRequest }
                let certificates = try validate(stage)
                if stage.promoted {
                    guard certificates.json == stage.certificatesJSON, certificates.serverSHA256 == active.serverSHA256,
                          certificates.clientSHA256 == active.clientSHA256,
                          certificates.expiresAt == active.expiresAtMilliseconds, certificates.expiresAt > now else {
                        throw ClusterCertificateRotationError.invalidCertificate
                    }
                    return
                }
                try Self.requireSuccessor(certificates, for: stage, now: now)
                try install(stage)
                try connection.run("""
                    UPDATE cluster_worker_certificate_rotation SET certificates_json = ?
                    WHERE singleton = 1 AND rotation_uuid = ?
                    """, bindings: [.text(certificates.json), Self.key(id)])
            }
        }
    }

    package func proof(id: UUID? = nil) throws -> Stage? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let active = try credential(on: connection, expectedMembershipEpoch: nil)
                guard let stage = try Self.loadStage(active, on: connection), stage.certificatesJSON != nil,
                      id.map({ $0 == stage.id }) ?? !stage.promoted else { return nil }
                return stage
            }
        }
    }

    package func promote(
        id: UUID, now: Int64, expectedMembershipEpoch: Int64?,
        authorize: (ClusterWorkerMembershipRepository.Credential) throws -> Void,
        verifyInstalled: (Stage) throws -> ClusterCertificateRotationRepository.Certificates
    ) throws {
        try mutation { connection in
            try connection.transaction {
                let active = try credential(on: connection, expectedMembershipEpoch: expectedMembershipEpoch)
                try authorize(active)
                guard let stage = try Self.loadStage(active, on: connection), stage.id == id, stage.certificatesJSON != nil else {
                    throw ClusterCertificateRotationError.conflictingRequest
                }
                let installed = try verifyInstalled(stage)
                guard installed.json == stage.certificatesJSON else { throw ClusterCertificateRotationError.invalidCertificate }
                if stage.promoted {
                    guard installed.serverSHA256 == active.serverSHA256, installed.clientSHA256 == active.clientSHA256,
                          installed.expiresAt == active.expiresAtMilliseconds, installed.expiresAt > now else {
                        throw ClusterCertificateRotationError.invalidCertificate
                    }
                    return
                }
                try Self.requireSuccessor(installed, for: stage, now: now)
                try connection.run("""
                    UPDATE cluster_membership
                    SET credential_owner_uuid = ?, server_certificate_sha256 = ?, client_certificate_sha256 = ?, leaf_expires_at_ms = ?
                    WHERE singleton = 1 AND credential_owner_uuid = ? AND membership_epoch = ?
                    """, bindings: [
                        Self.key(id), .text(installed.serverSHA256), .text(installed.clientSHA256), .int64(installed.expiresAt),
                        Self.key(active.owner), .int64(active.membershipEpoch)
                    ])
                let event = try EventLedger.clusterRecord(.nodeCertificateRotated,
                    operation: .init(clusterOperationUUID: id), nodeUUID: active.nodeUUID,
                    timestamp: Date(timeIntervalSince1970: TimeInterval(now) / 1_000))
                try EventLedger.insert(event.redacted(), on: connection)
            }
        }
    }

    package func cleanupRetired(remove: (Stage, UUID) throws -> Void) throws {
        let candidate = try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction { try retiredStage(on: connection) }
        }
        guard let candidate else { return }
        try mutation { connection in
            try connection.transaction {
                guard let stage = try retiredStage(on: connection), stage == candidate else { return }
                let scope = Self.ownerScope(stage.previousOwner, stage.membership)
                try remove(stage, stage.previousOwner)
                try connection.run("""
                    DELETE FROM cluster_worker_credential_owners
                    WHERE owner_uuid = ? AND cluster_uuid = ? AND node_uuid = ? AND authority_generation = ?
                    """, bindings: scope)
            }
        }
    }

    private func retiredStage(on connection: SQLiteConnection) throws -> Stage? {
        let active = try credential(on: connection, expectedMembershipEpoch: nil)
        guard let stage = try Self.loadStage(active, on: connection), stage.promoted,
              try Self.hasOwner(stage.previousOwner, on: connection) else { return nil }
        try Self.requireOwner(Self.ownerScope(stage.previousOwner, active), on: connection)
        return stage
    }

    static func matchesPendingRemoval(
        _ intent: ClusterWorkerRemovalIntent, previousOwner: UUID, on connection: SQLiteConnection
    ) throws -> Bool {
        guard let rotation = intent.rotation, rotation.leaves == intent.activeLeaves,
              try connection.query("""
                  SELECT 1 FROM cluster_worker_credential_owners
                  WHERE owner_uuid = ? AND cluster_uuid = ? AND node_uuid = ? AND authority_generation = ?
                  """, bindings: [key(rotation.id), key(intent.clusterUUID), key(intent.workerUUID),
                                  .int64(intent.authorityGeneration)]) == [["1"]],
              let row = try connection.query("""
                  SELECT certificates_json FROM cluster_worker_certificate_rotation
                  WHERE singleton = 1 AND previous_owner_uuid = ? AND rotation_uuid = ? AND requests_json IS NOT NULL
                  """, bindings: [key(previousOwner), key(rotation.id)]).first, let json = row[0] else { return false }
        struct Leaves: Decodable {
            let authorityDER: Data
            let nodeAgentServerDER: Data
            let nodeAgentClientDER: Data
        }
        let leaves = try JSONDecoder().decode(Leaves.self, from: Data(json.utf8))
        return digest(leaves.authorityDER) == intent.authoritySHA256
            && digest(leaves.nodeAgentServerDER) == rotation.leaves.serverSHA256
            && digest(leaves.nodeAgentClientDER) == rotation.leaves.clientSHA256
    }

    private func mutation<T>(_ body: (SQLiteConnection) throws -> T) throws -> T {
        try StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 1_500) {
            try Task.checkCancellation()
            return try store.withValidatedConnection(body)
        }
    }

    private func credential(
        on connection: SQLiteConnection, expectedMembershipEpoch: Int64?
    ) throws -> ClusterWorkerMembershipRepository.Credential {
        let active = try membership.workerCredential(on: connection)
        guard expectedMembershipEpoch.map({ $0 == active.membershipEpoch }) ?? true else {
            throw ClusterCertificateRotationError.unavailable
        }
        return active
    }

    private static func loadStage(
        _ active: ClusterWorkerMembershipRepository.Credential, on connection: SQLiteConnection
    ) throws -> Stage? {
        guard let row = try connection.query("""
            SELECT rotation_uuid, previous_owner_uuid, requests_json, certificates_json
            FROM cluster_worker_certificate_rotation WHERE singleton = 1
            """).first else { return nil }
        guard let id = row[0].flatMap(UUID.init(uuidString:)), let previous = row[1].flatMap(UUID.init(uuidString:)),
              id != previous, previous == active.owner || (id == active.owner && row[2] != nil && row[3] != nil),
              row[3] == nil || row[2] != nil else { throw ClusterCertificateRotationError.conflictingRequest }
        try requireOwner(ownerScope(id, active), on: connection)
        return Stage(membership: active, id: id, previousOwner: previous, requestsJSON: row[2], certificatesJSON: row[3])
    }

    private static func requireSuccessor(
        _ certificates: ClusterCertificateRotationRepository.Certificates, for stage: Stage, now: Int64
    ) throws {
        let active = stage.membership
        guard certificates.expiresAt > max(active.expiresAtMilliseconds, now),
              stage.certificatesJSON == nil || stage.certificatesJSON == certificates.json,
              Set([certificates.serverSHA256, certificates.clientSHA256]).isDisjoint(with: [active.serverSHA256, active.clientSHA256])
        else { throw ClusterCertificateRotationError.invalidCertificate }
    }

    private static func requireOwner(_ scope: [SQLiteValue], on connection: SQLiteConnection) throws {
        guard try connection.query("""
            SELECT 1 FROM cluster_worker_credential_owners
            WHERE owner_uuid = ? AND cluster_uuid = ? AND node_uuid = ? AND authority_generation = ?
            """, bindings: scope) == [["1"]] else { throw ClusterCertificateRotationError.conflictingRequest }
    }

    private static func hasOwner(_ owner: UUID, on connection: SQLiteConnection) throws -> Bool {
        try !connection.query("SELECT 1 FROM cluster_worker_credential_owners WHERE owner_uuid = ?",
                              bindings: [key(owner)]).isEmpty
    }

    private static func ownerScope(_ owner: UUID, _ credential: ClusterWorkerMembershipRepository.Credential) -> [SQLiteValue] {
        [key(owner), key(credential.clusterUUID), key(credential.nodeUUID), .int64(credential.generation)]
    }

    private static func key(_ uuid: UUID) -> SQLiteValue { .text(uuid.uuidString.lowercased()) }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
