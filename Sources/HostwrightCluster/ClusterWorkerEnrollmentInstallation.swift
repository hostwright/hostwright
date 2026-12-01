import Foundation
import HostwrightState
@preconcurrency import Security

package struct ClusterWorkerEnrollmentInstallation: @unchecked Sendable {
    private let repository: ClusterWorkerMembershipRepository
    private let isolatedKeychain: SecKeychain?

    package init(store: SQLiteStateStore) {
        repository = ClusterWorkerMembershipRepository(store: store)
        isolatedKeychain = nil
    }

    package init(store: SQLiteStateStore, keychain: SecKeychain) {
        repository = ClusterWorkerMembershipRepository(store: store)
        isolatedKeychain = keychain
    }

    package func prepare(
        for token: ClusterEnrollmentToken, now: Date = Date()
    ) throws -> ClusterWorkerCertificateRequests {
        try token.validateCurrent(at: now)
        return try repository.prepare(token.invitation) { createIfMissing in
            try keychain().prepareWorkerCertificateRequests(for: token, createIfMissing: createIfMissing)
        }
    }

    /// Receipts must come from the verified control peer on the enrolled connection.
    package func install(
        _ receipt: ClusterWorkerEnrollmentReceipt, for token: ClusterEnrollmentToken,
        matching requests: ClusterWorkerCertificateRequests, authenticatedControl: ClusterCertificatePeer,
        now: Date = Date()
    ) throws {
        try token.validateCurrent(at: now)
        let invitation = token.invitation
        let observedAt = UInt64(try ClusterEnrollmentToken.milliseconds(now))
        guard authenticatedControl.identity == (try token.certificateIdentity(
            node: invitation.controlNodeUUID, role: .nodeAgentClient
        )), authenticatedControl.authorityCertificateSHA256 == invitation.authoritySHA256,
           authenticatedControl.notValidBeforeMilliseconds <= observedAt,
           observedAt < authenticatedControl.notValidAfterMilliseconds else {
            throw ClusterWorkerCredentialError.invalidAuthority
        }
        let certificates = receipt.certificates
        try certificates.verify(for: token, matching: requests, now: now)
        try repository.install(
            invitation, membershipEpoch: receipt.membershipEpoch,
            serverSHA256: ClusterEnrollmentToken.digest(certificates.nodeAgentServerDER),
            clientSHA256: ClusterEnrollmentToken.digest(certificates.nodeAgentClientDER),
            expiresAtMilliseconds: certificates.leafExpiresAtMilliseconds(), authorityDER: certificates.authorityDER
        ) {
            _ = try keychain().installWorkerCertificates(certificates, for: token)
        }
    }

    package func installedReceipt(
        for token: ClusterEnrollmentToken, now: Date = Date()
    ) throws -> ClusterWorkerEnrollmentReceipt? {
        try token.validateCurrent(at: now)
        let credential: ClusterWorkerMembershipRepository.Credential
        do {
            credential = try repository.workerCredential()
        } catch ClusterWorkerCredentialError.unavailable {
            return nil
        }
        let invitation = token.invitation
        guard credential.owner == invitation.tokenID,
              credential.clusterUUID == invitation.clusterUUID, credential.nodeUUID == invitation.workerNodeUUID,
              credential.controlNodeUUID == invitation.controlNodeUUID,
              credential.authoritySHA256 == invitation.authoritySHA256,
              credential.generation == invitation.authorityGeneration else {
            throw ClusterWorkerCredentialError.invalidAuthority
        }
        let server = try activeIdentity(role: .nodeAgentServer, credential: credential, now: now)
        let client = try activeIdentity(role: .nodeAgentClient, credential: credential, now: now)
        guard try repository.workerCredential() == credential else { throw ClusterWorkerCredentialError.conflictingReplay }
        return try ClusterWorkerEnrollmentReceipt(
            certificates: ClusterWorkerEnrollmentCertificates(
                authorityDER: credential.authorityDER,
                nodeAgentServerDER: server.credential.certificateDER,
                nodeAgentClientDER: client.credential.certificateDER
            ),
            membershipEpoch: credential.membershipEpoch
        )
    }

    package func activeIdentity(
        role: ClusterCertificateRole, now: Date = Date()
    ) throws -> ClusterCertificateIdentityHandle {
        guard role == .nodeAgentServer || role == .nodeAgentClient else { throw ClusterWorkerCredentialError.unavailable }
        return try activeIdentity(role: role, credential: repository.workerCredential(), now: now)
    }

    package func serverTransport(
        for credential: ClusterWorkerMembershipRepository.Credential, now: Date
    ) throws -> ClusterNodeAgentTransportSecurityAdapter {
        guard try repository.workerCredential() == credential,
              let value = UInt64(exactly: credential.generation) else {
            throw ClusterWorkerCredentialError.invalidAuthority
        }
        let cluster = ClusterID(uuid: credential.clusterUUID)
        let generation = try ClusterCertificateGeneration(value)
        let authority = try ClusterCertificateAuthority(
            clusterID: cluster, generation: generation, certificateDER: credential.authorityDER
        )
        guard authority.certificateSHA256 == credential.authoritySHA256 else {
            throw ClusterWorkerCredentialError.invalidAuthority
        }
        return try ClusterNodeAgentTransportSecurityAdapter(
            side: .server, clusterID: cluster, localNodeID: ClusterNodeID(uuid: credential.nodeUUID),
            peerNodeID: ClusterNodeID(uuid: credential.controlNodeUUID), peerGeneration: generation,
            localIdentity: activeIdentity(role: .nodeAgentServer, credential: credential, now: now),
            trustBundle: ClusterCertificateTrustBundle(clusterID: cluster, activeGeneration: generation, authorities: [authority]),
            nowMilliseconds: UInt64(ClusterEnrollmentToken.milliseconds(now))
        )
    }

    private func activeIdentity(
        role: ClusterCertificateRole, credential: ClusterWorkerMembershipRepository.Credential, now: Date
    ) throws -> ClusterCertificateIdentityHandle {
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        guard credential.expiresAtMilliseconds > timestamp,
              let generationValue = UInt64(exactly: credential.generation) else {
            throw ClusterWorkerCredentialError.unavailable
        }
        let cluster = ClusterID(uuid: credential.clusterUUID)
        let node = ClusterNodeID(uuid: credential.nodeUUID)
        let generation = try ClusterCertificateGeneration(generationValue)
        let fingerprint = role == .nodeAgentServer ? credential.serverSHA256 : credential.clientSHA256
        let identity = try keychain().workerIdentity(
            clusterID: cluster, nodeID: node, generation: generation,
            owner: credential.owner, role: role, fingerprint: fingerprint, authorityDER: credential.authorityDER
        )
        let authority = try ClusterCertificateAuthority(
            clusterID: cluster, generation: generation, certificateDER: credential.authorityDER
        )
        guard authority.certificateSHA256 == credential.authoritySHA256 else {
            throw ClusterWorkerCredentialError.invalidAuthority
        }
        let verifier = try ClusterMutualTLSVerifier(trustBundle: ClusterCertificateTrustBundle(
            clusterID: cluster, activeGeneration: generation, authorities: [authority]
        ))
        _ = try verifier.verify(
            peerCertificateDER: identity.credential.certificateDER, expectedIdentity: identity.credential.identity,
            nowMilliseconds: UInt64(timestamp)
        )
        return identity
    }

    func receiptRecoveryProof(
        for token: ClusterEnrollmentToken, context: ClusterEnrollmentProofContext, now: Date = Date()
    ) throws -> ClusterEnrollmentRecoveryProof {
        try token.validateCurrent(at: now)
        let invitation = token.invitation
        return try keychain().proveEnrollmentKeyOwnership(
            for: invitation, message: ClusterEnrollmentRecoveryProof.input(invitation: invitation, context: context)
        )
    }

    private func keychain() throws -> ClusterCertificateKeychainStore {
        if let isolatedKeychain { return ClusterCertificateKeychainStore(keychain: isolatedKeychain) }
        return try ClusterCertificateKeychainStore.productionDefault()
    }
}
