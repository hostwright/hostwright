import Foundation
import HostwrightControlPlane
import HostwrightState
@preconcurrency import Security
import X509

package struct ClusterWorkerCertificateRotation: @unchecked Sendable {
    package struct ProofIdentity: Sendable {
        package let rotationUUID: UUID
        package let membership: ClusterWorkerMembershipRepository.Credential
        package let identity: ClusterCertificateIdentityHandle
        package let expiresAtMilliseconds: Int64
        package let promoted: Bool
    }

    private let repository: ClusterWorkerCertificateRotationRepository
    private let isolatedKeychain: SecKeychain?

    package init(store: SQLiteStateStore, keychain: SecKeychain? = nil) {
        repository = ClusterWorkerCertificateRotationRepository(store: store)
        isolatedKeychain = keychain
    }

    package func request(
        expectedMembershipEpoch: Int64? = nil, now: Date = Date()
    ) throws -> ClusterWorkerCertificateRotationRequest {
        try cleanupRetiredCredentials()
        let stage = try repository.begin(
            now: ClusterEnrollmentToken.milliseconds(now), expectedMembershipEpoch: expectedMembershipEpoch
        ) { stage in
            let active = stage.membership
            let requests = try keychain().prepareWorkerCertificateRequests(
                clusterID: ClusterID(uuid: active.clusterUUID), nodeID: ClusterNodeID(uuid: active.nodeUUID),
                generation: ClusterCertificateGeneration(UInt64(active.generation)), owner: stage.id, createIfMissing: true
            )
            return String(decoding: try ControlPlaneCanonicalJSON.encode(requests), as: UTF8.self)
        }
        return try ClusterWorkerCertificateRotationRequest(rotationUUID: stage.id, requests: Self.requests(for: stage))
    }

    package func stage(
        _ certificates: ClusterWorkerEnrollmentCertificates, rotationUUID: UUID, authenticatedControl: ClusterCertificatePeer,
        expectedMembershipEpoch: Int64? = nil, now: Date = Date()
    ) throws {
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        try repository.stage(id: rotationUUID, now: timestamp, expectedMembershipEpoch: expectedMembershipEpoch) { stage in
            try Self.requireControl(authenticatedControl, membership: stage.membership, now: timestamp)
            return try Self.verify(certificates, stage: stage, now: timestamp)
        } install: { stage in
            let active = stage.membership
            _ = try keychain().installWorkerCertificates(
                certificates, clusterID: ClusterID(uuid: active.clusterUUID), nodeID: ClusterNodeID(uuid: active.nodeUUID),
                generation: ClusterCertificateGeneration(UInt64(active.generation)), owner: stage.id
            )
        }
    }

    package func pendingProofIdentity(
        role: ClusterCertificateRole, rotationUUID: UUID? = nil, now: Date = Date()
    ) throws -> ProofIdentity? {
        guard role == .nodeAgentServer || role == .nodeAgentClient else { throw ClusterCertificateRotationError.unavailable }
        guard let stage = try repository.proof(id: rotationUUID) else { return nil }
        let certificates = try Self.certificates(for: stage)
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        _ = try Self.verify(certificates, stage: stage, now: timestamp)
        let handle = try installedIdentity(
            for: stage, role: role, fingerprint: ClusterEnrollmentToken.digest(
                role == .nodeAgentServer ? certificates.nodeAgentServerDER : certificates.nodeAgentClientDER
            )
        )
        guard try repository.proof(id: stage.id) == stage else { throw ClusterCertificateRotationError.unavailable }
        return ProofIdentity(rotationUUID: stage.id, membership: stage.membership, identity: handle,
                             expiresAtMilliseconds: try certificates.leafExpiresAtMilliseconds(), promoted: stage.promoted)
    }

    package func isAwaitingProof(
        credential: ClusterWorkerMembershipRepository.Credential, rotationUUID: UUID? = nil
    ) throws -> Bool {
        guard let stage = try repository.proof(id: rotationUUID) else { return false }
        return stage.membership == credential && !stage.promoted
    }

    package func confirm(
        rotationUUID: UUID, authenticatedControl: ClusterCertificatePeer, expectedMembershipEpoch: Int64? = nil,
        now: Date = Date()
    ) throws {
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        try repository.promote(id: rotationUUID, now: timestamp, expectedMembershipEpoch: expectedMembershipEpoch) { active in
            try Self.requireControl(authenticatedControl, membership: active, now: timestamp)
        } verifyInstalled: { stage in
            let certificates = try Self.certificates(for: stage)
            let verified = try Self.verify(certificates, stage: stage, now: timestamp)
            _ = try installedIdentity(for: stage, role: .nodeAgentServer,
                                      fingerprint: ClusterEnrollmentToken.digest(certificates.nodeAgentServerDER))
            _ = try installedIdentity(for: stage, role: .nodeAgentClient,
                                      fingerprint: ClusterEnrollmentToken.digest(certificates.nodeAgentClientDER))
            return verified
        }
        try cleanupRetiredCredentials()
    }

    package func cleanupRetiredCredentials() throws {
        try repository.cleanupRetired { stage, owner in
            let active = stage.membership
            try keychain().removeWorkerCredentialPair(
                clusterID: ClusterID(uuid: active.clusterUUID), nodeID: ClusterNodeID(uuid: active.nodeUUID),
                generation: ClusterCertificateGeneration(UInt64(active.generation)), owner: owner
            )
        }
    }

    private func keychain() throws -> ClusterCertificateKeychainStore {
        if let isolatedKeychain { return ClusterCertificateKeychainStore(keychain: isolatedKeychain) }
        return try ClusterCertificateKeychainStore.productionDefault()
    }

    private func installedIdentity(
        for stage: ClusterWorkerCertificateRotationRepository.Stage, role: ClusterCertificateRole, fingerprint: String
    ) throws -> ClusterCertificateIdentityHandle {
        let active = stage.membership
        return try keychain().workerIdentity(
            clusterID: ClusterID(uuid: active.clusterUUID), nodeID: ClusterNodeID(uuid: active.nodeUUID),
            generation: ClusterCertificateGeneration(UInt64(active.generation)), owner: stage.id,
            role: role, fingerprint: fingerprint, authorityDER: active.authorityDER
        )
    }

    private static func requests(
        for stage: ClusterWorkerCertificateRotationRepository.Stage
    ) throws -> ClusterWorkerCertificateRequests {
        guard let json = stage.requestsJSON else { throw ClusterCertificateRotationError.unavailable }
        let bytes = Data(json.utf8)
        let requests = try JSONDecoder().decode(ClusterWorkerCertificateRequests.self, from: bytes)
        guard try ControlPlaneCanonicalJSON.encode(requests) == bytes else { throw ClusterCertificateRotationError.conflictingRequest }
        return requests
    }

    private static func certificates(
        for stage: ClusterWorkerCertificateRotationRepository.Stage
    ) throws -> ClusterWorkerEnrollmentCertificates {
        guard let json = stage.certificatesJSON else { throw ClusterCertificateRotationError.invalidCertificate }
        let bytes = Data(json.utf8)
        let certificates = try JSONDecoder().decode(ClusterWorkerEnrollmentCertificates.self, from: bytes)
        guard try ControlPlaneCanonicalJSON.encode(certificates) == bytes else { throw ClusterCertificateRotationError.invalidCertificate }
        return certificates
    }

    private static func verify(
        _ certificates: ClusterWorkerEnrollmentCertificates, stage: ClusterWorkerCertificateRotationRepository.Stage, now: Int64
    ) throws -> ClusterCertificateRotationRepository.Certificates {
        let active = stage.membership
        guard now >= 0, certificates.authorityDER == active.authorityDER else {
            throw ClusterCertificateRotationError.invalidCertificate
        }
        let cluster = ClusterID(uuid: active.clusterUUID)
        let node = ClusterNodeID(uuid: active.nodeUUID)
        let generation = try ClusterCertificateGeneration(UInt64(active.generation))
        let authority = try ClusterCertificateAuthority(clusterID: cluster, generation: generation, certificateDER: active.authorityDER)
        guard authority.certificateSHA256 == active.authoritySHA256 else { throw ClusterCertificateRotationError.invalidCertificate }
        let verifier = try ClusterMutualTLSVerifier(trustBundle: ClusterCertificateTrustBundle(
            clusterID: cluster, activeGeneration: generation, authorities: [authority]
        ))
        let keys = try requests(for: stage).validatedPublicKeys(clusterUUID: active.clusterUUID, nodeUUID: active.nodeUUID)
        for (role, der, key) in [(ClusterCertificateRole.nodeAgentServer, certificates.nodeAgentServerDER, keys.server),
                                 (.nodeAgentClient, certificates.nodeAgentClientDER, keys.client)] {
            let expected = try ClusterCertificateIdentity(clusterID: cluster, nodeID: node, role: role, generation: generation)
            _ = try verifier.verify(peerCertificateDER: der, expectedIdentity: expected, nowMilliseconds: UInt64(now))
            guard try Certificate(derEncoded: Array(der)).publicKey == key else { throw ClusterCertificateError.certificateKeyRejected }
        }
        return try ClusterCertificateRotationRepository.Certificates(
            json: String(decoding: ControlPlaneCanonicalJSON.encode(certificates), as: UTF8.self),
            serverSHA256: ClusterEnrollmentToken.digest(certificates.nodeAgentServerDER),
            clientSHA256: ClusterEnrollmentToken.digest(certificates.nodeAgentClientDER),
            expiresAt: certificates.leafExpiresAtMilliseconds()
        )
    }

    private static func requireControl(
        _ peer: ClusterCertificatePeer, membership: ClusterWorkerMembershipRepository.Credential, now: Int64
    ) throws {
        guard now >= 0, peer.identity.role == .nodeAgentClient,
              peer.identity.nodeID == ClusterNodeID(uuid: membership.controlNodeUUID),
              peer.identity.clusterID == ClusterID(uuid: membership.clusterUUID),
              peer.identity.generation.value == UInt64(exactly: membership.generation),
              peer.authorityCertificateSHA256 == membership.authoritySHA256,
              peer.notValidBeforeMilliseconds <= UInt64(now), UInt64(now) < peer.notValidAfterMilliseconds else {
            throw ClusterCertificateRotationError.unavailable
        }
    }
}
